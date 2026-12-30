const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const multimon = @import("../multimon.zig");

const log = std.log.scoped(.kde_eis);

pub const Error = error{
    OutOfMemory,
    ConnectFailed,
    Disconnected,
    PollFailed,
} || dbus.Error;

pub const cap_keyboard: i32 = 1 << 0;
pub const cap_pointer: i32 = 1 << 1;
pub const cap_touch: i32 = 1 << 2;
pub const cap_all: i32 = cap_keyboard | cap_pointer | cap_touch;

pub const kwin_service: [:0]const u8 = "org.kde.KWin";
pub const kwin_eis_path: [:0]const u8 = "/org/kde/KWin/EIS/RemoteDesktop";
pub const kwin_eis_iface: [:0]const u8 = "org.kde.KWin.EIS.RemoteDesktop";

pub const max_devices = 16;
pub const max_regions = 16;

pub const Region = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    physical_scale: f64 = 1.0,
    mapping_id_buf: [64]u8 = undefined,
    mapping_id_len: usize = 0,

    pub fn mappingId(r: *const Region) []const u8 {
        return r.mapping_id_buf[0..r.mapping_id_len];
    }

    pub fn setMappingId(r: *Region, id: []const u8) void {
        const n = @min(r.mapping_id_buf.len, id.len);
        @memcpy(r.mapping_id_buf[0..n], id[0..n]);
        r.mapping_id_len = n;
    }

    pub fn withMapping(x: f64, y: f64, width: f64, height: f64, physical_scale: f64, mapping_id: []const u8) Region {
        var r: Region = .{ .x = x, .y = y, .width = width, .height = height, .physical_scale = physical_scale };
        r.setMappingId(mapping_id);
        return r;
    }
};

pub const AbsoluteTarget = struct {
    index: usize,
    x: f64,
    y: f64,
};

pub const DeviceCaps = packed struct(u8) {
    pointer: bool = false,
    pointer_abs: bool = false,
    keyboard: bool = false,
    touch: bool = false,
    scroll: bool = false,
    button: bool = false,
    text: bool = false,
    _pad: u1 = 0,

    pub fn any(caps: DeviceCaps) bool {
        return caps.pointer or caps.pointer_abs or caps.keyboard or caps.touch or caps.scroll or caps.button or caps.text;
    }
};

pub const Modifiers = struct {
    depressed: u32 = 0,
    latched: u32 = 0,
    locked: u32 = 0,
    group: u32 = 0,
};

