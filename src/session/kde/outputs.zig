const std = @import("std");
const c = @import("c");
const wl = @import("../../wl/wl.zig");
const types = @import("../types.zig");
const multimon = @import("../multimon.zig");
const hypr = @import("../hypr.zig");
const ini = @import("ini.zig");

const P = wl.proto;
const wire = wl.wire;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_outputs);

pub const Error = wl.Error || ini.Error || error{
    NoRuntimeDir,
    InvalidPlan,
    MissingVirtualOutput,
    NoActiveVirtualOutput,
    ScreencastFailed,
    InvalidSnapshot,
};

pub const default_timeout_ms: i32 = 5000;
pub const default_restore_rel = "omastation/kde-console-restore.json";
pub const min_output_registry_version: u32 = 21;

pub const isRdpOutput = types.isRdpOutput;

pub fn isPhysicalOutput(name: []const u8) bool {
    return name.len > 0 and !types.isRdpOutput(name);
}

pub fn virtualOutputName(buf: []u8, requested_name: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "Virtual-{s}", .{requested_name});
}

pub fn kwinNameForPlan(buf: []u8, plan_name: []const u8) error{NoSpaceLeft}![]const u8 {
    if (std.mem.startsWith(u8, plan_name, "Virtual-")) {
        if (plan_name.len > buf.len) return error.NoSpaceLeft;
        @memcpy(buf[0..plan_name.len], plan_name);
        return buf[0..plan_name.len];
    }
    return virtualOutputName(buf, plan_name);
}