pub const DeviceTable = struct {
    pub const Entry = struct {
        id: usize,
        caps: DeviceCaps = .{},
        resumed: bool = false,
        emulating: bool = false,
        regions: [max_regions]Region = undefined,
        region_count: usize = 0,

        pub fn regionSlice(e: *const Entry) []const Region {
            return e.regions[0..e.region_count];
        }
    };

    entries: [max_devices]Entry = undefined,
    count: usize = 0,
    sequence: u32 = 0,

    pub fn add(t: *DeviceTable, id: usize, caps: DeviceCaps, regions: []const Region) ?usize {
        if (!caps.any()) return null;
        if (t.findIndex(id)) |existing| {
            t.entries[existing].caps = caps;
            t.setRegions(existing, regions);
            return existing;
        }
        if (t.count >= max_devices) return null;
        const idx = t.count;
        t.entries[idx] = .{ .id = id, .caps = caps };
        t.setRegions(idx, regions);
        t.count += 1;
        return idx;
    }

    fn setRegions(t: *DeviceTable, idx: usize, regions: []const Region) void {
        const n = @min(regions.len, max_regions);
        for (0..n) |i| t.entries[idx].regions[i] = regions[i];
        t.entries[idx].region_count = n;
    }

    pub fn findIndex(t: *const DeviceTable, id: usize) ?usize {
        for (t.entries[0..t.count], 0..) |e, i| {
            if (e.id == id) return i;
        }
        return null;
    }

    pub fn onResumed(t: *DeviceTable, id: usize) ?u32 {
        const idx = t.findIndex(id) orelse return null;
        t.entries[idx].resumed = true;
        if (!t.entries[idx].emulating) {
            t.entries[idx].emulating = true;
            t.sequence +%= 1;
            return t.sequence;
        }
        return null;
    }

    pub fn onPaused(t: *DeviceTable, id: usize) bool {
        const idx = t.findIndex(id) orelse return false;
        t.entries[idx].resumed = false;
        t.entries[idx].emulating = false;
        return true;
    }

    pub fn remove(t: *DeviceTable, id: usize) bool {
        const idx = t.findIndex(id) orelse return false;
        var i = idx;
        while (i + 1 < t.count) : (i += 1) {
            t.entries[i] = t.entries[i + 1];
        }
        t.count -= 1;
        return true;
    }

    pub fn findActivePrefer(t: *const DeviceTable, comptime field: []const u8, preferred_id: ?usize) ?usize {
        if (preferred_id) |pid| {
            if (t.findIndex(pid)) |idx| {
                const e = t.entries[idx];
                if (e.resumed and e.emulating and @field(e.caps, field)) return idx;
            }
        }
        return t.findActive(field);
    }

    pub fn findActive(t: *const DeviceTable, comptime field: []const u8) ?usize {
        for (t.entries[0..t.count], 0..) |e, i| {
            if (e.resumed and e.emulating and @field(e.caps, field)) return i;
        }
        return null;
    }

    pub fn findAbsoluteTarget(t: *const DeviceTable, x: f64, y: f64) ?AbsoluteTarget {
        for (t.entries[0..t.count], 0..) |*e, i| {
            if (!e.resumed or !e.emulating or !e.caps.pointer_abs) continue;
            if (findRegionForPoint(e.regionSlice(), x, y) != null) {
                return .{ .index = i, .x = x, .y = y };
            }
        }
        var best_idx: ?usize = null;
        var best_x: f64 = x;
        var best_y: f64 = y;
        var best_dist2: f64 = std.math.inf(f64);
        var fallback_no_regions: ?usize = null;

        for (t.entries[0..t.count], 0..) |*e, i| {
            if (!e.resumed or !e.emulating or !e.caps.pointer_abs) continue;
            const regs = e.regionSlice();
            if (regs.len == 0) {
                if (fallback_no_regions == null) fallback_no_regions = i;
                continue;
            }
            if (clampToNearestRegion(regs, x, y)) |clamped| {
                const dx = clamped.x - x;
                const dy = clamped.y - y;
                const d2 = dx * dx + dy * dy;
                if (d2 < best_dist2) {
                    best_dist2 = d2;
                    best_idx = i;
                    best_x = clamped.x;
                    best_y = clamped.y;
                }
            }
        }
        if (best_idx) |idx| return .{ .index = idx, .x = best_x, .y = best_y };
        if (fallback_no_regions) |idx| return .{ .index = idx, .x = x, .y = y };
        return null;
    }

    pub fn findAbsoluteTargetForMapping(t: *const DeviceTable, mapping_id: []const u8, local_x: f64, local_y: f64) ?AbsoluteTarget {
        if (mapping_id.len > 0) {
            const lx_in = if (std.math.isFinite(local_x)) local_x else 0.0;
            const ly_in = if (std.math.isFinite(local_y)) local_y else 0.0;
            for (t.entries[0..t.count], 0..) |*e, i| {
                if (!e.resumed or !e.emulating or !e.caps.pointer_abs) continue;
                for (e.regionSlice()) |*r| {
                    if (r.width <= 0 or r.height <= 0) continue;
                    if (!std.mem.eql(u8, r.mappingId(), mapping_id)) continue;
                    const eps_x = @min(0.001, r.width * 0.5);
                    const eps_y = @min(0.001, r.height * 0.5);
                    const cx = std.math.clamp(lx_in, 0.0, r.width - eps_x);
                    const cy = std.math.clamp(ly_in, 0.0, r.height - eps_y);
                    return .{ .index = i, .x = r.x + cx, .y = r.y + cy };
                }
            }
        }
        return t.findAbsoluteTarget(local_x, local_y);
    }
};

pub const Client = struct {
    ei: ?*c.struct_ei = null,
    seat: ?*c.struct_ei_seat = null,
    devices: DeviceTable = .{},
    connected: bool = false,
    disconnected: bool = false,
    keymap_fd: c_int = -1,
    keymap_size: usize = 0,
    keymap_serial: u32 = 0,
    modifiers: Modifiers = .{},
    modifiers_serial: u32 = 0,
    last_pong_id: u64 = 0,
    last_pointer_id: ?usize = null,
    cookie: ?i32 = null,

    pub fn connectDbus(bus: *dbus.Bus, capabilities: i32, timeout_ms: u32) Error!Client {
        const reply = try bus.callRaw(
            kwin_service,
            kwin_eis_path,
            kwin_eis_iface,
            "connectToEIS",
            &.{.{ .i32 = capabilities }},
            timeout_ms,
        );
        defer _ = c.sd_bus_message_unref(reply);
        const sock_fd = try dbus.readDupFd(reply);
        const cookie: ?i32 = dbus.readBasicInt32(reply) catch null;
        var client = initFd(sock_fd) catch |err| {
            if (cookie) |ck| {
                bus.callVoid(kwin_service, kwin_eis_path, kwin_eis_iface, "disconnect", &.{.{ .i32 = ck }}, timeout_ms) catch {};
            }
            return err;
        };
        client.cookie = cookie;
        return client;
    }

    pub fn disconnectDbus(self: *Client, bus: *dbus.Bus) void {
        const ck = self.cookie orelse return;
        self.cookie = null;
        bus.callVoid(
            kwin_service,
            kwin_eis_path,
            kwin_eis_iface,
            "disconnect",
            &.{.{ .i32 = ck }},
            dbus.default_timeout_ms,
        ) catch |err| {
            log.debug("EIS D-Bus disconnect(cookie={d}) failed: {t}", .{ ck, err });
        };
    }

    pub fn initFd(sock_fd: c_int) Error!Client {
        if (sock_fd < 0) return error.ConnectFailed;
        const ei = c.ei_new_sender(null) orelse {
            _ = c.close(sock_fd);
            return error.OutOfMemory;
        };
        c.ei_configure_name(ei, "omastation");
        const rc = c.ei_setup_backend_fd(ei, sock_fd);
        if (rc < 0) {
            _ = c.ei_unref(ei);
            return error.ConnectFailed;
        }
        return .{ .ei = ei };
    }

    pub fn initSocket(socket_path: ?[:0]const u8) Error!Client {
        const ei = c.ei_new_sender(null) orelse return error.OutOfMemory;
        c.ei_configure_name(ei, "omastation");
        const rc = c.ei_setup_backend_socket(ei, if (socket_path) |p| p.ptr else null);
        if (rc < 0) {
            _ = c.ei_unref(ei);
            return error.ConnectFailed;
        }
        return .{ .ei = ei };
    }

    pub fn deinit(self: *Client) void {
        for (self.devices.entries[0..self.devices.count]) |e| {
            const dev: *c.struct_ei_device = @ptrFromInt(e.id);
            _ = c.ei_device_unref(dev);
        }
        self.devices.count = 0;
        if (self.seat) |s| {
            _ = c.ei_seat_unref(s);
            self.seat = null;
        }
        if (self.keymap_fd >= 0) {
            _ = c.close(self.keymap_fd);
            self.keymap_fd = -1;
            self.keymap_size = 0;
        }
        if (self.ei) |ei| {
            _ = c.ei_unref(ei);
            self.ei = null;
        }
        self.connected = false;
    }

    pub fn fd(self: *const Client) c_int {
        const ei = self.ei orelse return -1;
        return c.ei_get_fd(ei);
    }

    pub fn isReady(self: *const Client) bool {
        return self.connected and !self.disconnected and self.devices.count > 0;
    }

    pub fn hasKeyboard(self: *const Client) bool {
        return self.devices.findActive("keyboard") != null;
    }

    pub fn hasPointerAbs(self: *const Client) bool {
        return self.devices.findActive("pointer_abs") != null;
    }

    pub fn hasPointerRel(self: *const Client) bool {
        return self.devices.findActive("pointer") != null;
    }

    pub fn hasText(self: *const Client) bool {
        return self.devices.findActive("text") != null;
    }

    fn nowUs(self: *const Client) u64 {
        if (self.ei) |ei| return c.ei_now(ei);
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        return @as(u64, @intCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(@divTrunc(ts.tv_nsec, 1000)));
    }

    pub fn dispatch(self: *Client) void {
        const ei = self.ei orelse return;
        c.ei_dispatch(ei);
        while (c.ei_get_event(ei)) |ev| {
            defer _ = c.ei_event_unref(ev);
            self.handleEvent(ev);
        }
    }

    fn handleEvent(self: *Client, ev: *c.struct_ei_event) void {
        switch (c.ei_event_get_type(ev)) {
            c.EI_EVENT_CONNECT => {
                self.connected = true;
                self.disconnected = false;
                log.debug("EIS connected", .{});
            },
            c.EI_EVENT_DISCONNECT => {
                self.disconnected = true;
                self.connected = false;
                log.info("EIS disconnected", .{});
            },
            c.EI_EVENT_SEAT_ADDED => {
                const seat = c.ei_event_get_seat(ev) orelse return;
                if (self.seat) |old| _ = c.ei_seat_unref(old);
                self.seat = c.ei_seat_ref(seat);
                c.ei_seat_bind_capabilities(
                    seat,
                    @as(c_uint, c.EI_DEVICE_CAP_POINTER),
                    @as(c_uint, c.EI_DEVICE_CAP_POINTER_ABSOLUTE),
                    @as(c_uint, c.EI_DEVICE_CAP_KEYBOARD),
                    @as(c_uint, c.EI_DEVICE_CAP_BUTTON),
                    @as(c_uint, c.EI_DEVICE_CAP_SCROLL),
                    @as(c_uint, c.EI_DEVICE_CAP_TOUCH),
                    @as(c_uint, c.EI_DEVICE_CAP_TEXT),
                    @as(?*anyopaque, null),
                );
            },
            c.EI_EVENT_SEAT_REMOVED => {
                const seat = c.ei_event_get_seat(ev);
                if (self.seat != null and seat == self.seat) {
                    _ = c.ei_seat_unref(self.seat);
                    self.seat = null;
                }
            },
            c.EI_EVENT_DEVICE_ADDED => {
                const dev = c.ei_event_get_device(ev) orelse return;
                self.onDeviceAdded(dev);
            },
            c.EI_EVENT_DEVICE_REMOVED => {
                const dev = c.ei_event_get_device(ev) orelse return;
                if (self.devices.remove(@intFromPtr(dev))) {
                    _ = c.ei_device_unref(dev);
                }
            },
            c.EI_EVENT_DEVICE_RESUMED => {
                const dev = c.ei_event_get_device(ev) orelse return;
                if (self.devices.onResumed(@intFromPtr(dev))) |seq| {
                    c.ei_device_start_emulating(dev, seq);
                }
            },
            c.EI_EVENT_DEVICE_PAUSED => {
                const dev = c.ei_event_get_device(ev) orelse return;
                _ = self.devices.onPaused(@intFromPtr(dev));
            },
            c.EI_EVENT_KEYBOARD_MODIFIERS => {
                self.modifiers = .{
                    .depressed = c.ei_event_keyboard_get_xkb_mods_depressed(ev),
                    .latched = c.ei_event_keyboard_get_xkb_mods_latched(ev),
                    .locked = c.ei_event_keyboard_get_xkb_mods_locked(ev),
                    .group = c.ei_event_keyboard_get_xkb_group(ev),
                };
                self.modifiers_serial +%= 1;
            },
            c.EI_EVENT_PONG => {
                if (c.ei_event_pong_get_ping(ev)) |p| {
                    const id = c.ei_ping_get_id(p);
                    if (id > self.last_pong_id) self.last_pong_id = id;
                }
            },
            c.EI_EVENT_SYNC => {},
            else => {},
        }
    }

    fn onDeviceAdded(self: *Client, dev: *c.struct_ei_device) void {
        const caps: DeviceCaps = .{
            .pointer = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_POINTER),
            .pointer_abs = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_POINTER_ABSOLUTE),
            .keyboard = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_KEYBOARD),
            .touch = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_TOUCH),
            .scroll = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_SCROLL),
            .button = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_BUTTON),
            .text = c.ei_device_has_capability(dev, c.EI_DEVICE_CAP_TEXT),
        };
        if (!caps.any()) {
            c.ei_device_close(dev);
            return;
        }

        var regs: [max_regions]Region = undefined;
        var nregs: usize = 0;
        while (nregs < max_regions) : (nregs += 1) {
            const r = c.ei_device_get_region(dev, nregs) orelse break;
            var reg: Region = .{
                .x = @floatFromInt(c.ei_region_get_x(r)),
                .y = @floatFromInt(c.ei_region_get_y(r)),
                .width = @floatFromInt(c.ei_region_get_width(r)),
                .height = @floatFromInt(c.ei_region_get_height(r)),
                .physical_scale = c.ei_region_get_physical_scale(r),
            };
            if (c.ei_region_get_mapping_id(r)) |mid| {
                reg.setMappingId(std.mem.span(mid));
            }
            regs[nregs] = reg;
        }

        const existed = self.devices.findIndex(@intFromPtr(dev)) != null;
        if (self.devices.add(@intFromPtr(dev), caps, regs[0..nregs]) == null) {
            log.warn("EIS device table full ({d}); closing extra device", .{max_devices});
            c.ei_device_close(dev);
            return;
        }
        if (!existed) _ = c.ei_device_ref(dev);

        if (caps.keyboard) {
            if (c.ei_device_keyboard_get_keymap(dev)) |km| {
                if (c.ei_keymap_get_type(km) == c.EI_KEYMAP_TYPE_XKB) {
                    const raw_fd = c.ei_keymap_get_fd(km);
                    const sz = c.ei_keymap_get_size(km);
                    if (raw_fd >= 0 and sz > 0) {
                        const duped = c.fcntl(raw_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
                        if (duped >= 0) {
                            if (self.keymap_fd >= 0) _ = c.close(self.keymap_fd);
                            self.keymap_fd = duped;
                            self.keymap_size = sz;
                            self.keymap_serial +%= 1;
                        }
                    }
                }
            }
        }
    }

    fn devicePtr(self: *const Client, idx: usize) *c.struct_ei_device {
        return @ptrFromInt(self.devices.entries[idx].id);
    }

    pub fn pointerAbs(self: *Client, logical_x: f64, logical_y: f64) void {
        if (self.disconnected) return;
        const target = self.devices.findAbsoluteTarget(logical_x, logical_y) orelse return;
        self.last_pointer_id = self.devices.entries[target.index].id;
        const dev = self.devicePtr(target.index);
        c.ei_device_pointer_motion_absolute(dev, target.x, target.y);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn pointerAbsOutput(self: *Client, output_name: []const u8, local_x: f64, local_y: f64) void {
        if (self.disconnected) return;
        const target = self.devices.findAbsoluteTargetForMapping(output_name, local_x, local_y) orelse return;
        self.last_pointer_id = self.devices.entries[target.index].id;
        const dev = self.devicePtr(target.index);
        c.ei_device_pointer_motion_absolute(dev, target.x, target.y);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn pointerRel(self: *Client, dx: f64, dy: f64) void {
        if (self.disconnected) return;
        const idx = self.devices.findActive("pointer") orelse return;
        self.last_pointer_id = self.devices.entries[idx].id;
        const dev = self.devicePtr(idx);
        c.ei_device_pointer_motion(dev, dx, dy);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn button(self: *Client, linux_code: u32, pressed: bool) void {
        if (self.disconnected) return;
        const idx = self.devices.findActivePrefer("button", self.last_pointer_id) orelse return;
        const dev = self.devicePtr(idx);
        c.ei_device_button_button(dev, linux_code, pressed);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn scroll(self: *Client, dx: f64, dy: f64) void {
        if (self.disconnected) return;
        const idx = self.devices.findActivePrefer("scroll", self.last_pointer_id) orelse return;
        const dev = self.devicePtr(idx);
        c.ei_device_scroll_delta(dev, dx, dy);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn scrollDiscrete(self: *Client, dx_v120: i32, dy_v120: i32) void {
        if (self.disconnected) return;
        const idx = self.devices.findActivePrefer("scroll", self.last_pointer_id) orelse return;
        const dev = self.devicePtr(idx);
        c.ei_device_scroll_discrete(dev, dx_v120, dy_v120);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn key(self: *Client, evdev_keycode: u32, pressed: bool) void {
        if (self.disconnected) return;
        const idx = self.devices.findActive("keyboard") orelse return;
        const dev = self.devicePtr(idx);
        c.ei_device_keyboard_key(dev, evdev_keycode, pressed);
        c.ei_device_frame(dev, self.nowUs());
    }

    pub fn textKeysym(self: *Client, keysym: u32, pressed: bool) bool {
        if (self.disconnected) return false;
        const idx = self.devices.findActive("text") orelse return false;
        const dev = self.devicePtr(idx);
        c.ei_device_text_keysym(dev, keysym, pressed);
        c.ei_device_frame(dev, self.nowUs());
        return true;
    }

    pub fn textUtf8(self: *Client, utf8: []const u8) bool {
        if (self.disconnected or utf8.len == 0) return false;
        const idx = self.devices.findActive("text") orelse return false;
        const dev = self.devicePtr(idx);
        c.ei_device_text_utf8_with_length(dev, utf8.ptr, utf8.len);
        c.ei_device_frame(dev, self.nowUs());
        return true;
    }

    pub fn ping(self: *Client, timeout_ms: i32) Error!bool {
        const ei = self.ei orelse return error.Disconnected;
        if (self.disconnected) return error.Disconnected;
        const p = c.ei_new_ping(ei) orelse return error.OutOfMemory;
        defer _ = c.ei_ping_unref(p);
        const target_id = c.ei_ping_get_id(p);
        c.ei_ping(p);

        const start_ms = nowMs();
        while (true) {
            self.dispatch();
            if (self.last_pong_id >= target_id) return !self.disconnected;
            if (self.disconnected) return error.Disconnected;

            var wait_ms: i32 = -1;
            if (timeout_ms >= 0) {
                const elapsed = nowMs() - start_ms;
                if (elapsed >= timeout_ms) return false;
                wait_ms = @intCast(timeout_ms - elapsed);
            }

            var pfd = c.struct_pollfd{ .fd = self.fd(), .events = c.POLLIN, .revents = 0 };
            const rc = c.poll(&pfd, 1, wait_ms);
            if (rc < 0) {
                if (c.__errno_location().* == c.EINTR) continue;
                return error.PollFailed;
            }
            if (rc == 0) return false;
        }
    }
};

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

pub fn mapOutputToLogical(plan: *const multimon.SessionPlan, output_idx: usize, rdp_x: u16, rdp_y: u16) [2]f64 {
    std.debug.assert(output_idx < plan.count);
    const o = &plan.outputs[output_idx];
    const scale: f64 = if (o.scale_k > 0) @as(f64, @floatFromInt(o.scale_k)) / 120.0 else 1.0;

    const max_px_x: f64 = if (o.width > 0) @floatFromInt(o.width - 1) else 0.0;
    const max_px_y: f64 = if (o.height > 0) @floatFromInt(o.height - 1) else 0.0;

    const rel_x = std.math.clamp(@as(f64, @floatFromInt(rdp_x)) - @as(f64, @floatFromInt(o.origin_x)), 0.0, max_px_x);
    const rel_y = std.math.clamp(@as(f64, @floatFromInt(rdp_y)) - @as(f64, @floatFromInt(o.origin_y)), 0.0, max_px_y);

    const lx = @as(f64, @floatFromInt(o.x)) + rel_x / scale;
    const ly = @as(f64, @floatFromInt(o.y)) + rel_y / scale;
    return .{ lx, ly };
}

pub fn locateOutput(plan: *const multimon.SessionPlan, rdp_x: u16, rdp_y: u16) usize {
    const px: i64 = rdp_x;
    const py: i64 = rdp_y;
    var best_idx: usize = 0;
    var best_dist2: i128 = std.math.maxInt(i128);

    for (plan.outputs[0..plan.count], 0..) |*o, i| {
        const x0: i64 = o.origin_x;
        const y0: i64 = o.origin_y;
        const x1: i64 = x0 + o.width;
        const y1: i64 = y0 + o.height;
        if (px >= x0 and px < x1 and py >= y0 and py < y1) return i;

        const cx = std.math.clamp(px, x0, if (x1 > x0) x1 - 1 else x0);
        const cy = std.math.clamp(py, y0, if (y1 > y0) y1 - 1 else y0);
        const dx: i128 = px - cx;
        const dy: i128 = py - cy;
        const d2 = dx * dx + dy * dy;
        if (d2 < best_dist2) {
            best_dist2 = d2;
            best_idx = i;
        }
    }
    return best_idx;
}

pub fn findRegionForPoint(regions: []const Region, x: f64, y: f64) ?usize {
    for (regions, 0..) |r, i| {
        if (r.width <= 0 or r.height <= 0) continue;
        if (x >= r.x and x < r.x + r.width and y >= r.y and y < r.y + r.height) {
            return i;
        }
    }
    return null;
}

pub fn clampToNearestRegion(regions: []const Region, x: f64, y: f64) ?struct { index: usize, x: f64, y: f64 } {
    if (findRegionForPoint(regions, x, y)) |idx| {
        return .{ .index = idx, .x = x, .y = y };
    }
    var best_idx: ?usize = null;
    var best_x: f64 = x;
    var best_y: f64 = y;
    var best_dist2: f64 = std.math.inf(f64);

    for (regions, 0..) |r, i| {
        if (r.width <= 0 or r.height <= 0) continue;
        const eps_x = @min(0.001, r.width * 0.5);
        const eps_y = @min(0.001, r.height * 0.5);
        const cx = std.math.clamp(x, r.x, r.x + r.width - eps_x);
        const cy = std.math.clamp(y, r.y, r.y + r.height - eps_y);
        const dx = cx - x;
        const dy = cy - y;
        const d2 = dx * dx + dy * dy;
        if (d2 < best_dist2) {
            best_dist2 = d2;
            best_idx = i;
            best_x = cx;
            best_y = cy;
        }
    }
    const idx = best_idx orelse return null;
    return .{ .index = idx, .x = best_x, .y = best_y };
}

const testing = std.testing;

fn makePlan(outputs: []const multimon.OutputPlan) multimon.SessionPlan {
    var p: multimon.SessionPlan = .{ .count = outputs.len };
    for (outputs, 0..) |o, i| p.outputs[i] = o;
    return p;
}

test "eis: mapOutputToLogical single monitor across 100%, 125%, 150%, 200% scales" {
    const cases = [_]struct { w: u32, h: u32, k: u32, rx: u16, ry: u16, ex: f64, ey: f64 }{
        .{ .w = 1920, .h = 1080, .k = 120, .rx = 960, .ry = 540, .ex = 960.0, .ey = 540.0 },
        .{ .w = 2560, .h = 1440, .k = 150, .rx = 1250, .ry = 625, .ex = 1000.0, .ey = 500.0 },
        .{ .w = 3840, .h = 2160, .k = 180, .rx = 1500, .ry = 900, .ex = 1000.0, .ey = 600.0 },
        .{ .w = 3840, .h = 2160, .k = 240, .rx = 3839, .ry = 2159, .ex = 1919.5, .ey = 1079.5 },
    };
    for (cases) |tc| {
        const plan = makePlan(&.{.{
            .monitor = 0,
            .width = tc.w,
            .height = tc.h,
            .scale_k = tc.k,
            .x = 0,
            .y = 0,
            .origin_x = 0,
            .origin_y = 0,
        }});
        const pt = mapOutputToLogical(&plan, 0, tc.rx, tc.ry);
        try testing.expectApproxEqAbs(tc.ex, pt[0], 1e-6);
        try testing.expectApproxEqAbs(tc.ey, pt[1], 1e-6);
    }
}

test "eis: mapOutputToLogical multi-monitor mixed DPI and negative/offset origins" {
    const plan = makePlan(&.{
        .{
            .monitor = 0,
            .width = 1920,
            .height = 1080,
            .scale_k = 120,
            .x = -1000,
            .y = 50,
            .origin_x = 0,
            .origin_y = 0,
        },
        .{
            .monitor = 1,
            .width = 3840,
            .height = 2160,
            .scale_k = 240,
            .x = 920,
            .y = -200,
            .origin_x = 1920,
            .origin_y = 0,
        },
    });

    try testing.expectEqual(@as(usize, 0), locateOutput(&plan, 500, 300));
    const p0 = mapOutputToLogical(&plan, 0, 500, 300);
    try testing.expectApproxEqAbs(@as(f64, -500.0), p0[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 350.0), p0[1], 1e-6);

    try testing.expectEqual(@as(usize, 1), locateOutput(&plan, 2920, 1000));
    const p1 = mapOutputToLogical(&plan, 1, 2920, 1000);
    try testing.expectApproxEqAbs(@as(f64, 1420.0), p1[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 300.0), p1[1], 1e-6);

    try testing.expectEqual(@as(usize, 0), locateOutput(&plan, 100, 1500));
    const p_clamped = mapOutputToLogical(&plan, 0, 100, 1500);
    try testing.expectApproxEqAbs(@as(f64, -900.0), p_clamped[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 50.0 + 1079.0), p_clamped[1], 1e-6);
}

test "eis: region lookup and boundary clamping" {
    const regions = [_]Region{
        .{ .x = 0, .y = 0, .width = 1920, .height = 1080, .physical_scale = 1.0 },
        .{ .x = 1920, .y = 0, .width = 1920, .height = 1080, .physical_scale = 2.0 },
    };

    try testing.expectEqual(@as(?usize, 0), findRegionForPoint(&regions, 0, 0));
    try testing.expectEqual(@as(?usize, 0), findRegionForPoint(&regions, 1919.9, 1079.9));
    try testing.expectEqual(@as(?usize, 1), findRegionForPoint(&regions, 1920.0, 500.0));
    try testing.expectEqual(@as(?usize, null), findRegionForPoint(&regions, 3840.0, 500.0));
    try testing.expectEqual(@as(?usize, null), findRegionForPoint(&regions, -1.0, 10.0));

    const inside = clampToNearestRegion(&regions, 100.25, 200.5).?;
    try testing.expectEqual(@as(usize, 0), inside.index);
    try testing.expectEqual(@as(f64, 100.25), inside.x);
    try testing.expectEqual(@as(f64, 200.5), inside.y);

    const right = clampToNearestRegion(&regions, 4000.0, 500.0).?;
    try testing.expectEqual(@as(usize, 1), right.index);
    try testing.expect(right.x >= 1920.0 and right.x < 3840.0);
    try testing.expectEqual(@as(f64, 500.0), right.y);

    try testing.expectEqual(@as(?usize, null), findRegionForPoint(&.{}, 10, 10));
    try testing.expect(clampToNearestRegion(&.{}, 10, 10) == null);
}

test "eis: DeviceTable lifecycle (add, resume, pause, re-resume, remove, region dispatch)" {
    var dt: DeviceTable = .{};

    try testing.expectEqual(@as(?usize, null), dt.add(100, .{}, &.{}));
    try testing.expectEqual(@as(usize, 0), dt.count);

    const kbd_idx = dt.add(101, .{ .keyboard = true }, &.{}).?;
    const rel_idx = dt.add(102, .{ .pointer = true, .button = true, .scroll = true }, &.{}).?;
    const abs_a = dt.add(103, .{ .pointer_abs = true, .button = true }, &.{
        .{ .x = 0, .y = 0, .width = 1920, .height = 1080 },
    }).?;
    const abs_b = dt.add(104, .{ .pointer_abs = true }, &.{
        .{ .x = 1920, .y = 0, .width = 1280, .height = 720 },
    }).?;
    try testing.expectEqual(@as(usize, 0), kbd_idx);
    try testing.expectEqual(@as(usize, 1), rel_idx);
    try testing.expectEqual(@as(usize, 2), abs_a);
    try testing.expectEqual(@as(usize, 3), abs_b);

    try testing.expectEqual(@as(?usize, null), dt.findActive("keyboard"));
    try testing.expect(dt.findAbsoluteTarget(500, 500) == null);

    try testing.expectEqual(@as(?u32, 1), dt.onResumed(101));
    try testing.expectEqual(@as(?u32, null), dt.onResumed(101));
    try testing.expectEqual(@as(?u32, 2), dt.onResumed(102));
    try testing.expectEqual(@as(?u32, 3), dt.onResumed(103));
    try testing.expectEqual(@as(?u32, 4), dt.onResumed(104));

    try testing.expectEqual(@as(?usize, 0), dt.findActive("keyboard"));
    try testing.expectEqual(@as(?usize, 1), dt.findActive("pointer"));
    try testing.expectEqual(@as(?usize, 1), dt.findActive("button"));
    try testing.expectEqual(@as(?usize, 1), dt.findActive("scroll"));
    try testing.expectEqual(@as(?usize, 2), dt.findActivePrefer("button", 103));
    try testing.expectEqual(@as(?usize, 1), dt.findActivePrefer("scroll", 103));

    const t_left = dt.findAbsoluteTarget(100, 200).?;
    try testing.expectEqual(@as(usize, 2), t_left.index);
    const t_right = dt.findAbsoluteTarget(2000, 300).?;
    try testing.expectEqual(@as(usize, 3), t_right.index);

    try testing.expect(dt.onPaused(101));
    try testing.expectEqual(@as(?usize, null), dt.findActive("keyboard"));
    try testing.expectEqual(@as(?u32, 5), dt.onResumed(101));
    try testing.expectEqual(@as(?usize, 0), dt.findActive("keyboard"));

    try testing.expect(dt.remove(103));
    try testing.expectEqual(@as(usize, 3), dt.count);
    try testing.expect(!dt.remove(103));
    const t_clamped = dt.findAbsoluteTarget(100, 200).?;
    try testing.expectEqual(@as(usize, 2), t_clamped.index);
    try testing.expectApproxEqAbs(@as(f64, 1920.0), t_clamped.x, 1e-6);
}

test "eis: mapping_id lookup across multi-monitor Virtual-RDP-1/Virtual-RDP-2 regions and fallback" {
    var dt: DeviceTable = .{};
    const dev_idx = dt.add(201, .{ .pointer_abs = true, .button = true }, &.{
        Region.withMapping(1024, 0, 1920, 1080, 1.0, "Virtual-RDP-1"),
        Region.withMapping(2944, 120, 1280, 720, 1.5, "Virtual-RDP-2"),
    }).?;
    _ = dt.onResumed(201);

    const t1 = dt.findAbsoluteTargetForMapping("Virtual-RDP-1", 300.5, 400.25).?;
    try testing.expectEqual(dev_idx, t1.index);
    try testing.expectApproxEqAbs(@as(f64, 1324.5), t1.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 400.25), t1.y, 1e-6);

    const t2 = dt.findAbsoluteTargetForMapping("Virtual-RDP-2", 500.0, 200.0).?;
    try testing.expectEqual(dev_idx, t2.index);
    try testing.expectApproxEqAbs(@as(f64, 3444.0), t2.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 320.0), t2.y, 1e-6);

    const t2_clamped = dt.findAbsoluteTargetForMapping("Virtual-RDP-2", 9999.0, -50.0).?;
    try testing.expectEqual(dev_idx, t2_clamped.index);
    try testing.expect(t2_clamped.x >= 2944.0 and t2_clamped.x < 2944.0 + 1280.0);
    try testing.expectApproxEqAbs(@as(f64, 120.0), t2_clamped.y, 1e-6);

    const t_fb = dt.findAbsoluteTargetForMapping("Virtual-RDP-9", 1500.0, 500.0).?;
    try testing.expectEqual(dev_idx, t_fb.index);
    try testing.expectApproxEqAbs(@as(f64, 1500.0), t_fb.x, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 500.0), t_fb.y, 1e-6);

    try testing.expect(dt.onPaused(201));
    try testing.expect(dt.findAbsoluteTargetForMapping("Virtual-RDP-1", 10, 10) == null);

    var long_r: Region = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    long_r.setMappingId("Virtual-RDP-very-long-output-name-exceeding-sixty-four-bytes-1234567890");
    try testing.expectEqual(@as(usize, 64), long_r.mappingId().len);
}

test "eis: disconnectDbus with null cookie is a safe no-op" {
    var cl: Client = .{};
    var bus: dbus.Bus = .{};
    cl.disconnectDbus(&bus);
    try testing.expectEqual(@as(?i32, null), cl.cookie);
}

test "eis: uninitialized Client methods are safe no-ops and ping reports Disconnected" {
    var cl: Client = .{};
    try testing.expectEqual(@as(c_int, -1), cl.fd());
    try testing.expectEqual(@as(?i32, null), cl.cookie);
    try testing.expect(!cl.isReady());
    try testing.expect(!cl.hasKeyboard());
    try testing.expect(!cl.hasPointerAbs());
    try testing.expect(!cl.hasPointerRel());
    cl.dispatch();
    cl.pointerAbs(10, 20);
    cl.pointerAbsOutput("Virtual-RDP-1", 10, 20);
    cl.pointerRel(1, -1);
    cl.button(c.BTN_LEFT, true);
    cl.scroll(0, 15.0);
    cl.scrollDiscrete(0, 120);
    cl.key(c.KEY_A, true);
    try testing.expectError(error.Disconnected, cl.ping(10));
    cl.deinit();
}

test "eis: initFd with invalid fd fails cleanly" {
    try testing.expectError(error.ConnectFailed, Client.initFd(-1));
}