pub fn defaultRestorePath(gpa: Allocator) Error![:0]u8 {
    const rt = c.getenv("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    const dir = std.mem.span(rt);
    if (dir.len == 0) return error.NoRuntimeDir;
    return std.fmt.allocPrintSentinel(gpa, "{s}/" ++ default_restore_rel, .{dir}, 0);
}

fn copyTrunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

pub const Mode = struct {
    id: u32,
    proxy: P.KdeOutputDeviceModeV2,
    width: i32 = 0,
    height: i32 = 0,
    refresh_mhz: i32 = 0,
    preferred: bool = false,
    custom: bool = false,
    removed: bool = false,
};

pub const OutputDevice = struct {
    manager: ?*Manager = null,
    id: u32,
    global_name: ?u32 = null,
    proxy: P.KdeOutputDeviceV2,
    version: u32 = 0,

    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    uuid_buf: [64]u8 = undefined,
    uuid_len: usize = 0,
    make_buf: [64]u8 = undefined,
    make_len: usize = 0,
    model_buf: [64]u8 = undefined,
    model_len: usize = 0,
    serial_buf: [64]u8 = undefined,
    serial_len: usize = 0,

    x: i32 = 0,
    y: i32 = 0,
    physical_width_mm: i32 = 0,
    physical_height_mm: i32 = 0,
    scale_fixed: P.Fixed = P.Fixed.fromInt(1),
    transform: i32 = 0,
    enabled: bool = false,
    capabilities: u32 = 0,
    priority: u32 = 0,
    overscan: u32 = 0,
    vrr_policy: u32 = 0,
    rgb_range: u32 = 0,

    modes: std.ArrayList(Mode) = .empty,
    current_mode_id: ?u32 = null,
    done_count: u32 = 0,
    removed: bool = false,

    was_new: bool = true,
    prev_enabled: bool = false,
    prev_scale_fixed: P.Fixed = P.Fixed.fromInt(1),

    pub fn name(d: *const OutputDevice) []const u8 {
        return d.name_buf[0..d.name_len];
    }

    pub fn uuid(d: *const OutputDevice) []const u8 {
        return d.uuid_buf[0..d.uuid_len];
    }

    pub fn make(d: *const OutputDevice) []const u8 {
        return d.make_buf[0..d.make_len];
    }

    pub fn model(d: *const OutputDevice) []const u8 {
        return d.model_buf[0..d.model_len];
    }

    pub fn serial(d: *const OutputDevice) []const u8 {
        return d.serial_buf[0..d.serial_len];
    }

    pub fn setName(d: *OutputDevice, s: []const u8) void {
        d.name_len = copyTrunc(&d.name_buf, s);
    }

    pub fn setUuid(d: *OutputDevice, s: []const u8) void {
        d.uuid_len = copyTrunc(&d.uuid_buf, s);
    }

    pub fn setMake(d: *OutputDevice, s: []const u8) void {
        d.make_len = copyTrunc(&d.make_buf, s);
    }

    pub fn setModel(d: *OutputDevice, s: []const u8) void {
        d.model_len = copyTrunc(&d.model_buf, s);
    }

    pub fn setSerial(d: *OutputDevice, s: []const u8) void {
        d.serial_len = copyTrunc(&d.serial_buf, s);
    }

    pub fn scale(d: *const OutputDevice) f64 {
        const s = d.scale_fixed.toFloat();
        return if (std.math.isFinite(s) and s > 0) s else 1.0;
    }

    pub fn currentMode(d: *const OutputDevice) ?*const Mode {
        const cid = d.current_mode_id orelse return null;
        for (d.modes.items) |*m| {
            if (!m.removed and m.id == cid) return m;
        }
        return null;
    }

    pub fn effectiveMode(d: *const OutputDevice) ?*const Mode {
        if (d.currentMode()) |cm| return cm;
        for (d.modes.items) |*m| {
            if (!m.removed and m.preferred) return m;
        }
        for (d.modes.items) |*m| {
            if (!m.removed) return m;
        }
        return null;
    }

    pub fn findMode(d: *const OutputDevice, width: i32, height: i32, refresh_mhz: i32) ?*const Mode {
        if (width > 0 and height > 0) {
            var best_size: ?*const Mode = null;
            var best_diff: i64 = std.math.maxInt(i64);
            for (d.modes.items) |*m| {
                if (m.removed) continue;
                if (m.width != width or m.height != height) continue;
                if (m.refresh_mhz == refresh_mhz) return m;
                const diff: i64 = if (refresh_mhz > 0)
                    @intCast(@abs(@as(i64, m.refresh_mhz) - @as(i64, refresh_mhz)))
                else
                    -@as(i64, m.refresh_mhz);
                if (best_size == null or diff < best_diff) {
                    best_size = m;
                    best_diff = diff;
                }
            }
            if (best_size) |m| return m;
        }
        for (d.modes.items) |*m| {
            if (!m.removed and m.preferred) return m;
        }
        if (d.currentMode()) |cm| return cm;
        for (d.modes.items) |*m| {
            if (!m.removed) return m;
        }
        return null;
    }

    pub fn toMonitorState(d: *const OutputDevice, id: i64) types.MonitorState {
        const m = d.effectiveMode();
        const w: u32 = if (m) |mm| (if (mm.width > 0) @intCast(mm.width) else 0) else 0;
        const h: u32 = if (m) |mm| (if (mm.height > 0) @intCast(mm.height) else 0) else 0;
        const refresh: f64 = if (m) |mm|
            (if (mm.refresh_mhz > 0) @as(f64, @floatFromInt(mm.refresh_mhz)) / 1000.0 else 60.0)
        else
            60.0;
        const xfm: u8 = @intCast(std.math.clamp(d.transform, 0, 7));
        const desc = if (d.model_len > 0) d.model() else d.make();
        return .{
            .name = d.name(),
            .width = w,
            .height = h,
            .refresh = refresh,
            .x = d.x,
            .y = d.y,
            .scale = d.scale(),
            .transform = xfm,
            .disabled = !d.enabled,
            .workspace = "",
            .id = id,
            .description = desc,
        };
    }

    fn onEvent(dev: *OutputDevice, msg: *wire.Message) wl.Error!void {
        const mgr = dev.manager orelse return;
        const conn = mgr.client.conn;
        switch (try msg.decode(P.KdeOutputDeviceV2)) {
            .geometry => |g| {
                dev.x = g.x;
                dev.y = g.y;
                dev.physical_width_mm = g.physical_width;
                dev.physical_height_mm = g.physical_height;
                dev.transform = g.transform;
                dev.setMake(g.make);
                dev.setModel(g.model);
            },
            .mode => |m| {
                try dev.modes.append(mgr.gpa, .{ .id = m.mode.id, .proxy = m.mode });
                conn.setHandler(m.mode.id, wire.Handler.init(OutputDevice, dev, OutputDevice.onModeEvent));
            },
            .current_mode => |cm| {
                dev.current_mode_id = cm.mode.id;
            },
            .scale => |s| {
                dev.scale_fixed = s.factor;
            },
            .enabled => |e| {
                dev.enabled = e.enabled != 0;
            },
            .uuid => |u| dev.setUuid(u.uuid),
            .serial_number => |s| dev.setSerial(s.serialNumber),
            .capabilities => |cap| dev.capabilities = cap.flags,
            .overscan => |o| dev.overscan = o.overscan,
            .vrr_policy => |v| dev.vrr_policy = @backingInt(v.vrr_policy),
            .rgb_range => |r| dev.rgb_range = @backingInt(r.rgb_range),
            .name => |n| dev.setName(n.name),
            .priority => |p| dev.priority = p.priority,
            .done => {
                dev.done_count += 1;
                mgr.onDeviceDone(dev);
            },
            .removed => {
                dev.removed = true;
                for (dev.modes.items) |*m| {
                    if (!m.removed) {
                        m.removed = true;
                        conn.setHandler(m.proxy.id, null);
                        if (dev.version >= 26) m.proxy.release(conn) catch {} else conn.destroyed(m.proxy.id);
                    }
                }
                dev.modes.clearRetainingCapacity();
                dev.current_mode_id = null;
                conn.setHandler(dev.proxy.id, null);
                if (dev.version >= 21) dev.proxy.release(conn) catch {} else conn.destroyed(dev.proxy.id);
            },
            else => {},
        }
    }

    fn onModeEvent(dev: *OutputDevice, msg: *wire.Message) wl.Error!void {
        const mgr = dev.manager orelse return;
        const conn = mgr.client.conn;
        const mode_idx: usize = for (dev.modes.items, 0..) |*m, idx| {
            if (!m.removed and m.id == msg.object) break idx;
        } else return;
        const mode = &dev.modes.items[mode_idx];

        switch (try msg.decode(P.KdeOutputDeviceModeV2)) {
            .size => |s| {
                mode.width = s.width;
                mode.height = s.height;
            },
            .refresh => |r| {
                mode.refresh_mhz = r.refresh;
            },
            .preferred => {
                mode.preferred = true;
            },
            .flags => |f| {
                mode.custom = (@backingInt(f.flags) & @backingInt(P.KdeOutputDeviceModeV2.Flags.custom)) != 0;
            },
            .removed => {
                const dead_id = mode.proxy.id;
                mode.removed = true;
                if (dev.current_mode_id == dead_id) dev.current_mode_id = null;
                conn.setHandler(dead_id, null);
                if (dev.version >= 26) mode.proxy.release(conn) catch {} else conn.destroyed(dead_id);
                _ = dev.modes.swapRemove(mode_idx);
            },
            .cvt => {},
        }
    }
};

pub const VirtualStream = struct {
    proxy: P.ZkdeScreencastStreamUnstableV1,
    requested_name_buf: [64]u8 = undefined,
    requested_name_len: usize = 0,
    output_name_buf: [80]u8 = undefined,
    output_name_len: usize = 0,
    object_serial: ?u64 = null,
    node_id: ?u32 = null,
    failed_msg_buf: [256]u8 = undefined,
    failed_msg_len: usize = 0,
    failed: bool = false,
    closed: bool = false,
    released: bool = false,

    pub fn requestedName(s: *const VirtualStream) []const u8 {
        return s.requested_name_buf[0..s.requested_name_len];
    }

    pub fn outputName(s: *const VirtualStream) []const u8 {
        return s.output_name_buf[0..s.output_name_len];
    }

    pub fn failedMessage(s: *const VirtualStream) []const u8 {
        return s.failed_msg_buf[0..s.failed_msg_len];
    }

    pub fn ready(s: *const VirtualStream) bool {
        return !s.failed and !s.closed and (s.object_serial != null or s.node_id != null);
    }

    pub fn close(s: *VirtualStream, conn: *wire.Connection) void {
        if (s.released) return;
        s.released = true;
        s.closed = true;
        conn.setHandler(s.proxy.id, null);
        s.proxy.close(conn) catch {};
    }

    fn onEvent(s: *VirtualStream, msg: *wire.Message) wl.Error!void {
        switch (try msg.decode(P.ZkdeScreencastStreamUnstableV1)) {
            .serial => |ev| {
                s.object_serial = (@as(u64, ev.object_serial_hi) << 32) | @as(u64, ev.object_serial_low);
            },
            .created => |ev| {
                s.node_id = ev.node;
            },
            .failed => |ev| {
                s.failed = true;
                s.failed_msg_len = copyTrunc(&s.failed_msg_buf, ev.@"error");
            },
            .closed => {
                s.closed = true;
            },
        }
    }
};

pub const DpmsEntry = struct {
    wl_output_global: u32,
    wl_output_id: u32,
    output_name_buf: [64]u8 = undefined,
    output_name_len: usize = 0,
    proxy: P.OrgKdeKwinDpms,
    supported: bool = false,
    mode: P.OrgKdeKwinDpms.Mode = .On,
    done: bool = false,
    released: bool = false,

    pub fn outputName(d: *const DpmsEntry) []const u8 {
        return d.output_name_buf[0..d.output_name_len];
    }

    pub fn ensureOn(d: *const DpmsEntry, conn: *wire.Connection) wl.Error!void {
        if (d.released or !d.done or !d.supported) return;
        if (d.mode == .On) return;
        try d.proxy.set(conn, @backingInt(P.OrgKdeKwinDpms.Mode.On));
    }

    pub fn setMode(d: *const DpmsEntry, conn: *wire.Connection, mode: P.OrgKdeKwinDpms.Mode) wl.Error!void {
        if (d.released or !d.done or !d.supported) return;
        try d.proxy.set(conn, @backingInt(mode));
    }

    pub fn release(d: *DpmsEntry, conn: *wire.Connection) void {
        if (d.released) return;
        d.released = true;
        conn.setHandler(d.proxy.id, null);
        d.proxy.release(conn) catch {};
    }

    fn onEvent(d: *DpmsEntry, msg: *wire.Message) wl.Error!void {
        switch (try msg.decode(P.OrgKdeKwinDpms)) {
            .supported => |s| d.supported = s.supported != 0,
            .mode => |m| d.mode = @fromBackingInt(m.mode),
            .done => d.done = true,
        }
    }
};

pub const KeyState = struct {
    proxy: ?P.OrgKdeKwinKeystate = null,
    caps: bool = false,
    num: bool = false,
    scroll: bool = false,
    known: bool = false,

    fn onEvent(ks: *KeyState, msg: *wire.Message) wl.Error!void {
        switch (try msg.decode(P.OrgKdeKwinKeystate)) {
            .stateChanged => |ev| {
                const locked = ev.state == @backingInt(P.OrgKdeKwinKeystate.State.locked);
                switch (@as(P.OrgKdeKwinKeystate.Key, @fromBackingInt(ev.key))) {
                    .capslock => {
                        ks.caps = locked;
                        ks.known = true;
                    },
                    .numlock => {
                        ks.num = locked;
                        ks.known = true;
                    },
                    .scrolllock => {
                        ks.scroll = locked;
                        ks.known = true;
                    },
                    else => {},
                }
            },
        }
    }
};

pub const OutputChange = struct {
    device: P.KdeOutputDeviceV2,
    name: []const u8 = "",
    enable: ?bool = null,
    mode: ?P.KdeOutputDeviceModeV2 = null,
    transform: ?i32 = null,
    position: ?[2]i32 = null,
    scale: ?P.Fixed = null,
    priority: ?u32 = null,
    overscan: ?u32 = null,
    vrr_policy: ?P.KdeOutputConfigurationV2.VrrPolicy = null,
    rgb_range: ?P.KdeOutputConfigurationV2.RgbRange = null,
};

pub const ApplyResult = struct {
    applied: bool = false,
    failed: bool = false,
    timed_out: bool = false,
    reason_buf: [256]u8 = undefined,
    reason_len: usize = 0,

    pub fn failureReason(r: *const ApplyResult) []const u8 {
        return r.reason_buf[0..r.reason_len];
    }

    fn onEvent(r: *ApplyResult, msg: *wire.Message) wl.Error!void {
        switch (try msg.decode(P.KdeOutputConfigurationV2)) {
            .applied => r.applied = true,
            .failed => r.failed = true,
            .failure_reason => |fr| {
                r.reason_len = copyTrunc(&r.reason_buf, fr.reason);
            },
        }
    }
};

const ExpectedScale = struct {
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    scale: f64 = 1.0,

    fn name(e: *const ExpectedScale) []const u8 {
        return e.name_buf[0..e.name_len];
    }
};

pub const UserScaleEvent = struct {
    name: []const u8,
    scale: f64,
};

pub const Manager = struct {
    gpa: Allocator,
    client: *wl.Client,

    screencast: ?P.ZkdeScreencastUnstableV1 = null,
    output_management: ?P.KdeOutputManagementV2 = null,
    dpms_manager: ?P.OrgKdeKwinDpmsManager = null,
    output_registry: ?P.KdeOutputDeviceRegistryV2 = null,
    using_registry: bool = false,

    devices: std.ArrayList(*OutputDevice) = .empty,
    streams: std.ArrayList(*VirtualStream) = .empty,
    dpms_entries: std.ArrayList(*DpmsEntry) = .empty,
    keystate: KeyState = .{},

    remote_active: bool = false,
    physical_hotplug_or_reenabled: bool = false,
    user_scale_changed: bool = false,
    last_user_scale_name_buf: [64]u8 = undefined,
    last_user_scale_name_len: usize = 0,
    last_user_scale: f64 = 1.0,

    expected_scales: [multimon.max_monitors]ExpectedScale = @splat(.{}),
    expected_scale_count: usize = 0,

    pub fn init(gpa: Allocator, client: *wl.Client) Error!*Manager {
        return initTimeout(gpa, client, default_timeout_ms);
    }

    pub fn initTimeout(gpa: Allocator, client: *wl.Client, timeout_ms: i32) Error!*Manager {
        const mgr = try gpa.create(Manager);
        mgr.* = .{
            .gpa = gpa,
            .client = client,
            .screencast = client.kde_screencast,
            .output_management = client.kde_output_management,
            .dpms_manager = client.kde_dpms_manager,
        };
        errdefer mgr.deinit();

        const conn = client.conn;

        client.setRegistryListener(wl.client.RegistryListener.init(Manager, mgr, onRegistryGlobal, onRegistryRemove));

        if (try client.bindGlobal(P.KdeOutputDeviceRegistryV2, min_output_registry_version, P.KdeOutputDeviceRegistryV2.version)) |reg| {
            mgr.output_registry = reg;
            mgr.using_registry = true;
            conn.setHandler(reg.id, wire.Handler.init(Manager, mgr, onOutputRegistry));
        } else {
            for (client.globals.items) |g| {
                if (g.interface != .kde_output_device_v2) continue;
                try mgr.bindStandaloneDevice(g);
            }
        }

        if (client.kde_keystate) |ks| {
            mgr.keystate.proxy = ks;
            conn.setHandler(ks.id, wire.Handler.init(KeyState, &mgr.keystate, KeyState.onEvent));
            try ks.fetchStates(conn);
        }

        if (mgr.dpms_manager != null) {
            for (client.outputs()) |wl_out| {
                if (!wl_out.removed) _ = try mgr.attachDpmsForOutput(wl_out);
            }
        }

        try client.roundtrip(timeout_ms);
        try client.roundtrip(timeout_ms);
        return mgr;
    }

    pub fn deinit(mgr: *Manager) void {
        const conn = mgr.client.conn;
        mgr.client.setRegistryListener(null);

        if (mgr.keystate.proxy) |ks| {
            conn.setHandler(ks.id, null);
            mgr.keystate.proxy = null;
        }

        for (mgr.streams.items) |s| {
            s.close(conn);
            mgr.gpa.destroy(s);
        }
        mgr.streams.deinit(mgr.gpa);

        for (mgr.dpms_entries.items) |d| {
            d.release(conn);
            mgr.gpa.destroy(d);
        }
        mgr.dpms_entries.deinit(mgr.gpa);

        if (mgr.output_registry) |reg| {
            conn.setHandler(reg.id, null);
            reg.stop(conn) catch {};
            conn.destroyed(reg.id);
            mgr.output_registry = null;
        }

        for (mgr.devices.items) |dev| {
            for (dev.modes.items) |*m| {
                conn.setHandler(m.proxy.id, null);
                if (!m.removed and dev.version >= 26) m.proxy.release(conn) catch {};
            }
            conn.setHandler(dev.proxy.id, null);
            if (!dev.removed and dev.version >= 21) dev.proxy.release(conn) catch {};
            dev.modes.deinit(mgr.gpa);
            mgr.gpa.destroy(dev);
        }
        mgr.devices.deinit(mgr.gpa);

        conn.flush() catch {};
        mgr.gpa.destroy(mgr);
    }

    pub fn createVirtualOutput(
        mgr: *Manager,
        name: []const u8,
        width: u32,
        height: u32,
        scale: f64,
        pointer_mode: P.ZkdeScreencastUnstableV1.Pointer,
    ) Error!*VirtualStream {
        return mgr.createVirtualOutputWithDescription(name, name, width, height, scale, pointer_mode, default_timeout_ms);
    }

    pub fn createVirtualOutputWithDescription(
        mgr: *Manager,
        name: []const u8,
        description: []const u8,
        width: u32,
        height: u32,
        scale: f64,
        pointer_mode: P.ZkdeScreencastUnstableV1.Pointer,
        timeout_ms: i32,
    ) Error!*VirtualStream {
        const sc = mgr.screencast orelse return error.Unsupported;
        const conn = mgr.client.conn;
        const ver = conn.version(sc.id);
        if (ver < 2) return error.Unsupported;

        const safe_scale = if (std.math.isFinite(scale) and scale > 0) scale else 1.0;
        const fixed_scale = P.Fixed.fromFloat(safe_scale);
        const w_i32: i32 = @intCast(@min(width, @as(u32, std.math.maxInt(i32))));
        const h_i32: i32 = @intCast(@min(height, @as(u32, std.math.maxInt(i32))));

        const proxy = if (ver >= 4)
            try sc.streamVirtualOutputWithDescription(conn, name, description, w_i32, h_i32, fixed_scale, @backingInt(pointer_mode))
        else
            try sc.streamVirtualOutput(conn, name, w_i32, h_i32, fixed_scale, @backingInt(pointer_mode));

        const stream = try mgr.gpa.create(VirtualStream);
        errdefer {
            stream.close(conn);
            mgr.gpa.destroy(stream);
        }
        stream.* = .{ .proxy = proxy };
        stream.requested_name_len = copyTrunc(&stream.requested_name_buf, name);
        const full_name = virtualOutputName(&stream.output_name_buf, name) catch blk: {
            const n = copyTrunc(&stream.output_name_buf, name);
            break :blk stream.output_name_buf[0..n];
        };
        stream.output_name_len = full_name.len;

        mgr.recordExpectedScale(stream.outputName(), safe_scale);
        conn.setHandler(proxy.id, wire.Handler.init(VirtualStream, stream, VirtualStream.onEvent));
        try mgr.streams.append(mgr.gpa, stream);
        errdefer _ = mgr.detachStream(stream);

        try conn.flush();

        const deadline: ?u32 = if (timeout_ms < 0) null else wl.sys.nowMs() +% @as(u32, @intCast(timeout_ms));
        while (!stream.ready() and !stream.failed and !stream.closed) {
            var wait: i32 = -1;
            if (deadline) |d| {
                const left: i32 = @bitCast(d -% wl.sys.nowMs());
                if (left <= 0) return error.Timeout;
                wait = left;
            }
            _ = try mgr.client.dispatchTimeout(wait);
        }

        if (stream.failed) {
            log.warn("KWin screencast virtual output '{s}' failed: {s}", .{ name, stream.failedMessage() });
            return error.ScreencastFailed;
        }
        if (stream.closed) return error.Stopped;
        return stream;
    }

    pub fn closeVirtualOutput(mgr: *Manager, stream: *VirtualStream) void {
        const conn = mgr.client.conn;
        stream.close(conn);
        conn.flush() catch {};
        _ = mgr.detachStream(stream);
        mgr.gpa.destroy(stream);
    }

    fn detachStream(mgr: *Manager, stream: *VirtualStream) bool {
        for (mgr.streams.items, 0..) |s, i| {
            if (s == stream) {
                _ = mgr.streams.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn waitForOutputDevice(mgr: *Manager, output_name: []const u8, timeout_ms: i32) Error!?*OutputDevice {
        if (mgr.findReadyDeviceByName(output_name)) |d| return d;
        const deadline: ?u32 = if (timeout_ms < 0) null else wl.sys.nowMs() +% @as(u32, @intCast(timeout_ms));
        while (true) {
            if (mgr.findReadyDeviceByName(output_name)) |d| return d;
            var wait: i32 = -1;
            if (deadline) |d| {
                const left: i32 = @bitCast(d -% wl.sys.nowMs());
                if (left <= 0) return null;
                wait = left;
            }
            _ = try mgr.client.dispatchTimeout(wait);
        }
    }

    pub fn applyConfig(mgr: *Manager, changes: []const OutputChange, timeout_ms: i32) Error!ApplyResult {
        if (changes.len == 0) return .{ .applied = true };
        const om = mgr.output_management orelse return error.Unsupported;
        const conn = mgr.client.conn;

        const cfg = try om.createConfiguration(conn);
        const ver = conn.version(cfg.id);

        var result: ApplyResult = .{};
        conn.setHandler(cfg.id, wire.Handler.init(ApplyResult, &result, ApplyResult.onEvent));
        defer {
            conn.setHandler(cfg.id, null);
            cfg.destroy(conn) catch {};
            conn.flush() catch {};
        }

        for (changes) |ch| {
            if (ch.enable) |en| try cfg.enable(conn, ch.device, if (en) 1 else 0);
            if (ch.mode) |m| try cfg.mode(conn, ch.device, m);
            if (ch.transform) |t| try cfg.transform(conn, ch.device, t);
            if (ch.position) |pos| try cfg.position(conn, ch.device, pos[0], pos[1]);
            if (ch.scale) |sc| {
                try cfg.scale(conn, ch.device, sc);
                if (ch.name.len > 0 and isRdpOutput(ch.name)) {
                    mgr.recordExpectedScale(ch.name, sc.toFloat());
                } else if (mgr.findDeviceById(ch.device.id)) |dev| {
                    if (isRdpOutput(dev.name())) mgr.recordExpectedScale(dev.name(), sc.toFloat());
                }
            }
            if (ch.priority) |pr| if (ver >= 3) try cfg.setPriority(conn, ch.device, pr);
            if (ch.overscan) |ov| try cfg.overscan(conn, ch.device, ov);
            if (ch.vrr_policy) |vp| try cfg.setVrrPolicy(conn, ch.device, vp);
            if (ch.rgb_range) |rr| try cfg.setRgbRange(conn, ch.device, rr);
        }

        try cfg.apply(conn);
        try conn.flush();

        const deadline: ?u32 = if (timeout_ms < 0) null else wl.sys.nowMs() +% @as(u32, @intCast(timeout_ms));
        while (!result.applied and !result.failed) {
            var wait: i32 = -1;
            if (deadline) |d| {
                const left: i32 = @bitCast(d -% wl.sys.nowMs());
                if (left <= 0) {
                    result.timed_out = true;
                    return result;
                }
                wait = left;
            }
            _ = try mgr.client.dispatchTimeout(wait);
        }
        return result;
    }

    pub fn attachDpmsForOutput(mgr: *Manager, wl_out: *wl.Output) Error!?*DpmsEntry {
        const dpms_mgr = mgr.dpms_manager orelse return null;
        if (wl_out.removed) return null;
        for (mgr.dpms_entries.items) |d| {
            if (!d.released and d.wl_output_global == wl_out.global_name) return d;
        }
        const conn = mgr.client.conn;
        const proxy = try dpms_mgr.get(conn, wl_out.proxy);
        const entry = try mgr.gpa.create(DpmsEntry);
        errdefer {
            proxy.release(conn) catch {};
            mgr.gpa.destroy(entry);
        }
        entry.* = .{
            .wl_output_global = wl_out.global_name,
            .wl_output_id = wl_out.proxy.id,
            .proxy = proxy,
        };
        entry.output_name_len = copyTrunc(&entry.output_name_buf, wl_out.name());
        conn.setHandler(proxy.id, wire.Handler.init(DpmsEntry, entry, DpmsEntry.onEvent));
        try mgr.dpms_entries.append(mgr.gpa, entry);
        return entry;
    }

    pub fn keepAwake(mgr: *Manager) Error!void {
        mgr.syncDpmsOutputNames();
        const conn = mgr.client.conn;
        var sent = false;
        for (mgr.dpms_entries.items) |d| {
            if (d.released or !d.done or !d.supported) continue;
            if (!isRdpOutput(d.outputName())) continue;
            if (d.mode != .On) {
                try d.ensureOn(conn);
                sent = true;
            }
        }
        if (sent) try conn.flush();
    }

    pub fn setPhysicalDpms(mgr: *Manager, mode: P.OrgKdeKwinDpms.Mode) Error!void {
        mgr.syncDpmsOutputNames();
        const conn = mgr.client.conn;
        var sent = false;
        for (mgr.dpms_entries.items) |d| {
            if (d.released or !d.done or !d.supported) continue;
            if (isRdpOutput(d.outputName())) continue;
            if (d.mode != mode) {
                try d.setMode(conn, mode);
                sent = true;
            }
        }
        if (sent) try conn.flush();
    }

    fn syncDpmsOutputNames(mgr: *Manager) void {
        for (mgr.dpms_entries.items) |d| {
            if (d.released or d.output_name_len > 0) continue;
            for (mgr.client.outputs()) |o| {
                if (o.global_name == d.wl_output_global and o.name_len > 0) {
                    d.output_name_len = copyTrunc(&d.output_name_buf, o.name());
                    break;
                }
            }
        }
    }

    pub fn findDeviceByName(mgr: *const Manager, name: []const u8) ?*OutputDevice {
        for (mgr.devices.items) |d| {
            if (!d.removed and std.mem.eql(u8, d.name(), name)) return d;
        }
        return null;
    }

    pub fn findReadyDeviceByName(mgr: *const Manager, name: []const u8) ?*OutputDevice {
        for (mgr.devices.items) |d| {
            if (!d.removed and d.done_count > 0 and std.mem.eql(u8, d.name(), name)) return d;
        }
        return null;
    }

    pub fn findDeviceByUuid(mgr: *const Manager, uuid_str: []const u8) ?*OutputDevice {
        if (uuid_str.len == 0) return null;
        for (mgr.devices.items) |d| {
            if (!d.removed and std.mem.eql(u8, d.uuid(), uuid_str)) return d;
        }
        return null;
    }

    pub fn findDeviceById(mgr: *const Manager, obj_id: u32) ?*OutputDevice {
        for (mgr.devices.items) |d| {
            if (!d.removed and d.id == obj_id) return d;
        }
        return null;
    }

    pub fn activeDevices(mgr: *const Manager, arena: Allocator) Allocator.Error![]const *const OutputDevice {
        var list: std.ArrayList(*const OutputDevice) = .empty;
        for (mgr.devices.items) |d| {
            if (!d.removed) try list.append(arena, d);
        }
        return list.toOwnedSlice(arena);
    }

    pub fn takePhysicalHotplug(mgr: *Manager) bool {
        const v = mgr.physical_hotplug_or_reenabled;
        mgr.physical_hotplug_or_reenabled = false;
        return v;
    }

    pub fn takeUserScaleChanged(mgr: *Manager) ?UserScaleEvent {
        if (!mgr.user_scale_changed) return null;
        mgr.user_scale_changed = false;
        return .{
            .name = mgr.last_user_scale_name_buf[0..mgr.last_user_scale_name_len],
            .scale = mgr.last_user_scale,
        };
    }

    pub fn recordExpectedScale(mgr: *Manager, output_name: []const u8, scale: f64) void {
        if (output_name.len == 0 or !std.math.isFinite(scale) or scale <= 0) return;
        for (mgr.expected_scales[0..mgr.expected_scale_count]) |*e| {
            if (std.mem.eql(u8, e.name(), output_name)) {
                e.scale = scale;
                return;
            }
        }
        if (mgr.expected_scale_count >= mgr.expected_scales.len) return;
        var slot = &mgr.expected_scales[mgr.expected_scale_count];
        slot.name_len = copyTrunc(&slot.name_buf, output_name);
        slot.scale = scale;
        mgr.expected_scale_count += 1;
    }

    fn expectedScaleFor(mgr: *const Manager, output_name: []const u8) ?f64 {
        for (mgr.expected_scales[0..mgr.expected_scale_count]) |*e| {
            if (std.mem.eql(u8, e.name(), output_name)) return e.scale;
        }
        return null;
    }

    fn onDeviceDone(mgr: *Manager, dev: *OutputDevice) void {
        defer {
            dev.was_new = false;
            dev.prev_enabled = dev.enabled;
            dev.prev_scale_fixed = dev.scale_fixed;
        }
        if (!mgr.remote_active) return;

        const dname = dev.name();
        if (isPhysicalOutput(dname)) {
            if (dev.was_new or (!dev.prev_enabled and dev.enabled)) {
                mgr.physical_hotplug_or_reenabled = true;
            }
        } else if (isRdpOutput(dname)) {
            const cur_scale = dev.scale();
            if (!dev.was_new and dev.scale_fixed != dev.prev_scale_fixed) {
                const expected = mgr.expectedScaleFor(dname);
                if (expected == null or @abs(cur_scale - expected.?) > 0.005) {
                    mgr.user_scale_changed = true;
                    mgr.last_user_scale_name_len = copyTrunc(&mgr.last_user_scale_name_buf, dname);
                    mgr.last_user_scale = cur_scale;
                }
            }
        }
    }

    fn onOutputRegistry(mgr: *Manager, msg: *wire.Message) wl.Error!void {
        const conn = mgr.client.conn;
        switch (try msg.decode(P.KdeOutputDeviceRegistryV2)) {
            .finished => {
                if (mgr.output_registry) |reg| {
                    conn.setHandler(reg.id, null);
                    conn.destroyed(reg.id);
                    mgr.output_registry = null;
                }
            },
            .output => |ev| {
                const dev = try mgr.gpa.create(OutputDevice);
                errdefer mgr.gpa.destroy(dev);
                dev.* = .{
                    .manager = mgr,
                    .id = ev.output.id,
                    .proxy = ev.output,
                    .version = conn.version(ev.output.id),
                };
                try mgr.devices.append(mgr.gpa, dev);
                conn.setHandler(ev.output.id, wire.Handler.init(OutputDevice, dev, OutputDevice.onEvent));
            },
        }
    }

    fn bindStandaloneDevice(mgr: *Manager, g: wl.client.Global) wl.Error!void {
        for (mgr.devices.items) |d| {
            if (!d.removed and d.global_name == g.name) return;
        }
        const proxy = (try mgr.client.bindGlobalName(g.name, P.KdeOutputDeviceV2, g.version, 1, P.KdeOutputDeviceV2.version)) orelse return;
        const dev = try mgr.gpa.create(OutputDevice);
        errdefer mgr.gpa.destroy(dev);
        dev.* = .{
            .manager = mgr,
            .id = proxy.id,
            .global_name = g.name,
            .proxy = proxy,
            .version = mgr.client.conn.version(proxy.id),
        };
        try mgr.devices.append(mgr.gpa, dev);
        mgr.client.conn.setHandler(proxy.id, wire.Handler.init(OutputDevice, dev, OutputDevice.onEvent));
    }

    fn onRegistryGlobal(mgr: *Manager, g: wl.client.Global) wl.Error!void {
        switch (g.interface) {
            .kde_output_device_v2 => if (!mgr.using_registry) {
                try mgr.bindStandaloneDevice(g);
            },
            .wl_output => if (mgr.dpms_manager != null) {
                for (mgr.client.outputs()) |o| {
                    if (!o.removed and o.global_name == g.name) {
                        _ = mgr.attachDpmsForOutput(o) catch {};
                        break;
                    }
                }
            },
            .zkde_screencast_unstable_v1 => if (mgr.screencast == null) {
                mgr.screencast = mgr.client.kde_screencast;
            },
            .kde_output_management_v2 => if (mgr.output_management == null) {
                mgr.output_management = mgr.client.kde_output_management;
            },
            .org_kde_kwin_dpms_manager => if (mgr.dpms_manager == null) {
                mgr.dpms_manager = mgr.client.kde_dpms_manager;
            },
            .org_kde_kwin_keystate => if (mgr.keystate.proxy == null) {
                if (mgr.client.kde_keystate) |ks| {
                    mgr.keystate.proxy = ks;
                    mgr.client.conn.setHandler(ks.id, wire.Handler.init(KeyState, &mgr.keystate, KeyState.onEvent));
                    ks.fetchStates(mgr.client.conn) catch {};
                }
            },
            else => {},
        }
    }

    fn onRegistryRemove(mgr: *Manager, global_name: u32) void {
        const conn = mgr.client.conn;
        for (mgr.dpms_entries.items) |d| {
            if (!d.released and d.wl_output_global == global_name) {
                d.release(conn);
            }
        }
        if (!mgr.using_registry) {
            for (mgr.devices.items) |dev| {
                if (!dev.removed and dev.global_name == global_name) {
                    dev.removed = true;
                    for (dev.modes.items) |*m| {
                        if (!m.removed) {
                            m.removed = true;
                            conn.setHandler(m.proxy.id, null);
                            if (dev.version >= 26) m.proxy.release(conn) catch {} else conn.destroyed(m.proxy.id);
                        }
                    }
                    conn.setHandler(dev.proxy.id, null);
                    if (dev.version >= 21) dev.proxy.release(conn) catch {} else conn.destroyed(dev.proxy.id);
                }
            }
        }
    }
};

pub const SavedOutput = struct {
    uuid: []const u8,
    name: []const u8,
    enabled: bool,
    x: i32,
    y: i32,
    scale: f64,
    transform: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    refresh_mhz: i32 = 0,
    priority: u32 = 0,
    overscan: u32 = 0,
    vrr_policy: u32 = 0,
    rgb_range: u32 = 0,
};

const JsonBool = struct {
    v: bool,

    pub fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !JsonBool {
        const tok = try source.peekNextTokenType();
        if (tok != .true and tok != .false) return error.UnexpectedToken;
        return .{ .v = try std.json.innerParse(bool, gpa, source, options) };
    }
};

const JsonSavedOutput = struct {
    uuid: hypr.JsonStr = .{},
    name: hypr.JsonStr = .{},
    enabled: JsonBool,
    x: hypr.JsonNum(i32),
    y: hypr.JsonNum(i32),
    scale: hypr.JsonNum(f64),
    transform: hypr.JsonNum(i32) = .{ .v = 0 },
    width: hypr.JsonNum(i32) = .{ .v = 0 },
    height: hypr.JsonNum(i32) = .{ .v = 0 },
    refresh_mhz: hypr.JsonNum(i32) = .{ .v = 0 },
    priority: hypr.JsonNum(u32) = .{ .v = 0 },
    overscan: hypr.JsonNum(u32) = .{ .v = 0 },
    vrr_policy: hypr.JsonNum(u32) = .{ .v = 0 },
    rgb_range: hypr.JsonNum(u32) = .{ .v = 0 },
};

const JsonSnapshot = struct {
    version: hypr.JsonNum(u32) = .{ .v = 1 },
    outputs: []const JsonSavedOutput,
};

pub const RestoreSnapshot = struct {
    outputs: []SavedOutput,

    pub fn capture(arena: Allocator, devices: []const *const OutputDevice) Allocator.Error!RestoreSnapshot {
        var list: std.ArrayList(SavedOutput) = .empty;
        for (devices) |d| {
            if (d.removed) continue;
            if (isRdpOutput(d.name())) continue;
            if (d.name().len == 0 and d.uuid().len == 0) continue;
            const m = d.effectiveMode();
            try list.append(arena, .{
                .uuid = try arena.dupe(u8, d.uuid()),
                .name = try arena.dupe(u8, d.name()),
                .enabled = d.enabled,
                .x = d.x,
                .y = d.y,
                .scale = d.scale(),
                .transform = d.transform,
                .width = if (m) |mm| mm.width else 0,
                .height = if (m) |mm| mm.height else 0,
                .refresh_mhz = if (m) |mm| mm.refresh_mhz else 0,
                .priority = d.priority,
                .overscan = d.overscan,
                .vrr_policy = d.vrr_policy,
                .rgb_range = d.rgb_range,
            });
        }
        return .{ .outputs = try list.toOwnedSlice(arena) };
    }

    pub fn captureMerged(
        arena: Allocator,
        existing: ?RestoreSnapshot,
        devices: []const *const OutputDevice,
    ) Allocator.Error!RestoreSnapshot {
        const base = existing orelse return capture(arena, devices);
        var list: std.ArrayList(SavedOutput) = .empty;
        for (base.outputs) |o| {
            try list.append(arena, .{
                .uuid = try arena.dupe(u8, o.uuid),
                .name = try arena.dupe(u8, o.name),
                .enabled = o.enabled,
                .x = o.x,
                .y = o.y,
                .scale = o.scale,
                .transform = o.transform,
                .width = o.width,
                .height = o.height,
                .refresh_mhz = o.refresh_mhz,
                .priority = o.priority,
                .overscan = o.overscan,
                .vrr_policy = o.vrr_policy,
                .rgb_range = o.rgb_range,
            });
        }
        for (devices) |d| {
            if (d.removed or isRdpOutput(d.name())) continue;
            if (d.name().len == 0 and d.uuid().len == 0) continue;
            if (containsOutput(list.items, d.uuid(), d.name())) continue;
            const m = d.effectiveMode();
            try list.append(arena, .{
                .uuid = try arena.dupe(u8, d.uuid()),
                .name = try arena.dupe(u8, d.name()),
                .enabled = d.enabled,
                .x = d.x,
                .y = d.y,
                .scale = d.scale(),
                .transform = d.transform,
                .width = if (m) |mm| mm.width else 0,
                .height = if (m) |mm| mm.height else 0,
                .refresh_mhz = if (m) |mm| mm.refresh_mhz else 0,
                .priority = d.priority,
                .overscan = d.overscan,
                .vrr_policy = d.vrr_policy,
                .rgb_range = d.rgb_range,
            });
        }
        return .{ .outputs = try list.toOwnedSlice(arena) };
    }

    pub fn toJson(self: RestoreSnapshot, gpa: Allocator) Allocator.Error![]u8 {
        const Wire = struct {
            version: u32 = 1,
            outputs: []const SavedOutput,
        };
        return std.json.Stringify.valueAlloc(gpa, Wire{ .version = 1, .outputs = self.outputs }, .{});
    }

    pub fn fromJson(arena: Allocator, json_in: []const u8) Error!RestoreSnapshot {
        const trimmed = std.mem.trim(u8, json_in, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidSnapshot;
        const parsed = std.json.parseFromSliceLeaky(JsonSnapshot, arena, trimmed, .{
            .ignore_unknown_fields = true,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidSnapshot;

        if (parsed.version.v != 1) return error.InvalidSnapshot;

        const out = try arena.alloc(SavedOutput, parsed.outputs.len);
        for (parsed.outputs, out) |jo, *o| {
            if (jo.uuid.s.len == 0 and jo.name.s.len == 0) return error.InvalidSnapshot;
            if (!std.math.isFinite(jo.scale.v) or jo.scale.v <= 0 or jo.scale.v > 10.0) return error.InvalidSnapshot;
            if (jo.transform.v < 0 or jo.transform.v > 7) return error.InvalidSnapshot;
            if (jo.width.v < 0 or jo.height.v < 0 or jo.refresh_mhz.v < 0) return error.InvalidSnapshot;
            o.* = .{
                .uuid = jo.uuid.s,
                .name = jo.name.s,
                .enabled = jo.enabled.v,
                .x = jo.x.v,
                .y = jo.y.v,
                .scale = jo.scale.v,
                .transform = jo.transform.v,
                .width = jo.width.v,
                .height = jo.height.v,
                .refresh_mhz = jo.refresh_mhz.v,
                .priority = jo.priority.v,
                .overscan = jo.overscan.v,
                .vrr_policy = jo.vrr_policy.v,
                .rgb_range = jo.rgb_range.v,
            };
        }
        return .{ .outputs = out };
    }

    pub fn writeFile(self: RestoreSnapshot, gpa: Allocator, path: [:0]const u8) Error!void {
        const json = try self.toJson(gpa);
        defer gpa.free(json);
        try ini.writeAtomic(path, json);
    }

    pub fn readFile(arena: Allocator, path: [:0]const u8) Error!?RestoreSnapshot {
        const raw = (try ini.readFile(arena, path)) orelse return null;
        return try fromJson(arena, raw);
    }

    pub fn removeFile(path: [:0]const u8) void {
        _ = c.unlink(path.ptr);
    }
};

fn containsOutput(outputs: []const SavedOutput, uuid_str: []const u8, name_str: []const u8) bool {
    for (outputs) |o| {
        if (uuid_str.len > 0 and std.mem.eql(u8, o.uuid, uuid_str)) return true;
        if (name_str.len > 0 and std.mem.eql(u8, o.name, name_str)) return true;
    }
    return false;
}

pub fn neverDark(arena: Allocator, snapshot: RestoreSnapshot) Allocator.Error!RestoreSnapshot {
    if (!allSavedOff(snapshot.outputs)) return snapshot;
    const duped = try arena.dupe(SavedOutput, snapshot.outputs);
    for (duped) |*o| {
        if (!isRdpOutput(o.name)) o.enabled = true;
    }
    return .{ .outputs = duped };
}

fn allSavedOff(outputs: []const SavedOutput) bool {
    var any_on = false;
    var any_off = false;
    for (outputs) |o| {
        if (isRdpOutput(o.name)) continue;
        if (o.enabled) any_on = true else any_off = true;
    }
    return any_off and !any_on;
}

fn allDevicesOff(devices: []const *const OutputDevice) bool {
    var any_on = false;
    var any_off = false;
    for (devices) |d| {
        if (d.removed or !isPhysicalOutput(d.name())) continue;
        if (d.enabled) any_on = true else any_off = true;
    }
    return any_off and !any_on;
}

fn logicalWidth(width: i32, height: i32, transform: i32, scale_val: f64) i32 {
    const rotated = @mod(transform, 2) == 1;
    const raw_px = if (rotated) height else width;
    if (raw_px <= 0) return 0;
    const sc = if (std.math.isFinite(scale_val) and scale_val > 0) scale_val else 1.0;
    const px: f64 = @floatFromInt(raw_px);
    return @intFromFloat(@min(@ceil(px / sc), @as(f64, @floatFromInt(std.math.maxInt(i32)))));
}

pub fn rdpBaseX(devices: []const *const OutputDevice) i32 {
    const all_off = allDevicesOff(devices);
    var x: i32 = 0;
    for (devices) |d| {
        if (d.removed or !isPhysicalOutput(d.name())) continue;
        if (!d.enabled and !all_off) continue;
        const m = d.effectiveMode() orelse continue;
        const logical = logicalWidth(m.width, m.height, d.transform, d.scale());
        if (logical <= 0) continue;
        x = @max(x, d.x +| logical);
    }
    return x;
}

fn findPlannedDevice(devices: []const *const OutputDevice, plan_name: []const u8) ?*const OutputDevice {
    var kbuf: [80]u8 = undefined;
    const kwin_name = kwinNameForPlan(&kbuf, plan_name) catch plan_name;
    for (devices) |d| {
        if (d.removed) continue;
        if (std.mem.eql(u8, d.name(), kwin_name) or std.mem.eql(u8, d.name(), plan_name)) return d;
    }
    return null;
}

fn findSavedDevice(devices: []const *const OutputDevice, saved: SavedOutput) ?*const OutputDevice {
    if (saved.uuid.len > 0) {
        for (devices) |d| {
            if (!d.removed and d.uuid().len > 0 and std.mem.eql(u8, d.uuid(), saved.uuid)) return d;
        }
    }
    if (saved.name.len > 0) {
        for (devices) |d| {
            if (!d.removed and std.mem.eql(u8, d.name(), saved.name)) return d;
        }
    }
    return null;
}

pub fn planEnterConfig(
    arena: Allocator,
    devices: []const *const OutputDevice,
    rdp_plan: *const multimon.SessionPlan,
) Error![]OutputChange {
    if (rdp_plan.count == 0 or rdp_plan.count > multimon.max_monitors) return error.InvalidPlan;

    var changes: std.ArrayList(OutputChange) = .empty;
    for (rdp_plan.outputs[0..rdp_plan.count], 0..) |*o, i| {
        const dev = findPlannedDevice(devices, o.name()) orelse return error.MissingVirtualOutput;
        const sc: f64 = if (o.scale_k > 0) @as(f64, @floatFromInt(o.scale_k)) / 120.0 else 1.0;
        try changes.append(arena, .{
            .device = dev.proxy,
            .name = dev.name(),
            .enable = true,
            .position = .{ o.x, o.y },
            .scale = P.Fixed.fromFloat(sc),
            .transform = @intCast(@backingInt(P.KdeOutputDeviceV2.Transform.normal)),
            .priority = @intCast(i + 1),
        });
    }

    for (devices) |d| {
        if (d.removed or !isPhysicalOutput(d.name()) or !d.enabled) continue;
        try changes.append(arena, .{
            .device = d.proxy,
            .name = d.name(),
            .enable = false,
        });
    }

    return changes.toOwnedSlice(arena);
}

pub fn planRelayoutConfig(
    arena: Allocator,
    devices: []const *const OutputDevice,
    rdp_plan: *const multimon.SessionPlan,
) Error![]OutputChange {
    return planEnterConfig(arena, devices, rdp_plan);
}

pub fn planRestoreConfig(
    arena: Allocator,
    devices: []const *const OutputDevice,
    snapshot: RestoreSnapshot,
) Error![]OutputChange {
    const effective = try neverDark(arena, snapshot);
    var changes: std.ArrayList(OutputChange) = .empty;
    var enabled_any = false;
    var phys_right_edge: i32 = 0;
    var phys_min_y: i32 = 0;
    var max_phys_priority: u32 = 0;

    for (effective.outputs) |saved| {
        if (isRdpOutput(saved.name)) continue;
        const dev = findSavedDevice(devices, saved) orelse continue;

        if (!saved.enabled) {
            if (dev.enabled) {
                try changes.append(arena, .{
                    .device = dev.proxy,
                    .name = dev.name(),
                    .enable = false,
                });
            }
            continue;
        }

        const mode = dev.findMode(saved.width, saved.height, saved.refresh_mhz);
        const sc = if (std.math.isFinite(saved.scale) and saved.scale > 0) saved.scale else 1.0;
        const prio = if (saved.priority > 0) saved.priority else max_phys_priority + 1;
        try changes.append(arena, .{
            .device = dev.proxy,
            .name = dev.name(),
            .enable = true,
            .mode = if (mode) |m| m.proxy else null,
            .position = .{ saved.x, saved.y },
            .scale = P.Fixed.fromFloat(sc),
            .transform = saved.transform,
            .priority = prio,
            .overscan = if (dev.capabilities & P.KdeOutputDeviceV2.Capability.overscan != 0) saved.overscan else null,
            .vrr_policy = if (dev.capabilities & P.KdeOutputDeviceV2.Capability.vrr != 0) @fromBackingInt(saved.vrr_policy) else null,
            .rgb_range = if (dev.capabilities & P.KdeOutputDeviceV2.Capability.rgb_range != 0) @fromBackingInt(saved.rgb_range) else null,
        });
        const mode_w = if (mode) |m| m.width else saved.width;
        const mode_h = if (mode) |m| m.height else saved.height;
        const right = saved.x +| logicalWidth(mode_w, mode_h, saved.transform, sc);
        if (!enabled_any) {
            phys_right_edge = right;
            phys_min_y = saved.y;
        } else {
            phys_right_edge = @max(phys_right_edge, right);
            phys_min_y = @min(phys_min_y, saved.y);
        }
        max_phys_priority = @max(max_phys_priority, prio);
        enabled_any = true;
    }

    if (!enabled_any) {
        changes.clearRetainingCapacity();
        phys_right_edge = 0;
        phys_min_y = 0;
        max_phys_priority = 0;
        var fallback_prio: u32 = 1;
        for (devices) |d| {
            if (d.removed or !isPhysicalOutput(d.name())) continue;
            const mode = d.effectiveMode();
            const sc = d.scale();
            try changes.append(arena, .{
                .device = d.proxy,
                .name = d.name(),
                .enable = true,
                .mode = if (mode) |m| m.proxy else null,
                .position = .{ d.x, d.y },
                .scale = P.Fixed.fromFloat(sc),
                .transform = d.transform,
                .priority = fallback_prio,
            });
            const right = d.x +| if (mode) |m| logicalWidth(m.width, m.height, d.transform, sc) else 0;
            if (!enabled_any) {
                phys_right_edge = right;
                phys_min_y = d.y;
            } else {
                phys_right_edge = @max(phys_right_edge, right);
                phys_min_y = @min(phys_min_y, d.y);
            }
            max_phys_priority = fallback_prio;
            fallback_prio += 1;
            enabled_any = true;
        }
    }

    if (enabled_any) {
        var next_rdp_x = phys_right_edge;
        var next_prio = max_phys_priority + 1;
        for (devices) |d| {
            if (d.removed or !isRdpOutput(d.name()) or !d.enabled) continue;
            try changes.append(arena, .{
                .device = d.proxy,
                .name = d.name(),
                .enable = true,
                .position = .{ next_rdp_x, phys_min_y },
                .priority = next_prio,
            });
            const mode = d.effectiveMode();
            next_rdp_x +|= if (mode) |m| logicalWidth(m.width, m.height, d.transform, d.scale()) else 0;
            next_prio += 1;
        }
    }

    return changes.toOwnedSlice(arena);
}

pub fn planDarkenPhysical(
    arena: Allocator,
    devices: []const *const OutputDevice,
) Error![]OutputChange {
    var has_active_rdp = false;
    for (devices) |d| {
        if (!d.removed and isRdpOutput(d.name()) and d.enabled) {
            has_active_rdp = true;
            break;
        }
    }
    if (!has_active_rdp) return error.NoActiveVirtualOutput;

    var changes: std.ArrayList(OutputChange) = .empty;
    for (devices) |d| {
        if (d.removed or !isPhysicalOutput(d.name()) or !d.enabled) continue;
        try changes.append(arena, .{
            .device = d.proxy,
            .name = d.name(),
            .enable = false,
        });
    }
    return changes.toOwnedSlice(arena);
}

const testing = std.testing;

fn makeTestDevice(
    arena: Allocator,
    id: u32,
    name: []const u8,
    uuid_str: []const u8,
    enabled: bool,
    x: i32,
    y: i32,
    scale: f64,
    transform: i32,
    modes_in: []const Mode,
    current_mode_id: ?u32,
) !*OutputDevice {
    const dev = try arena.create(OutputDevice);
    dev.* = .{
        .id = id,
        .proxy = .{ .id = id },
        .version = 26,
        .x = x,
        .y = y,
        .scale_fixed = P.Fixed.fromFloat(scale),
        .transform = transform,
        .enabled = enabled,
        .current_mode_id = current_mode_id,
        .done_count = 1,
    };
    dev.setName(name);
    dev.setUuid(uuid_str);
    for (modes_in) |m| try dev.modes.append(arena, m);
    return dev;
}

fn findChange(changes: []const OutputChange, name: []const u8) ?OutputChange {
    for (changes) |ch| {
        if (std.mem.eql(u8, ch.name, name)) return ch;
    }
    return null;
}

test "kde outputs: virtual naming and physical/RDP classification" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Virtual-RDP-1", try virtualOutputName(&buf, "RDP-1"));
    try testing.expectEqualStrings("Virtual-RDP-16", try kwinNameForPlan(&buf, "RDP-16"));
    try testing.expectEqualStrings("Virtual-RDP-2", try kwinNameForPlan(&buf, "Virtual-RDP-2"));

    try testing.expect(isRdpOutput("Virtual-RDP-1"));
    try testing.expect(isRdpOutput("RDP-1"));
    try testing.expect(!isPhysicalOutput("Virtual-RDP-1"));
    try testing.expect(!isPhysicalOutput("RDP-1"));
    try testing.expect(!isPhysicalOutput(""));
    try testing.expect(isPhysicalOutput("DP-1"));
    try testing.expect(isPhysicalOutput("eDP-1"));
    try testing.expect(isPhysicalOutput("Virtual-0"));
}

test "kde outputs: OutputDevice.toMonitorState and findMode matching" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dev = try makeTestDevice(a, 10, "DP-1", "uuid-dp1", true, 1440, 0, 1.5, 1, &.{
        .{ .id = 100, .proxy = .{ .id = 100 }, .width = 3840, .height = 2160, .refresh_mhz = 59951, .preferred = true },
        .{ .id = 101, .proxy = .{ .id = 101 }, .width = 3840, .height = 2160, .refresh_mhz = 144000 },
        .{ .id = 102, .proxy = .{ .id = 102 }, .width = 1920, .height = 1080, .refresh_mhz = 60000, .removed = true },
    }, 101);
    dev.setModel("Dell U2723QE");

    const ms = dev.toMonitorState(3);
    try testing.expectEqualStrings("DP-1", ms.name);
    try testing.expectEqual(@as(u32, 3840), ms.width);
    try testing.expectEqual(@as(u32, 2160), ms.height);
    try testing.expectApproxEqAbs(@as(f64, 144.0), ms.refresh, 1e-6);
    try testing.expectEqual(@as(i32, 1440), ms.x);
    try testing.expectApproxEqAbs(@as(f64, 1.5), ms.scale, 1e-3);
    try testing.expectEqual(@as(u8, 1), ms.transform);
    try testing.expect(!ms.disabled);
    try testing.expectEqual(@as(i64, 3), ms.id);
    try testing.expectEqualStrings("Dell U2723QE", ms.description);

    try testing.expectEqual(@as(u32, 101), dev.findMode(3840, 2160, 144000).?.id);
    try testing.expectEqual(@as(u32, 100), dev.findMode(3840, 2160, 60000).?.id);
    try testing.expectEqual(@as(u32, 100), dev.findMode(1920, 1080, 60000).?.id);
}

test "kde outputs: rdpBaseX handles mixed DPI, 90/270 rotation, disabled monitors, and all-off fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const edp = try makeTestDevice(a, 1, "eDP-1", "u1", true, 0, 0, 2.0, 0, &.{.{ .id = 11, .proxy = .{ .id = 11 }, .width = 2880, .height = 1800, .refresh_mhz = 120000 }}, 11);
    const dp1 = try makeTestDevice(a, 2, "DP-1", "u2", true, 1440, 0, 1.5, 0, &.{.{ .id = 12, .proxy = .{ .id = 12 }, .width = 3840, .height = 2160, .refresh_mhz = 160000 }}, 12);
    const dp2 = try makeTestDevice(a, 3, "DP-2", "u3", true, 4000, 0, 1.0, 1, &.{.{ .id = 13, .proxy = .{ .id = 13 }, .width = 2560, .height = 1440, .refresh_mhz = 60000 }}, 13);
    const hdmi = try makeTestDevice(a, 4, "HDMI-A-1", "u4", false, 8000, 0, 1.0, 0, &.{.{ .id = 14, .proxy = .{ .id = 14 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 14);
    const rdp = try makeTestDevice(a, 5, "Virtual-RDP-1", "u5", true, 9000, 0, 1.0, 0, &.{.{ .id = 15, .proxy = .{ .id = 15 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 15);

    try testing.expectEqual(@as(i32, 5440), rdpBaseX(&.{ edp, dp1, dp2, hdmi, rdp }));

    dp2.transform = 3;
    try testing.expectEqual(@as(i32, 5440), rdpBaseX(&.{ edp, dp1, dp2 }));

    edp.enabled = false;
    dp1.enabled = false;
    dp2.enabled = false;
    try testing.expectEqual(@as(i32, 9920), rdpBaseX(&.{ edp, dp1, dp2, hdmi }));

    const bad_scale = try makeTestDevice(a, 6, "DP-3", "u6", true, 0, 0, 1.0, 0, &.{.{ .id = 16, .proxy = .{ .id = 16 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 16);
    bad_scale.scale_fixed = @fromBackingInt(0);
    try testing.expectEqual(@as(i32, 1920), rdpBaseX(&.{bad_scale}));
}

test "kde outputs: neverDark mirrors Hyprland console.zig semantics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mixed = [_]SavedOutput{
        .{ .uuid = "u1", .name = "DP-1", .enabled = true, .x = 0, .y = 0, .scale = 1.0 },
        .{ .uuid = "u2", .name = "DP-2", .enabled = false, .x = 1920, .y = 0, .scale = 1.0 },
    };
    const res1 = try neverDark(a, .{ .outputs = &mixed });
    try testing.expect(res1.outputs[0].enabled);
    try testing.expect(!res1.outputs[1].enabled);

    var all_off = [_]SavedOutput{
        .{ .uuid = "u1", .name = "DP-1", .enabled = false, .x = 0, .y = 0, .scale = 1.0 },
        .{ .uuid = "u2", .name = "eDP-1", .enabled = false, .x = 1920, .y = 0, .scale = 2.0 },
    };
    const res2 = try neverDark(a, .{ .outputs = &all_off });
    try testing.expect(res2.outputs[0].enabled);
    try testing.expect(res2.outputs[1].enabled);

    const res3 = try neverDark(a, .{ .outputs = &.{} });
    try testing.expectEqual(@as(usize, 0), res3.outputs.len);
}

test "kde outputs: planEnterConfig single monitor enables Virtual-RDP-1 and darkens only enabled physical monitors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const edp = try makeTestDevice(a, 1, "eDP-1", "u1", true, 0, 0, 2.0, 0, &.{.{ .id = 11, .proxy = .{ .id = 11 }, .width = 2880, .height = 1800, .refresh_mhz = 120000 }}, 11);
    const dp1 = try makeTestDevice(a, 2, "DP-1", "u2", true, 1440, 0, 1.5, 0, &.{.{ .id = 12, .proxy = .{ .id = 12 }, .width = 3840, .height = 2160, .refresh_mhz = 160000 }}, 12);
    const hdmi = try makeTestDevice(a, 3, "HDMI-A-1", "u3", false, 0, 0, 1.0, 0, &.{.{ .id = 13, .proxy = .{ .id = 13 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 13);
    const v1 = try makeTestDevice(a, 4, "Virtual-RDP-1", "uv1", true, 4000, 0, 1.0, 0, &.{.{ .id = 14, .proxy = .{ .id = 14 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 14);

    var l: multimon.Layout = .{ .count = 1 };
    l.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true, .attributes = .{ .desktop_scale_factor = 125, .device_scale_factor = 100 } };
    const plan = try multimon.planSession(&l, .{ .base_x = rdpBaseX(&.{ edp, dp1, hdmi }) });

    const changes = try planEnterConfig(a, &.{ edp, dp1, hdmi, v1 }, &plan);
    try testing.expectEqual(@as(usize, 3), changes.len);

    const c_v1 = findChange(changes, "Virtual-RDP-1").?;
    try testing.expectEqual(@as(?bool, true), c_v1.enable);
    try testing.expectEqual([2]i32{ 4000, 0 }, c_v1.position.?);
    try testing.expectApproxEqAbs(@as(f64, 1.25), c_v1.scale.?.toFloat(), 0.01);
    try testing.expectEqual(@as(?u32, 1), c_v1.priority);

    try testing.expectEqual(@as(?bool, false), findChange(changes, "eDP-1").?.enable);
    try testing.expectEqual(@as(?bool, false), findChange(changes, "DP-1").?.enable);
    try testing.expect(findChange(changes, "HDMI-A-1") == null);
}

test "kde outputs: planEnterConfig refuses when Virtual-RDP-* is missing (never disables last output)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "u1", true, 0, 0, 1.0, 0, &.{.{ .id = 11, .proxy = .{ .id = 11 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 11);
    var l: multimon.Layout = .{ .count = 1 };
    l.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true };
    const plan = try multimon.planSession(&l, .{ .base_x = 1920 });

    try testing.expectError(error.MissingVirtualOutput, planEnterConfig(a, &.{dp1}, &plan));
}

test "kde outputs: planEnterConfig scales from 2 up to 16 monitors with mixed DPI fractional scales" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scales = [_]u32{ 100, 125, 150, 200 };
    const phys = try makeTestDevice(a, 1, "DP-1", "up1", true, 0, 0, 1.0, 0, &.{.{ .id = 10, .proxy = .{ .id = 10 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 10);

    for ([_]usize{ 2, 4, 16 }) |n| {
        var l: multimon.Layout = .{ .count = n };
        var devs: std.ArrayList(*const OutputDevice) = .empty;
        try devs.append(a, phys);
        for (0..n) |i| {
            l.monitors[i] = .{
                .left = @intCast(i * 1920),
                .top = 0,
                .width = 1920,
                .height = 1080,
                .primary = (i == 0),
                .attributes = .{ .desktop_scale_factor = scales[i % scales.len], .device_scale_factor = 100 },
            };
            var nbuf: [32]u8 = undefined;
            const vname = try std.fmt.bufPrint(&nbuf, "Virtual-RDP-{d}", .{i + 1});
            const vdev = try makeTestDevice(a, @intCast(100 + i), vname, vname, true, 0, 0, 1.0, 0, &.{.{ .id = @intCast(200 + i), .proxy = .{ .id = @intCast(200 + i) }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, @intCast(200 + i));
            try devs.append(a, vdev);
        }
        const plan = try multimon.planSession(&l, .{ .base_x = 1920 });
        const changes = try planEnterConfig(a, devs.items, &plan);
        try testing.expectEqual(n + 1, changes.len);
        for (0..n) |i| {
            try testing.expectEqual(@as(?bool, true), changes[i].enable);
            try testing.expectEqual(@as(?u32, @intCast(i + 1)), changes[i].priority);
            const expected_scale = @as(f64, @floatFromInt(plan.outputs[i].scale_k)) / 120.0;
            try testing.expectApproxEqAbs(expected_scale, changes[i].scale.?.toFloat(), 0.01);
            try testing.expectEqual([2]i32{ plan.outputs[i].x, plan.outputs[i].y }, changes[i].position.?);
        }
        try testing.expectEqual(@as(?bool, false), findChange(changes, "DP-1").?.enable);
    }
}

test "kde outputs: planRelayoutConfig updates Virtual-RDP-* positions/scales and keeps physical dark" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "u1", false, 0, 0, 1.0, 0, &.{.{ .id = 11, .proxy = .{ .id = 11 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 11);
    const v1 = try makeTestDevice(a, 2, "Virtual-RDP-1", "uv1", true, 1920, 0, 1.0, 0, &.{.{ .id = 12, .proxy = .{ .id = 12 }, .width = 2560, .height = 1440, .refresh_mhz = 60000 }}, 12);
    const v2 = try makeTestDevice(a, 3, "Virtual-RDP-2", "uv2", true, 3840, 0, 1.0, 0, &.{.{ .id = 13, .proxy = .{ .id = 13 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 13);

    var l: multimon.Layout = .{ .count = 2 };
    l.monitors[0] = .{ .left = 0, .top = 0, .width = 2560, .height = 1440, .primary = true, .attributes = .{ .desktop_scale_factor = 150, .device_scale_factor = 100 } };
    l.monitors[1] = .{ .left = 2560, .top = 0, .width = 1920, .height = 1080, .attributes = .{ .desktop_scale_factor = 100, .device_scale_factor = 100 } };
    const plan = try multimon.planSession(&l, .{ .base_x = 1920 });

    const changes = try planRelayoutConfig(a, &.{ dp1, v1, v2 }, &plan);
    try testing.expectEqual(@as(usize, 2), changes.len);
    const c1 = findChange(changes, "Virtual-RDP-1").?;
    const c2 = findChange(changes, "Virtual-RDP-2").?;
    try testing.expectApproxEqAbs(@as(f64, 1.5), c1.scale.?.toFloat(), 0.01);
    try testing.expectApproxEqAbs(@as(f64, 1.0), c2.scale.?.toFloat(), 0.01);
    try testing.expectEqual(@as(?u32, 1), c1.priority);
    try testing.expectEqual(@as(?u32, 2), c2.priority);
    try testing.expect(c2.position.?[0] > c1.position.?[0]);
}

test "kde outputs: planRestoreConfig restores rotated modes, capabilities, UUID match, and keeps disabled monitor off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1-renamed", "uuid-dp1", false, 0, 0, 1.0, 0, &.{
        .{ .id = 10, .proxy = .{ .id = 10 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
        .{ .id = 11, .proxy = .{ .id = 11 }, .width = 3840, .height = 2160, .refresh_mhz = 144000, .preferred = true },
    }, null);
    dp1.capabilities = P.KdeOutputDeviceV2.Capability.overscan | P.KdeOutputDeviceV2.Capability.vrr | P.KdeOutputDeviceV2.Capability.rgb_range;

    const dp2 = try makeTestDevice(a, 2, "DP-2", "uuid-dp2", false, 0, 0, 1.0, 0, &.{
        .{ .id = 20, .proxy = .{ .id = 20 }, .width = 2560, .height = 1440, .refresh_mhz = 75000, .preferred = true },
    }, null);
    const hdmi = try makeTestDevice(a, 3, "HDMI-A-1", "uuid-hdmi", false, 0, 0, 1.0, 0, &.{
        .{ .id = 30, .proxy = .{ .id = 30 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, null);
    const v1 = try makeTestDevice(a, 4, "Virtual-RDP-1", "uv1", true, 5000, 0, 1.0, 0, &.{
        .{ .id = 40, .proxy = .{ .id = 40 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 40);

    var saved = [_]SavedOutput{
        .{ .uuid = "uuid-dp1", .name = "DP-1", .enabled = true, .x = 0, .y = 0, .scale = 1.5, .transform = 0, .width = 3840, .height = 2160, .refresh_mhz = 144000, .priority = 1, .overscan = 5, .vrr_policy = 2, .rgb_range = 1 },
        .{ .uuid = "uuid-dp2", .name = "DP-2", .enabled = true, .x = 2560, .y = 0, .scale = 1.25, .transform = 3, .width = 2560, .height = 1440, .refresh_mhz = 75000, .priority = 2 },
        .{ .uuid = "uuid-hdmi", .name = "HDMI-A-1", .enabled = false, .x = 0, .y = 0, .scale = 1.0, .transform = 0, .width = 1920, .height = 1080, .refresh_mhz = 60000, .priority = 3 },
    };

    const changes = try planRestoreConfig(a, &.{ dp1, dp2, hdmi, v1 }, .{ .outputs = &saved });
    try testing.expectEqual(@as(usize, 3), changes.len);
    try testing.expect(findChange(changes, "HDMI-A-1") == null);
    const rv1 = findChange(changes, "Virtual-RDP-1").?;
    try testing.expectEqual(@as(?bool, true), rv1.enable);
    try testing.expectEqual([2]i32{ 3712, 0 }, rv1.position.?);
    try testing.expectEqual(@as(?u32, 3), rv1.priority);

    const r1 = findChange(changes, "DP-1-renamed").?;
    try testing.expectEqual(@as(?bool, true), r1.enable);
    try testing.expectEqual(@as(u32, 11), r1.mode.?.id);
    try testing.expectEqual([2]i32{ 0, 0 }, r1.position.?);
    try testing.expectApproxEqAbs(@as(f64, 1.5), r1.scale.?.toFloat(), 0.01);
    try testing.expectEqual(@as(?u32, 1), r1.priority);
    try testing.expectEqual(@as(?u32, 5), r1.overscan);
    try testing.expectEqual(@as(?P.KdeOutputConfigurationV2.VrrPolicy, .automatic), r1.vrr_policy);
    try testing.expectEqual(@as(?P.KdeOutputConfigurationV2.RgbRange, .full), r1.rgb_range);

    const r2 = findChange(changes, "DP-2").?;
    try testing.expectEqual(@as(?i32, 3), r2.transform);
    try testing.expectEqual(@as(u32, 20), r2.mode.?.id);
    try testing.expectEqual(@as(?u32, null), r2.overscan);
    try testing.expectEqual(@as(?P.KdeOutputConfigurationV2.VrrPolicy, null), r2.vrr_policy);
    try testing.expectEqual(@as(?P.KdeOutputConfigurationV2.RgbRange, null), r2.rgb_range);
}

test "kde outputs: planRestoreConfig neverDark fallback when primary unplugged or all saved disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp2 = try makeTestDevice(a, 2, "DP-2", "uuid-dp2", false, 0, 0, 1.0, 0, &.{
        .{ .id = 20, .proxy = .{ .id = 20 }, .width = 1920, .height = 1080, .refresh_mhz = 60000, .preferred = true },
    }, null);

    var all_off = [_]SavedOutput{
        .{ .uuid = "uuid-dp2", .name = "DP-2", .enabled = false, .x = 0, .y = 0, .scale = 1.0, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    };
    const ch_a = try planRestoreConfig(a, &.{dp2}, .{ .outputs = &all_off });
    try testing.expectEqual(@as(usize, 1), ch_a.len);
    try testing.expectEqual(@as(?bool, true), ch_a[0].enable);

    var unplugged_primary = [_]SavedOutput{
        .{ .uuid = "uuid-dp1-gone", .name = "DP-1", .enabled = true, .x = 0, .y = 0, .scale = 1.0, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
        .{ .uuid = "uuid-dp2", .name = "DP-2", .enabled = false, .x = 1920, .y = 0, .scale = 1.0, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    };
    const ch_b = try planRestoreConfig(a, &.{dp2}, .{ .outputs = &unplugged_primary });
    try testing.expectEqual(@as(usize, 1), ch_b.len);
    try testing.expectEqual(@as(?bool, true), ch_b[0].enable);
    try testing.expectEqualStrings("DP-2", ch_b[0].name);
}

test "kde outputs: planRestoreConfig shifts Virtual-RDP-* right of physical outputs with unique lower priorities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const phys = try makeTestDevice(a, 1, "Virtual-1", "uuid-v1", false, 0, 0, 1.0, 0, &.{
        .{ .id = 10, .proxy = .{ .id = 10 }, .width = 1280, .height = 800, .refresh_mhz = 60000, .preferred = true },
    }, null);
    const rdp1 = try makeTestDevice(a, 2, "Virtual-RDP-1", "uuid-rdp1", true, 0, 0, 1.0, 0, &.{
        .{ .id = 20, .proxy = .{ .id = 20 }, .width = 1280, .height = 800, .refresh_mhz = 60000 },
    }, 20);
    rdp1.priority = 1;
    const rdp2 = try makeTestDevice(a, 3, "Virtual-RDP-2", "uuid-rdp2", true, 1280, 0, 1.0, 0, &.{
        .{ .id = 30, .proxy = .{ .id = 30 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 30);
    rdp2.priority = 2;

    var saved = [_]SavedOutput{
        .{ .uuid = "uuid-v1", .name = "Virtual-1", .enabled = true, .x = 0, .y = 0, .scale = 1.0, .transform = 0, .width = 1280, .height = 800, .refresh_mhz = 60000, .priority = 1 },
    };

    const changes = try planRestoreConfig(a, &.{ phys, rdp1, rdp2 }, .{ .outputs = &saved });
    try testing.expectEqual(@as(usize, 3), changes.len);

    const c_phys = findChange(changes, "Virtual-1").?;
    try testing.expectEqual([2]i32{ 0, 0 }, c_phys.position.?);
    try testing.expectEqual(@as(?u32, 1), c_phys.priority);

    const c_rdp1 = findChange(changes, "Virtual-RDP-1").?;
    try testing.expectEqual([2]i32{ 1280, 0 }, c_rdp1.position.?);
    try testing.expectEqual(@as(?u32, 2), c_rdp1.priority);

    const c_rdp2 = findChange(changes, "Virtual-RDP-2").?;
    try testing.expectEqual([2]i32{ 2560, 0 }, c_rdp2.position.?);
    try testing.expectEqual(@as(?u32, 3), c_rdp2.priority);
}

test "kde outputs: hotplugged physical monitor recorded via captureMerged and darkened via planDarkenPhysical" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "uuid-dp1", true, 0, 0, 1.5, 0, &.{
        .{ .id = 10, .proxy = .{ .id = 10 }, .width = 3840, .height = 2160, .refresh_mhz = 60000 },
    }, 10);
    const snap1 = try RestoreSnapshot.capture(a, &.{dp1});
    try testing.expectEqual(@as(usize, 1), snap1.outputs.len);

    dp1.enabled = false;
    const v1 = try makeTestDevice(a, 2, "Virtual-RDP-1", "uv1", true, 2560, 0, 1.0, 0, &.{
        .{ .id = 20, .proxy = .{ .id = 20 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 20);
    const hdmi_new = try makeTestDevice(a, 3, "HDMI-A-1", "uuid-hdmi", true, 0, 0, 1.0, 0, &.{
        .{ .id = 30, .proxy = .{ .id = 30 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 30);

    const merged = try RestoreSnapshot.captureMerged(a, snap1, &.{ dp1, v1, hdmi_new });
    try testing.expectEqual(@as(usize, 2), merged.outputs.len);
    try testing.expectEqualStrings("DP-1", merged.outputs[0].name);
    try testing.expect(merged.outputs[0].enabled);
    try testing.expectEqualStrings("HDMI-A-1", merged.outputs[1].name);
    try testing.expect(merged.outputs[1].enabled);

    const dark = try planDarkenPhysical(a, &.{ dp1, v1, hdmi_new });
    try testing.expectEqual(@as(usize, 1), dark.len);
    try testing.expectEqualStrings("HDMI-A-1", dark[0].name);
    try testing.expectEqual(@as(?bool, false), dark[0].enable);

    v1.enabled = false;
    try testing.expectError(error.NoActiveVirtualOutput, planDarkenPhysical(a, &.{ dp1, v1, hdmi_new }));
}

test "kde outputs: RestoreSnapshot JSON roundtrip and malformed/empty rejection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var outputs = [_]SavedOutput{
        .{
            .uuid = "08801f51-1e6f-45f9-8774-a40d9772961b",
            .name = "DP-1",
            .enabled = true,
            .x = -1920,
            .y = 120,
            .scale = 1.75,
            .transform = 1,
            .width = 3840,
            .height = 2160,
            .refresh_mhz = 143998,
            .priority = 1,
            .overscan = 3,
            .vrr_policy = 2,
            .rgb_range = 1,
        },
        .{
            .uuid = "11111111-2222-3333-4444-555555555555",
            .name = "eDP-1",
            .enabled = false,
            .x = 0,
            .y = 0,
            .scale = 2.0,
            .transform = 0,
            .width = 2880,
            .height = 1800,
            .refresh_mhz = 120000,
            .priority = 2,
        },
    };
    const orig: RestoreSnapshot = .{ .outputs = &outputs };
    const json = try orig.toJson(testing.allocator);
    defer testing.allocator.free(json);

    const parsed = try RestoreSnapshot.fromJson(a, json);
    try testing.expectEqual(@as(usize, 2), parsed.outputs.len);
    try testing.expectEqualStrings(outputs[0].uuid, parsed.outputs[0].uuid);
    try testing.expectEqualStrings(outputs[0].name, parsed.outputs[0].name);
    try testing.expectEqual(outputs[0].enabled, parsed.outputs[0].enabled);
    try testing.expectEqual(outputs[0].x, parsed.outputs[0].x);
    try testing.expectEqual(outputs[0].y, parsed.outputs[0].y);
    try testing.expectApproxEqAbs(outputs[0].scale, parsed.outputs[0].scale, 1e-6);
    try testing.expectEqual(outputs[0].transform, parsed.outputs[0].transform);
    try testing.expectEqual(outputs[0].width, parsed.outputs[0].width);
    try testing.expectEqual(outputs[0].height, parsed.outputs[0].height);
    try testing.expectEqual(outputs[0].refresh_mhz, parsed.outputs[0].refresh_mhz);
    try testing.expectEqual(outputs[0].priority, parsed.outputs[0].priority);
    try testing.expectEqual(outputs[0].overscan, parsed.outputs[0].overscan);
    try testing.expectEqual(outputs[0].vrr_policy, parsed.outputs[0].vrr_policy);
    try testing.expectEqual(outputs[0].rgb_range, parsed.outputs[0].rgb_range);
    try testing.expect(!parsed.outputs[1].enabled);

    const bad_inputs = [_][]const u8{
        "",
        "   \n\t ",
        "{",
        "[]",
        "{}",
        "{\"version\":99,\"outputs\":[]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"\",\"name\":\"\",\"enabled\":true,\"x\":0,\"y\":0,\"scale\":1.0}]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"u\",\"name\":\"DP-1\",\"enabled\":true,\"x\":0,\"y\":0,\"scale\":0}]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"u\",\"name\":\"DP-1\",\"enabled\":true,\"x\":0,\"y\":0,\"scale\":-1.5}]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"u\",\"name\":\"DP-1\",\"enabled\":true,\"x\":\"0\",\"y\":0,\"scale\":1.0}]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"u\",\"name\":\"DP-1\",\"enabled\":1,\"x\":0,\"y\":0,\"scale\":1.0}]}",
        "{\"version\":1,\"outputs\":[{\"uuid\":\"u\",\"name\":\"DP-1\",\"enabled\":true,\"x\":0,\"y\":0,\"scale\":1.0,\"transform\":9}]}",
    };
    for (bad_inputs) |bad| {
        try testing.expectError(error.InvalidSnapshot, RestoreSnapshot.fromJson(a, bad));
    }
}

test "kde outputs: RestoreSnapshot atomic file write, read, and remove" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var pbuf: [160]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pbuf, "/tmp/omastation-kde-restore-test-{d}.json", .{c.getpid()}, 0);
    RestoreSnapshot.removeFile(path);
    defer RestoreSnapshot.removeFile(path);

    try testing.expectEqual(@as(?RestoreSnapshot, null), try RestoreSnapshot.readFile(a, path));

    var outs = [_]SavedOutput{
        .{ .uuid = "u-1", .name = "DP-1", .enabled = true, .x = 0, .y = 0, .scale = 1.25, .width = 2560, .height = 1440, .refresh_mhz = 144000, .priority = 1 },
    };
    const snap: RestoreSnapshot = .{ .outputs = &outs };
    try snap.writeFile(testing.allocator, path);

    const loaded = (try RestoreSnapshot.readFile(a, path)).?;
    try testing.expectEqual(@as(usize, 1), loaded.outputs.len);
    try testing.expectEqualStrings("u-1", loaded.outputs[0].uuid);
    try testing.expectApproxEqAbs(@as(f64, 1.25), loaded.outputs[0].scale, 1e-6);

    RestoreSnapshot.removeFile(path);
    try testing.expectEqual(@as(?RestoreSnapshot, null), try RestoreSnapshot.readFile(a, path));
}

const FakeKwin = struct {
    gpa: Allocator,
    fd: wl.sys.Fd,
    tx: *wire.Connection,
    inbuf: [1 << 16]u8 = undefined,
    in_len: usize = 0,
    objects: std.AutoHashMapUnmanaged(u32, P.Interface) = .empty,
    next_server_id: u32 = wire.server_id_start,
    stop: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    advertise_registry: bool = true,
    registry_version: u32 = 26,
    screencast_version: u32 = 6,
    fail_screencast: bool = false,
    fail_next_config_reason: ?[]const u8 = null,

    bound_registry_version: std.atomic.Value(u32) = .init(0),
    used_with_description: std.atomic.Value(bool) = .init(false),
    dpms_set_mode: std.atomic.Value(u32) = .init(99),
    config_apply_count: std.atomic.Value(u32) = .init(0),
    config_enable_count: std.atomic.Value(u32) = .init(0),
    config_scale_count: std.atomic.Value(u32) = .init(0),
    config_priority_count: std.atomic.Value(u32) = .init(0),
    stream_closed_count: std.atomic.Value(u32) = .init(0),
    keystate_fetched: std.atomic.Value(bool) = .init(false),

    wl_registry_id: u32 = 0,
    output_registry_id: u32 = 0,
    dp1_dev_id: u32 = 0,
    v1_dev_id: u32 = 0,
    inject_action: std.atomic.Value(u8) = .init(0),
    inject_done: std.atomic.Value(u32) = .init(0),

    fn init(gpa: Allocator, fd: wl.sys.Fd) !*FakeKwin {
        const f = try gpa.create(FakeKwin);
        f.* = .{ .gpa = gpa, .fd = fd, .tx = try wire.Connection.initFd(gpa, fd) };
        return f;
    }

    fn deinit(f: *FakeKwin) void {
        f.objects.deinit(f.gpa);
        f.tx.deinit();
        f.gpa.destroy(f);
    }

    fn allocServerId(f: *FakeKwin) u32 {
        const id = f.next_server_id;
        f.next_server_id += 1;
        return id;
    }

    fn send(f: *FakeKwin, id: u32, opcode: u16, args: []const wire.Arg) !void {
        try f.tx.request(id, opcode, args);
    }

    fn run(f: *FakeKwin) void {
        f.loop() catch |e| switch (e) {
            error.ConnectionClosed => {},
            else => f.err = e,
        };
    }

    fn loop(f: *FakeKwin) !void {
        while (!f.stop.load(.acquire)) {
            try f.checkInject();
            switch (try wl.sys.pollFd(f.fd, false, 5)) {
                .timeout => continue,
                .hangup, .ready => {},
            }
            const res = wl.sys.recvMsg(f.fd, f.inbuf[f.in_len..], false) catch |e| switch (e) {
                error.ConnectionClosed => return,
                else => return e,
            };
            for (res.fds[0..res.nfds]) |x| wl.sys.close(x);
            f.in_len += res.len;
            var off: usize = 0;
            while (f.in_len - off >= 8) {
                const id = std.mem.readInt(u32, f.inbuf[off..][0..4], .little);
                const word = std.mem.readInt(u32, f.inbuf[off + 4 ..][0..4], .little);
                const size: usize = word >> 16;
                if (size < 8) return error.BadRequest;
                if (f.in_len - off < size) break;
                try f.handle(id, @truncate(word), f.inbuf[off + 8 .. off + size]);
                off += size;
            }
            std.mem.copyForwards(u8, f.inbuf[0 .. f.in_len - off], f.inbuf[off..f.in_len]);
            f.in_len -= off;
            try f.tx.flush();
        }
    }

    fn sendDeviceProps(
        f: *FakeKwin,
        dev_id: u32,
        name: []const u8,
        uuid_str: []const u8,
        enabled: bool,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        refresh: i32,
        scale: f64,
        priority: u32,
    ) !void {
        const mode_id = f.allocServerId();
        try f.objects.put(f.gpa, mode_id, .kde_output_device_mode_v2);
        try f.send(dev_id, 2, &.{.{ .new_id = mode_id }});
        try f.send(mode_id, 0, &.{ .{ .int = w }, .{ .int = h } });
        try f.send(mode_id, 1, &.{.{ .int = refresh }});
        try f.send(mode_id, 2, &.{});
        try f.send(dev_id, 0, &.{ .{ .int = x }, .{ .int = y }, .{ .int = 600 }, .{ .int = 340 }, .{ .int = 0 }, .{ .string = "FakeMake" }, .{ .string = "FakeModel" }, .{ .int = 0 } });
        if (enabled) try f.send(dev_id, 1, &.{.{ .object = mode_id }});
        try f.send(dev_id, 4, &.{.{ .fixed = P.Fixed.fromFloat(scale) }});
        try f.send(dev_id, 6, &.{.{ .int = if (enabled) 1 else 0 }});
        try f.send(dev_id, 7, &.{.{ .string = uuid_str }});
        try f.send(dev_id, 10, &.{.{ .uint = P.KdeOutputDeviceV2.Capability.disable | P.KdeOutputDeviceV2.Capability.vrr }});
        try f.send(dev_id, 14, &.{.{ .string = name }});
        try f.send(dev_id, 34, &.{.{ .uint = priority }});
        try f.send(dev_id, 3, &.{});
    }

    fn emitRegistryOutput(
        f: *FakeKwin,
        name: []const u8,
        uuid_str: []const u8,
        enabled: bool,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        refresh: i32,
        scale: f64,
        priority: u32,
    ) !u32 {
        const dev_id = f.allocServerId();
        try f.objects.put(f.gpa, dev_id, .kde_output_device_v2);
        try f.send(f.output_registry_id, 1, &.{.{ .new_id = dev_id }});
        try f.sendDeviceProps(dev_id, name, uuid_str, enabled, x, y, w, h, refresh, scale, priority);
        return dev_id;
    }

    fn checkInject(f: *FakeKwin) !void {
        const act = f.inject_action.swap(0, .acq_rel);
        switch (act) {
            1 => {
                if (f.dp1_dev_id != 0) {
                    try f.send(f.dp1_dev_id, 6, &.{.{ .int = 1 }});
                    try f.send(f.dp1_dev_id, 3, &.{});
                    try f.tx.flush();
                }
                _ = f.inject_done.fetchAdd(1, .acq_rel);
            },
            2 => {
                if (f.v1_dev_id != 0) {
                    try f.send(f.v1_dev_id, 4, &.{.{ .fixed = P.Fixed.fromFloat(1.75) }});
                    try f.send(f.v1_dev_id, 3, &.{});
                    try f.tx.flush();
                }
                _ = f.inject_done.fetchAdd(1, .acq_rel);
            },
            3 => {
                if (f.wl_registry_id != 0) {
                    try f.send(f.wl_registry_id, 0, &.{ .{ .uint = 502 }, .{ .string = "kde_output_device_v2" }, .{ .uint = 18 } });
                    try f.tx.flush();
                }
                _ = f.inject_done.fetchAdd(1, .acq_rel);
            },
            4 => {
                if (f.v1_dev_id != 0) {
                    try f.send(f.v1_dev_id, 4, &.{.{ .fixed = P.Fixed.fromFloat(1.5) }});
                    try f.send(f.v1_dev_id, 3, &.{});
                    try f.tx.flush();
                }
                _ = f.inject_done.fetchAdd(1, .acq_rel);
            },
            5 => {
                if (f.v1_dev_id != 0) {
                    try f.send(f.v1_dev_id, 36, &.{});
                    try f.tx.flush();
                }
                _ = f.inject_done.fetchAdd(1, .acq_rel);
            },
            else => {},
        }
    }

    fn handle(f: *FakeKwin, id: u32, opcode: u16, body: []const u8) !void {
        var r: wire.ArgReader = .{ .body = body };
        const iface = if (id == 1) P.Interface.wl_display else f.objects.get(id) orelse return error.UnknownObject;
        switch (iface) {
            .wl_display => switch (opcode) {
                0 => {
                    const cb = try r.newId();
                    try f.send(cb, 0, &.{.{ .uint = 1 }});
                    try f.send(1, 1, &.{.{ .uint = cb }});
                },
                1 => {
                    const reg = try r.newId();
                    f.wl_registry_id = reg;
                    try f.objects.put(f.gpa, reg, .wl_registry);
                    try f.send(reg, 0, &.{ .{ .uint = 1 }, .{ .string = "wl_output" }, .{ .uint = 4 } });
                    try f.send(reg, 0, &.{ .{ .uint = 2 }, .{ .string = "zkde_screencast_unstable_v1" }, .{ .uint = f.screencast_version } });
                    try f.send(reg, 0, &.{ .{ .uint = 3 }, .{ .string = "kde_output_management_v2" }, .{ .uint = 22 } });
                    try f.send(reg, 0, &.{ .{ .uint = 4 }, .{ .string = "org_kde_kwin_dpms_manager" }, .{ .uint = 1 } });
                    try f.send(reg, 0, &.{ .{ .uint = 5 }, .{ .string = "org_kde_kwin_keystate" }, .{ .uint = 5 } });
                    if (f.advertise_registry) {
                        try f.send(reg, 0, &.{ .{ .uint = 6 }, .{ .string = "kde_output_device_registry_v2" }, .{ .uint = f.registry_version } });
                    }
                    if (!f.advertise_registry or f.registry_version < min_output_registry_version) {
                        try f.send(reg, 0, &.{ .{ .uint = 501 }, .{ .string = "kde_output_device_v2" }, .{ .uint = 18 } });
                    }
                },
                else => return error.BadRequest,
            },
            .wl_registry => {
                const gname = try r.uint();
                const iname = try r.string();
                const ver = try r.uint();
                const nid = try r.newId();
                const bi = P.Interface.fromName(iname) orelse return error.BadBind;
                try f.objects.put(f.gpa, nid, bi);
                switch (bi) {
                    .wl_output => {
                        try f.send(nid, 4, &.{.{ .string = "Virtual-RDP-1" }});
                        try f.send(nid, 2, &.{});
                    },
                    .kde_output_device_registry_v2 => {
                        if (ver < min_output_registry_version) {
                            try f.send(1, 0, &.{ .{ .object = nid }, .{ .uint = 0 }, .{ .string = "unsupported version" } });
                            return;
                        }
                        f.bound_registry_version.store(ver, .release);
                        f.output_registry_id = nid;
                        f.dp1_dev_id = try f.emitRegistryOutput("DP-1", "uuid-dp1", true, 0, 0, 2560, 1440, 144000, 1.25, 1);
                        _ = try f.emitRegistryOutput("HDMI-A-1", "uuid-hdmi", false, 2048, 0, 1920, 1080, 60000, 1.0, 2);
                    },
                    .kde_output_device_v2 => {
                        if (gname == 501) {
                            f.dp1_dev_id = nid;
                            try f.sendDeviceProps(nid, "DP-1", "uuid-dp1", true, 0, 0, 1920, 1080, 60000, 1.0, 1);
                        } else if (gname == 502) {
                            try f.sendDeviceProps(nid, "HDMI-A-2", "uuid-hdmi2", true, 1920, 0, 1280, 720, 60000, 1.0, 2);
                        }
                    },
                    else => {},
                }
            },
            .org_kde_kwin_keystate => switch (opcode) {
                0 => {
                    f.keystate_fetched.store(true, .release);
                    try f.send(id, 0, &.{ .{ .uint = 0 }, .{ .uint = 2 } });
                    try f.send(id, 0, &.{ .{ .uint = 1 }, .{ .uint = 2 } });
                    try f.send(id, 0, &.{ .{ .uint = 2 }, .{ .uint = 0 } });
                },
                1 => {
                    _ = f.objects.remove(id);
                    try f.send(1, 1, &.{.{ .uint = id }});
                },
                else => {},
            },
            .org_kde_kwin_dpms_manager => if (opcode == 0) {
                const nid = try r.newId();
                _ = try r.object();
                try f.objects.put(f.gpa, nid, .org_kde_kwin_dpms);
                try f.send(nid, 0, &.{.{ .uint = 1 }});
                try f.send(nid, 1, &.{.{ .uint = 1 }});
                try f.send(nid, 2, &.{});
            },
            .org_kde_kwin_dpms => switch (opcode) {
                0 => f.dpms_set_mode.store(try r.uint(), .release),
                1 => {
                    _ = f.objects.remove(id);
                    try f.send(1, 1, &.{.{ .uint = id }});
                },
                else => {},
            },
            .zkde_screencast_unstable_v1 => switch (opcode) {
                2 => {
                    _ = f.objects.remove(id);
                    try f.send(1, 1, &.{.{ .uint = id }});
                },
                3, 5 => {
                    const sid = try r.newId();
                    const req_name = try r.string();
                    if (opcode == 5) {
                        f.used_with_description.store(true, .release);
                        _ = try r.string();
                    }
                    const w = try r.int();
                    const h = try r.int();
                    const sc = try r.fixed();
                    _ = try r.uint();
                    try f.objects.put(f.gpa, sid, .zkde_screencast_stream_unstable_v1);
                    if (f.fail_screencast) {
                        try f.send(sid, 2, &.{.{ .string = "virtual output denied" }});
                        return;
                    }
                    if (f.screencast_version >= 6) {
                        try f.send(sid, 3, &.{ .{ .uint = 0x0000_0001 }, .{ .uint = 0x0000_002a } });
                    }
                    try f.send(sid, 1, &.{.{ .uint = 77 }});
                    if (f.output_registry_id != 0) {
                        var nbuf: [80]u8 = undefined;
                        const kname = try virtualOutputName(&nbuf, req_name);
                        f.v1_dev_id = try f.emitRegistryOutput(kname, "uuid-vrdp1", true, 2048, 0, w, h, 60000, sc.toFloat(), 3);
                    }
                },
                else => {},
            },
            .zkde_screencast_stream_unstable_v1 => if (opcode == 0) {
                _ = f.stream_closed_count.fetchAdd(1, .acq_rel);
                _ = f.objects.remove(id);
                try f.send(1, 1, &.{.{ .uint = id }});
            },
            .kde_output_management_v2 => if (opcode == 0) {
                const cid = try r.newId();
                try f.objects.put(f.gpa, cid, .kde_output_configuration_v2);
            },
            .kde_output_configuration_v2 => switch (opcode) {
                0 => {
                    _ = try r.object();
                    _ = try r.int();
                    _ = f.config_enable_count.fetchAdd(1, .acq_rel);
                },
                4 => {
                    _ = try r.object();
                    _ = try r.fixed();
                    _ = f.config_scale_count.fetchAdd(1, .acq_rel);
                },
                11 => {
                    _ = try r.object();
                    _ = try r.uint();
                    _ = f.config_priority_count.fetchAdd(1, .acq_rel);
                },
                5 => {
                    _ = f.config_apply_count.fetchAdd(1, .acq_rel);
                    if (f.fail_next_config_reason) |reason| {
                        f.fail_next_config_reason = null;
                        try f.send(id, 2, &.{.{ .string = reason }});
                        try f.send(id, 1, &.{});
                    } else {
                        try f.send(id, 0, &.{});
                    }
                },
                6 => {
                    _ = f.objects.remove(id);
                    try f.send(1, 1, &.{.{ .uint = id }});
                },
                else => {},
            },
            .kde_output_device_registry_v2 => if (opcode == 0) {
                try f.send(id, 0, &.{});
                _ = f.objects.remove(id);
            },
            .kde_output_device_v2, .kde_output_device_mode_v2, .wl_output => {
                _ = f.objects.remove(id);
                if (id < wire.server_id_start) try f.send(1, 1, &.{.{ .uint = id }});
            },
            else => {},
        }
    }
};

fn triggerInject(fake: *FakeKwin, action: u8) !void {
    const before = fake.inject_done.load(.acquire);
    fake.inject_action.store(action, .release);
    const t0 = wl.sys.nowMs();
    while (fake.inject_done.load(.acquire) == before) {
        if (wl.sys.nowMs() -% t0 > 2000) return error.Timeout;
        std.Thread.yield() catch {};
    }
}

test "kde outputs wire: registry v26, screencast v6 serial+created, output management apply/fail, DPMS, keystate, hotplug & user-scale" {
    const sp = try wl.sys.socketPair();
    const fake = try FakeKwin.init(testing.allocator, sp[1]);
    const th = try std.Thread.spawn(.{}, FakeKwin.run, .{fake});

    const client = try wl.Client.connectFd(testing.allocator, sp[0], .{ .timeout_ms = 2000 });
    defer {
        client.deinit();
        fake.stop.store(true, .release);
        th.join();
        const ferr = fake.err;
        fake.deinit();
        if (ferr) |e| std.debug.panic("fake kwin error: {t}", .{e});
    }

    const mgr = try Manager.initTimeout(testing.allocator, client, 2000);
    defer mgr.deinit();

    try testing.expect(mgr.using_registry);
    try testing.expectEqual(@as(u32, 26), fake.bound_registry_version.load(.acquire));
    const dp1 = mgr.findDeviceByName("DP-1").?;
    try testing.expect(dp1.enabled);
    try testing.expectEqualStrings("uuid-dp1", dp1.uuid());
    try testing.expectApproxEqAbs(@as(f64, 1.25), dp1.scale(), 0.01);
    try testing.expectEqual(@as(i32, 2560), dp1.currentMode().?.width);
    const hdmi = mgr.findDeviceByName("HDMI-A-1").?;
    try testing.expect(!hdmi.enabled);

    try testing.expect(fake.keystate_fetched.load(.acquire));
    try testing.expect(mgr.keystate.known and mgr.keystate.caps and mgr.keystate.num and !mgr.keystate.scroll);

    try mgr.keepAwake();
    try client.roundtrip(2000);
    try testing.expectEqual(@as(u32, 0), fake.dpms_set_mode.load(.acquire));

    const stream = try mgr.createVirtualOutput("RDP-1", 1920, 1080, 1.0, .metadata);
    try testing.expect(fake.used_with_description.load(.acquire));
    try testing.expectEqualStrings("Virtual-RDP-1", stream.outputName());
    try testing.expectEqual(@as(?u64, (@as(u64, 1) << 32) | 0x2a), stream.object_serial);
    try testing.expectEqual(@as(?u32, 77), stream.node_id);

    const v1 = (try mgr.waitForOutputDevice("Virtual-RDP-1", 2000)).?;
    try testing.expectEqualStrings("Virtual-RDP-1", v1.name());

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var layout: multimon.Layout = .{ .count = 1 };
    layout.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true };
    const active = try mgr.activeDevices(arena.allocator());
    const plan = try multimon.planSession(&layout, .{ .base_x = rdpBaseX(active) });
    const enter_changes = try planEnterConfig(arena.allocator(), active, &plan);
    const apply_ok = try mgr.applyConfig(enter_changes, 2000);
    try testing.expect(apply_ok.applied and !apply_ok.failed and !apply_ok.timed_out);
    try testing.expectEqual(@as(u32, 1), fake.config_apply_count.load(.acquire));
    try testing.expectEqual(@as(u32, 2), fake.config_enable_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), fake.config_scale_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), fake.config_priority_count.load(.acquire));

    fake.fail_next_config_reason = "Disabling all outputs through configuration changes is not allowed";
    const apply_fail = try mgr.applyConfig(&.{.{ .device = dp1.proxy, .enable = false }}, 2000);
    try testing.expect(apply_fail.failed and !apply_fail.applied);
    try testing.expectEqualStrings("Disabling all outputs through configuration changes is not allowed", apply_fail.failureReason());

    dp1.enabled = false;
    dp1.prev_enabled = false;
    mgr.remote_active = true;

    try triggerInject(fake, 1);
    try client.roundtrip(2000);
    try testing.expect(mgr.takePhysicalHotplug());
    try testing.expect(!mgr.takePhysicalHotplug());

    try triggerInject(fake, 2);
    try client.roundtrip(2000);
    const sc_ev = mgr.takeUserScaleChanged().?;
    try testing.expectEqualStrings("Virtual-RDP-1", sc_ev.name);
    try testing.expectApproxEqAbs(@as(f64, 1.75), sc_ev.scale, 0.01);
    try testing.expect(mgr.takeUserScaleChanged() == null);

    mgr.closeVirtualOutput(stream);
    try client.roundtrip(2000);
    try testing.expectEqual(@as(u32, 1), fake.stream_closed_count.load(.acquire));
}

test "kde outputs wire: Plasma 6.4 fallback (standalone kde_output_device_v2, registry < 21 ignored, screencast v2, hotplug)" {
    const sp = try wl.sys.socketPair();
    const fake = try FakeKwin.init(testing.allocator, sp[1]);
    fake.advertise_registry = true;
    fake.registry_version = 20;
    fake.screencast_version = 2;
    const th = try std.Thread.spawn(.{}, FakeKwin.run, .{fake});

    const client = try wl.Client.connectFd(testing.allocator, sp[0], .{ .timeout_ms = 2000 });
    defer {
        client.deinit();
        fake.stop.store(true, .release);
        th.join();
        const ferr = fake.err;
        fake.deinit();
        if (ferr) |e| std.debug.panic("fake kwin error: {t}", .{e});
    }

    const mgr = try Manager.initTimeout(testing.allocator, client, 2000);
    defer mgr.deinit();

    try testing.expect(!mgr.using_registry);
    try testing.expectEqual(@as(u32, 0), fake.bound_registry_version.load(.acquire));
    try testing.expect(mgr.findDeviceByName("DP-1") != null);

    const stream = try mgr.createVirtualOutput("RDP-1", 1280, 720, 1.0, .metadata);
    try testing.expect(!fake.used_with_description.load(.acquire));
    try testing.expectEqual(@as(?u64, null), stream.object_serial);
    try testing.expectEqual(@as(?u32, 77), stream.node_id);
    mgr.closeVirtualOutput(stream);

    mgr.remote_active = true;
    try triggerInject(fake, 3);
    try client.roundtrip(2000);
    try client.roundtrip(2000);
    try testing.expect(mgr.findDeviceByName("HDMI-A-2") != null);
    try testing.expect(mgr.takePhysicalHotplug());
}

test "kde outputs wire: screencast stream failure returns ScreencastFailed cleanly" {
    const sp = try wl.sys.socketPair();
    const fake = try FakeKwin.init(testing.allocator, sp[1]);
    fake.fail_screencast = true;
    const th = try std.Thread.spawn(.{}, FakeKwin.run, .{fake});

    const client = try wl.Client.connectFd(testing.allocator, sp[0], .{ .timeout_ms = 2000 });
    defer {
        client.deinit();
        fake.stop.store(true, .release);
        th.join();
        const ferr = fake.err;
        fake.deinit();
        if (ferr) |e| std.debug.panic("fake kwin error: {t}", .{e});
    }

    const mgr = try Manager.initTimeout(testing.allocator, client, 2000);
    defer mgr.deinit();

    try testing.expectError(error.ScreencastFailed, mgr.createVirtualOutput("RDP-1", 1920, 1080, 1.0, .metadata));
    try testing.expectEqual(@as(usize, 0), mgr.streams.items.len);
}

test "kde outputs: planEnterConfig and planRelayoutConfig validate plan bounds and keep physical dark" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "u1", true, 0, 0, 1.0, 0, &.{.{ .id = 11, .proxy = .{ .id = 11 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 11);
    const v1 = try makeTestDevice(a, 2, "Virtual-RDP-1", "uv1", true, 1920, 0, 1.0, 0, &.{.{ .id = 12, .proxy = .{ .id = 12 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 }}, 12);

    const empty_plan: multimon.SessionPlan = .{ .count = 0 };
    try testing.expectError(error.InvalidPlan, planEnterConfig(a, &.{ dp1, v1 }, &empty_plan));
    try testing.expectError(error.InvalidPlan, planRelayoutConfig(a, &.{ dp1, v1 }, &empty_plan));

    const huge_plan: multimon.SessionPlan = .{ .count = multimon.max_monitors + 1 };
    try testing.expectError(error.InvalidPlan, planEnterConfig(a, &.{ dp1, v1 }, &huge_plan));

    var l: multimon.Layout = .{ .count = 1 };
    l.monitors[0] = .{ .left = 0, .top = 0, .width = 1600, .height = 900, .primary = true };
    const plan = try multimon.planSession(&l, .{ .base_x = 1920 });
    const changes = try planRelayoutConfig(a, &.{ dp1, v1 }, &plan);
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqual(@as(?bool, false), findChange(changes, "DP-1").?.enable);
}

test "kde outputs: planRestoreConfig name fallback when UUID empty and disables unexpectedly enabled monitor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "", false, 0, 0, 1.0, 0, &.{
        .{ .id = 10, .proxy = .{ .id = 10 }, .width = 1920, .height = 1080, .refresh_mhz = 60000, .preferred = true },
    }, null);
    const hdmi = try makeTestDevice(a, 2, "HDMI-A-1", "u-hdmi", true, 1920, 0, 1.0, 0, &.{
        .{ .id = 20, .proxy = .{ .id = 20 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 20);

    var saved = [_]SavedOutput{
        .{ .uuid = "", .name = "DP-1", .enabled = true, .x = 0, .y = 0, .scale = 1.0, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
        .{ .uuid = "u-hdmi", .name = "HDMI-A-1", .enabled = false, .x = 1920, .y = 0, .scale = 1.0, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    };
    const changes = try planRestoreConfig(a, &.{ dp1, hdmi }, .{ .outputs = &saved });
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqual(@as(?bool, true), findChange(changes, "DP-1").?.enable);
    try testing.expectEqual(@as(?bool, false), findChange(changes, "HDMI-A-1").?.enable);
}

test "kde outputs: planRestoreConfig headless empty snapshot with no physical outputs returns empty changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v1 = try makeTestDevice(a, 1, "Virtual-RDP-1", "uv1", true, 0, 0, 1.0, 0, &.{
        .{ .id = 10, .proxy = .{ .id = 10 }, .width = 1920, .height = 1080, .refresh_mhz = 60000 },
    }, 10);
    const changes = try planRestoreConfig(a, &.{v1}, .{ .outputs = &.{} });
    try testing.expectEqual(@as(usize, 0), changes.len);
}

test "kde outputs: planDarkenPhysical returns empty when all physical monitors are already disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dp1 = try makeTestDevice(a, 1, "DP-1", "u1", false, 0, 0, 1.0, 0, &.{}, null);
    const v1 = try makeTestDevice(a, 2, "Virtual-RDP-1", "uv1", true, 1920, 0, 1.0, 0, &.{}, null);
    const changes = try planDarkenPhysical(a, &.{ dp1, v1 });
    try testing.expectEqual(@as(usize, 0), changes.len);
}

test "kde outputs: OutputDevice.toMonitorState falls back to preferred mode and make description when disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dev = try makeTestDevice(a, 7, "HDMI-A-1", "u7", false, 0, 0, 1.0, 0, &.{
        .{ .id = 70, .proxy = .{ .id = 70 }, .width = 1280, .height = 720, .refresh_mhz = 60000 },
        .{ .id = 71, .proxy = .{ .id = 71 }, .width = 2560, .height = 1440, .refresh_mhz = 75000, .preferred = true },
    }, null);
    dev.setMake("LG Electronics");

    const ms = dev.toMonitorState(0);
    try testing.expect(ms.disabled);
    try testing.expectEqual(@as(u32, 2560), ms.width);
    try testing.expectEqual(@as(u32, 1440), ms.height);
    try testing.expectApproxEqAbs(@as(f64, 75.0), ms.refresh, 1e-6);
    try testing.expectEqualStrings("LG Electronics", ms.description);
}

test "kde outputs wire: self-applied scale does not trigger user_scale_changed and device removal cleans up" {
    const sp = try wl.sys.socketPair();
    const fake = try FakeKwin.init(testing.allocator, sp[1]);
    const th = try std.Thread.spawn(.{}, FakeKwin.run, .{fake});

    const client = try wl.Client.connectFd(testing.allocator, sp[0], .{ .timeout_ms = 2000 });
    defer {
        client.deinit();
        fake.stop.store(true, .release);
        th.join();
        const ferr = fake.err;
        fake.deinit();
        if (ferr) |e| std.debug.panic("fake kwin error: {t}", .{e});
    }

    const mgr = try Manager.initTimeout(testing.allocator, client, 2000);
    defer mgr.deinit();

    const stream = try mgr.createVirtualOutput("RDP-1", 1920, 1080, 1.0, .metadata);
    const v1 = (try mgr.waitForOutputDevice("Virtual-RDP-1", 2000)).?;
    mgr.remote_active = true;

    const res = try mgr.applyConfig(&.{.{ .device = v1.proxy, .name = "Virtual-RDP-1", .scale = P.Fixed.fromFloat(1.5) }}, 2000);
    try testing.expect(res.applied);
    try triggerInject(fake, 4);
    try client.roundtrip(2000);
    try testing.expectApproxEqAbs(@as(f64, 1.5), v1.scale(), 0.01);
    try testing.expect(mgr.takeUserScaleChanged() == null);

    try triggerInject(fake, 5);
    try client.roundtrip(2000);
    try testing.expect(v1.removed);
    try testing.expect(mgr.findDeviceByName("Virtual-RDP-1") == null);

    mgr.closeVirtualOutput(stream);
}

test "kde outputs: OutputDevice.onModeEvent prunes removed modes so recycled server IDs never collide" {
    const sp = try wl.sys.socketPair();
    const fake = try FakeKwin.init(testing.allocator, sp[1]);
    const th = try std.Thread.spawn(.{}, FakeKwin.run, .{fake});

    const client = try wl.Client.connectFd(testing.allocator, sp[0], .{ .timeout_ms = 2000 });
    defer {
        client.deinit();
        fake.stop.store(true, .release);
        th.join();
        const ferr = fake.err;
        fake.deinit();
        if (ferr) |e| std.debug.panic("fake kwin error: {t}", .{e});
    }

    const mgr = try Manager.initTimeout(testing.allocator, client, 2000);
    defer mgr.deinit();

    const dev = mgr.findDeviceByName("DP-1") orelse return error.TestUnexpectedResult;
    const saved_ver = dev.version;
    dev.version = 25;
    defer dev.version = saved_ver;
    const recycled_id: u32 = 4278190083;
    const initial_modes = dev.modes.items.len;

    try dev.modes.append(mgr.gpa, .{ .id = recycled_id, .proxy = .{ .id = recycled_id }, .width = 1280, .height = 720 });
    dev.current_mode_id = recycled_id;
    var removed_msg = wire.Message{ .object = recycled_id, .interface = .kde_output_device_mode_v2, .opcode = 3, .body = &.{}, .fds = &.{} };
    try dev.onModeEvent(&removed_msg);
    try testing.expectEqual(initial_modes, dev.modes.items.len);
    try testing.expectEqual(@as(?u32, null), dev.current_mode_id);

    try dev.modes.append(mgr.gpa, .{ .id = recycled_id, .proxy = .{ .id = recycled_id } });
    dev.current_mode_id = recycled_id;
    var size_body: [8]u8 = undefined;
    std.mem.writeInt(i32, size_body[0..4], 800, .little);
    std.mem.writeInt(i32, size_body[4..8], 600, .little);
    var size_msg = wire.Message{ .object = recycled_id, .interface = .kde_output_device_mode_v2, .opcode = 0, .body = &size_body, .fds = &.{} };
    try dev.onModeEvent(&size_msg);

    const eff = dev.effectiveMode().?;
    try testing.expectEqual(@as(i32, 800), eff.width);
    try testing.expectEqual(@as(i32, 600), eff.height);

    try dev.onModeEvent(&removed_msg);
    try testing.expectEqual(initial_modes, dev.modes.items.len);
}
