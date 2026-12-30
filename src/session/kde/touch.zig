const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const eis = @import("eis.zig");
const touch_mod = @import("../touch.zig");
const uinput = @import("../uinput.zig");
const helper_proto = @import("../helper_proto.zig");
const multimon = @import("../multimon.zig");
const desktop = @import("../desktop.zig");
const rdpei = @import("../../channel/rdpei.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_touch);

pub const kwin_service: [:0]const u8 = "org.kde.KWin";
pub const input_device_manager_path: [:0]const u8 = "/org/kde/KWin/InputDevice";
pub const input_device_manager_iface: [:0]const u8 = "org.kde.KWin.InputDeviceManager";
pub const input_device_iface: [:0]const u8 = "org.kde.KWin.InputDevice";

pub const prop_devices_sys_names: [:0]const u8 = "devicesSysNames";
pub const prop_name: [:0]const u8 = "name";
pub const prop_output_name: [:0]const u8 = "outputName";
pub const prop_map_to_workspace: [:0]const u8 = "mapToWorkspace";

pub const kwin_virtual_prefix = "Virtual-";

pub const Error = error{
    OutOfMemory,
    BadLayout,
    NoSpaceLeft,
};

pub fn kwinOutputName(buf: []u8, rdp_name: []const u8) error{NoSpaceLeft}![:0]const u8 {
    if (std.mem.startsWith(u8, rdp_name, kwin_virtual_prefix)) {
        return std.fmt.bufPrintSentinel(buf, "{s}", .{rdp_name}, 0);
    }
    return std.fmt.bufPrintSentinel(buf, kwin_virtual_prefix ++ "{s}", .{rdp_name}, 0);
}

pub fn deviceObjectPath(buf: []u8, sys_name: []const u8) error{ NoSpaceLeft, InvalidName }![:0]const u8 {
    if (sys_name.len == 0) return error.InvalidName;
    for (sys_name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.InvalidName;
    }
    return std.fmt.bufPrintSentinel(buf, input_device_manager_path ++ "/{s}", .{sys_name}, 0);
}

pub const DeviceBindingSpec = struct {
    dev_buf: [32]u8 = undefined,
    dev_len: usize = 0,
    out_buf: [32]u8 = undefined,
    out_len: usize = 0,

    pub fn deviceName(self: *const DeviceBindingSpec) []const u8 {
        return self.dev_buf[0..self.dev_len];
    }

    pub fn outputName(self: *const DeviceBindingSpec) [:0]const u8 {
        return self.out_buf[0..self.out_len :0];
    }

    pub fn make(kind: uinput.Kind, output_index: usize, rdp_output_name: []const u8) error{NoSpaceLeft}!DeviceBindingSpec {
        var s: DeviceBindingSpec = .{};
        const dn = try uinput.deviceName(&s.dev_buf, kind, output_index);
        s.dev_len = dn.len;
        const on = try kwinOutputName(&s.out_buf, rdp_output_name);
        s.out_len = on.len;
        return s;
    }
};

pub fn parseVariantStringArray(gpa: Allocator, msg: *c.sd_bus_message) dbus.Error![][]u8 {
    if (c.sd_bus_message_enter_container(msg, 'v', "as") < 0) return error.UnexpectedReply;
    const items = try parseStringArray(gpa, msg);
    _ = c.sd_bus_message_exit_container(msg);
    return items;
}

pub fn parseStringArray(gpa: Allocator, msg: *c.sd_bus_message) dbus.Error![][]u8 {
    if (c.sd_bus_message_enter_container(msg, 'a', "s") < 0) return error.UnexpectedReply;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    while (true) {
        var raw: [*c]const u8 = null;
        const rc = c.sd_bus_message_read_basic(msg, 's', @ptrCast(&raw));
        if (rc < 0) return error.UnexpectedReply;
        if (rc == 0) break;
        if (raw == null) return error.UnexpectedReply;
        try out.append(gpa, try gpa.dupe(u8, std.mem.span(raw)));
    }
    _ = c.sd_bus_message_exit_container(msg);
    return out.toOwnedSlice(gpa);
}

pub fn freeStringArray(gpa: Allocator, items: [][]u8) void {
    for (items) |s| gpa.free(s);
    gpa.free(items);
}

pub fn getDevicesSysNames(
    bus: *dbus.Bus,
    gpa: Allocator,
    service: [:0]const u8,
    timeout_ms: u32,
) dbus.Error![][]u8 {
    const reply = try bus.callRaw(
        service,
        input_device_manager_path,
        "org.freedesktop.DBus.Properties",
        "Get",
        &.{ .{ .string = input_device_manager_iface }, .{ .string = prop_devices_sys_names } },
        timeout_ms,
    );
    defer _ = c.sd_bus_message_unref(reply);
    return parseVariantStringArray(gpa, reply);
}

pub const BindOptions = struct {
    service: [:0]const u8 = kwin_service,
    max_wait_ms: i64 = 500,
    poll_interval_ms: u32 = 25,
    dbus_timeout_ms: u32 = 1000,
};

pub const BindResult = enum {
    bound,
    manager_unavailable,
    not_found,
    failed,
};

pub fn bindDeviceToOutput(
    bus: *dbus.Bus,
    gpa: Allocator,
    device_name: []const u8,
    kwin_output_name: [:0]const u8,
    opts: BindOptions,
) BindResult {
    const start = nowMs();
    while (true) {
        const sys_names = getDevicesSysNames(bus, gpa, opts.service, opts.dbus_timeout_ms) catch |err| {
            return switch (err) {
                error.UnknownTarget, error.ServiceUnavailable => .manager_unavailable,
                else => .failed,
            };
        };
        defer freeStringArray(gpa, sys_names);

        for (sys_names) |sys| {
            var path_buf: [128]u8 = undefined;
            const path = deviceObjectPath(&path_buf, sys) catch continue;
            const dev_name = bus.getPropertyString(
                gpa,
                opts.service,
                path,
                input_device_iface,
                prop_name,
                opts.dbus_timeout_ms,
            ) catch continue;
            defer gpa.free(dev_name);

            if (!std.mem.eql(u8, dev_name, device_name)) continue;

            bus.setPropertyBool(
                opts.service,
                path,
                input_device_iface,
                prop_map_to_workspace,
                false,
                opts.dbus_timeout_ms,
            ) catch |err| {
                log.warn("failed to set mapToWorkspace=false on {s} ({s}): {t}", .{ path, device_name, err });
                return .failed;
            };
            bus.setPropertyString(
                opts.service,
                path,
                input_device_iface,
                prop_output_name,
                kwin_output_name,
                opts.dbus_timeout_ms,
            ) catch |err| {
                log.warn("failed to set outputName={s} on {s} ({s}): {t}", .{ kwin_output_name, path, device_name, err });
                return .failed;
            };
            log.info("bound KWin input device {s} ({s}) -> {s}", .{ sys, device_name, kwin_output_name });
            return .bound;
        }

        if (nowMs() - start >= opts.max_wait_ms) {
            log.warn("KWin input device '{s}' did not appear within {d} ms", .{ device_name, opts.max_wait_ms });
            return .not_found;
        }
        sleepMs(opts.poll_interval_ms);
    }
}

pub fn emulatedMotionToLogical(plan: *const multimon.SessionPlan, output_idx: usize, local_x: u32, local_y: u32) [2]f64 {
    std.debug.assert(output_idx < plan.count);
    const o = &plan.outputs[output_idx];
    const scale: f64 = if (o.scale_k > 0) @as(f64, @floatFromInt(o.scale_k)) / 120.0 else 1.0;
    const cx: u32 = if (o.width > 0) @min(local_x, o.width - 1) else 0;
    const cy: u32 = if (o.height > 0) @min(local_y, o.height - 1) else 0;
    const lx = @as(f64, @floatFromInt(o.x)) + @as(f64, @floatFromInt(cx)) / scale;
    const ly = @as(f64, @floatFromInt(o.y)) + @as(f64, @floatFromInt(cy)) / scale;
    return .{ lx, ly };
}

pub fn touchOutputsFromPlan(plan: *const multimon.SessionPlan, buf: *[touch_mod.max_outputs]touch_mod.Output) []const touch_mod.Output {
    const n = @min(plan.count, touch_mod.max_outputs);
    for (plan.outputs[0..n], buf[0..n]) |o, *t| {
        const m = plan.monitors[o.monitor];
        t.* = .{
            .left = m.left,
            .top = m.top,
            .width = @intCast(@as(i64, m.right) - m.left + 1),
            .height = @intCast(@as(i64, m.bottom) - m.top + 1),
            .mode_width = o.width,
            .mode_height = o.height,
        };
    }
    return buf[0..n];
}

pub fn touchGeometryForPlan(plan: *const multimon.SessionPlan, layout: ?*const multimon.Layout, i: usize) uinput.Geometry {
    const o = plan.outputs[i];
    var res: u32 = 4;
    if (layout) |l| {
        const m = l.monitors[o.monitor];
        const e = multimon.effectiveAttributes(m.attributes) catch multimon.EffectiveAttributes{};
        if (e.physical_width_mm) |mm| res = std.math.clamp((m.width + mm / 2) / mm, 1, uinput.max_resolution);
    }
    return .{ .width = o.width, .height = o.height, .resolution = res };
}

pub const TouchController = struct {
    mode: desktop.TouchMode = .off,
    pen: bool = false,
    touch_devs: u16 = 0,
    pen_devs: u16 = 0,
    injector: ?touch_mod.Injector = null,
    emulator: ?rdpei.Emulator = null,
    bind_opts: BindOptions = .{},

    pub fn init() TouchController {
        return .{};
    }

    pub fn touchMode(self: *const TouchController) desktop.TouchMode {
        return self.mode;
    }

    pub fn open(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        layout: ?*const multimon.Layout,
        pen: bool,
        bus: ?*dbus.Bus,
        helper: anytype,
        eis_client: anytype,
    ) Error!desktop.TouchMode {
        self.close(gpa, plan, helper, eis_client);
        var outs: [touch_mod.max_outputs]touch_mod.Output = undefined;
        self.injector = touch_mod.Injector.init(touchOutputsFromPlan(plan, &outs)) catch return error.BadLayout;
        self.pen = pen;

        if (!helper.isConnected()) {
            self.useEmulator(plan);
            return self.mode;
        }

        if (!self.openAndBindDevices(gpa, plan, layout, bus, helper)) {
            self.useEmulator(plan);
            return self.mode;
        }

        self.mode = .devices;
        log.info("KDE touch: {d} touchscreen(s){s} via uinput + KWin InputDevice", .{
            plan.count,
            if (pen) " and pen tablet(s)" else "",
        });
        return .devices;
    }

    pub fn relayout(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        layout: ?*const multimon.Layout,
        bus: ?*dbus.Bus,
        helper: anytype,
        eis_client: anytype,
    ) void {
        if (self.mode == .off) return;
        const prev_mode = self.mode;
        self.releaseAll(gpa, plan, helper, eis_client);

        var outs: [touch_mod.max_outputs]touch_mod.Output = undefined;
        self.injector = touch_mod.Injector.init(touchOutputsFromPlan(plan, &outs)) catch null;

        if (prev_mode == .devices and self.injector != null and helper.isConnected()) {
            for (plan.count..uinput.max_devices) |i| {
                const bit = @as(u16, 1) << @intCast(i);
                if (self.touch_devs & bit != 0) helper.deviceCommand(.{ .close = .{ .kind = .touch, .dev = @intCast(i) } }) catch {};
                if (self.pen_devs & bit != 0) helper.deviceCommand(.{ .close = .{ .kind = .pen, .dev = @intCast(i) } }) catch {};
                self.touch_devs &= ~bit;
                self.pen_devs &= ~bit;
            }
            if (self.openAndBindDevices(gpa, plan, layout, bus, helper)) {
                self.mode = .devices;
                return;
            }
        }
        self.useEmulator(plan);
    }

    pub fn rebindOutputs(self: *const TouchController, gpa: Allocator, plan: *const multimon.SessionPlan, bus: ?*dbus.Bus) void {
        const b = bus orelse return;
        for (0..plan.count) |i| {
            const bit = @as(u16, 1) << @intCast(i);
            const rdp_name = plan.outputs[i].name();
            if (self.touch_devs & bit != 0) {
                const spec = DeviceBindingSpec.make(.touch, i, rdp_name) catch continue;
                _ = bindDeviceToOutput(b, gpa, spec.deviceName(), spec.outputName(), self.bind_opts);
            }
            if (self.pen_devs & bit != 0) {
                const spec = DeviceBindingSpec.make(.pen, i, rdp_name) catch continue;
                _ = bindDeviceToOutput(b, gpa, spec.deviceName(), spec.outputName(), self.bind_opts);
            }
        }
    }

    pub fn releaseAll(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        helper: anytype,
        eis_client: anytype,
    ) void {
        switch (self.mode) {
            .off => {},
            .devices => {
                if (self.injector) |*inj| {
                    var w: std.Io.Writer.Allocating = .init(gpa);
                    defer w.deinit();
                    inj.releaseAll(&w.writer) catch {};
                    if (self.touch_devs | self.pen_devs != 0) helper.sendFrames(w.written());
                }
            },
            .emulated => {
                if (self.emulator) |*em| {
                    var out: [rdpei.max_events_per_contact]rdpei.PointerEvent = undefined;
                    const evs = em.releaseAll(&out) catch return;
                    injectEmulatedEis(plan, evs, eis_client);
                }
            },
        }
    }

    pub fn close(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        helper: anytype,
        eis_client: anytype,
    ) void {
        self.releaseAll(gpa, plan, helper, eis_client);
        if (helper.isConnected()) self.closeDevices(helper);
        self.touch_devs = 0;
        self.pen_devs = 0;
        self.injector = null;
        self.emulator = null;
        self.mode = .off;
    }

    pub fn onHelperLost(self: *TouchController, plan: *const multimon.SessionPlan) void {
        if (self.mode != .devices) return;
        self.touch_devs = 0;
        self.pen_devs = 0;
        if (self.injector) |*inj| {
            var w: std.Io.Writer.Discarding = .init(&.{});
            inj.releaseAll(&w.writer) catch {};
        }
        self.useEmulator(plan);
    }

    pub fn onTouch(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        ev: *const rdpei.TouchEvent,
        helper: anytype,
        eis_client: anytype,
    ) Error!void {
        switch (self.mode) {
            .off => {},
            .devices => {
                if (self.touch_devs == 0) return;
                const inj = &(self.injector orelse return);
                var w: std.Io.Writer.Allocating = .init(gpa);
                defer w.deinit();
                for (ev.frames) |f| {
                    inj.touchFrame(f, &w.writer) catch |err| switch (err) {
                        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                        else => log.warn("KDE touch frame dropped: {t}", .{err}),
                    };
                }
                helper.sendFrames(w.written());
            },
            .emulated => {
                const em = &(self.emulator orelse return);
                for (ev.frames) |f| for (f.contacts) |ct| {
                    var out: [rdpei.max_events_per_contact]rdpei.PointerEvent = undefined;
                    const evs = em.touchContact(ct, &out) catch continue;
                    injectEmulatedEis(plan, evs, eis_client);
                };
            },
        }
    }

    pub fn onPen(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        ev: *const rdpei.PenEvent,
        helper: anytype,
        eis_client: anytype,
    ) Error!void {
        switch (self.mode) {
            .off => {},
            .devices => {
                if (self.pen_devs == 0) return;
                const inj = &(self.injector orelse return);
                var w: std.Io.Writer.Allocating = .init(gpa);
                defer w.deinit();
                for (ev.frames) |f| {
                    inj.penFrame(f, &w.writer) catch |err| switch (err) {
                        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                        else => log.warn("KDE pen frame dropped: {t}", .{err}),
                    };
                }
                helper.sendFrames(w.written());
            },
            .emulated => {
                const em = &(self.emulator orelse return);
                for (ev.frames) |f| for (f.contacts) |ct| {
                    var out: [rdpei.max_events_per_contact]rdpei.PointerEvent = undefined;
                    const evs = em.penContact(ct, &out) catch continue;
                    injectEmulatedEis(plan, evs, eis_client);
                };
            },
        }
    }

    pub fn onDismissHovering(self: *TouchController, contact_id: u8) void {
        switch (self.mode) {
            .off => {},
            .devices => if (self.injector) |*inj| {
                inj.dismissHovering(contact_id) catch {};
            },
            .emulated => if (self.emulator) |*em| {
                em.dismissHovering(contact_id) catch {};
            },
        }
    }

    fn openAndBindDevices(
        self: *TouchController,
        gpa: Allocator,
        plan: *const multimon.SessionPlan,
        layout: ?*const multimon.Layout,
        bus: ?*dbus.Bus,
        helper: anytype,
    ) bool {
        var manager_missing = false;
        for (0..plan.count) |i| {
            const g = touchGeometryForPlan(plan, layout, i);
            const bit = @as(u16, 1) << @intCast(i);
            const rdp_name = plan.outputs[i].name();

            helper.deviceCommand(.{ .open = .{ .kind = .touch, .dev = @intCast(i), .geometry = g } }) catch |err| {
                log.warn("helper touch-open {d} failed ({t}): falling back to EIS emulation", .{ i, err });
                self.closeDevices(helper);
                return false;
            };
            self.touch_devs |= bit;

            if (bus) |b| {
                if (DeviceBindingSpec.make(.touch, i, rdp_name)) |spec| {
                    if (bindDeviceToOutput(b, gpa, spec.deviceName(), spec.outputName(), self.bind_opts) == .manager_unavailable) {
                        manager_missing = true;
                        break;
                    }
                } else |_| {}
            }

            if (!self.pen) continue;
            helper.deviceCommand(.{ .open = .{ .kind = .pen, .dev = @intCast(i), .geometry = g } }) catch |err| {
                log.warn("helper pen-open {d} failed ({t}): falling back to EIS emulation", .{ i, err });
                self.closeDevices(helper);
                return false;
            };
            self.pen_devs |= bit;

            if (bus) |b| {
                if (DeviceBindingSpec.make(.pen, i, rdp_name)) |spec| {
                    if (bindDeviceToOutput(b, gpa, spec.deviceName(), spec.outputName(), self.bind_opts) == .manager_unavailable) {
                        manager_missing = true;
                        break;
                    }
                } else |_| {}
            }
        }

        if (manager_missing) {
            log.info("KWin /org/kde/KWin/InputDevice unavailable: closing uinput devices and using EIS pointer emulation", .{});
            self.closeDevices(helper);
            return false;
        }
        return true;
    }

    fn closeDevices(self: *TouchController, helper: anytype) void {
        for (0..uinput.max_devices) |i| {
            const bit = @as(u16, 1) << @intCast(i);
            if (self.touch_devs & bit != 0) helper.deviceCommand(.{ .close = .{ .kind = .touch, .dev = @intCast(i) } }) catch {};
            if (self.pen_devs & bit != 0) helper.deviceCommand(.{ .close = .{ .kind = .pen, .dev = @intCast(i) } }) catch {};
        }
        self.touch_devs = 0;
        self.pen_devs = 0;
    }

    fn useEmulator(self: *TouchController, plan: *const multimon.SessionPlan) void {
        var outs: [touch_mod.max_outputs]touch_mod.Output = undefined;
        var rects: [touch_mod.max_outputs]rdpei.Output = undefined;
        const ts = touchOutputsFromPlan(plan, &outs);
        for (ts, rects[0..ts.len]) |t, *r| {
            r.* = .{ .left = t.left, .top = t.top, .width = t.width, .height = t.height };
        }
        self.emulator = rdpei.Emulator.init(rects[0..ts.len]) catch null;
        self.mode = if (self.emulator != null) .emulated else .off;
    }
};

fn injectEmulatedEis(plan: *const multimon.SessionPlan, evs: []const rdpei.PointerEvent, eis_client: anytype) void {
    for (evs) |ev| switch (ev) {
        .motion => |m| {
            if (m.output >= plan.count) continue;
            const pt = emulatedMotionToLogical(plan, m.output, m.x, m.y);
            eis_client.pointerAbs(pt[0], pt[1]);
        },
        .button => |b| eis_client.button(b.code, b.pressed),
        .frame => {},
    };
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
    while (c.nanosleep(&ts, &ts) != 0) {}
}

const testing = std.testing;

const MockHelper = struct {
    connected: bool = true,
    fail_open: bool = false,
    opened_touch: u16 = 0,
    opened_pen: u16 = 0,
    frames_bytes: usize = 0,

    pub fn isConnected(self: *const MockHelper) bool {
        return self.connected;
    }

    pub fn deviceCommand(self: *MockHelper, cmd: helper_proto.Command) error{FenceUnavailable}!void {
        switch (cmd) {
            .open => |o| {
                if (self.fail_open) return error.FenceUnavailable;
                const bit = @as(u16, 1) << @intCast(o.dev);
                if (o.kind == .touch) self.opened_touch |= bit else self.opened_pen |= bit;
            },
            .close => |cl| {
                const bit = @as(u16, 1) << @intCast(cl.dev);
                if (cl.kind == .touch) self.opened_touch &= ~bit else self.opened_pen &= ~bit;
            },
            else => {},
        }
    }

    pub fn sendFrames(self: *MockHelper, data: []const u8) void {
        self.frames_bytes += data.len;
    }
};

const MockEisPointer = struct {
    const Event = union(enum) {
        abs: [2]f64,
        button: struct { code: u32, pressed: bool },
    };
    events: [32]Event = undefined,
    len: usize = 0,

    pub fn pointerAbs(self: *MockEisPointer, x: f64, y: f64) void {
        if (self.len < self.events.len) {
            self.events[self.len] = .{ .abs = .{ x, y } };
            self.len += 1;
        }
    }

    pub fn button(self: *MockEisPointer, code: u32, pressed: bool) void {
        if (self.len < self.events.len) {
            self.events[self.len] = .{ .button = .{ .code = code, .pressed = pressed } };
            self.len += 1;
        }
    }
};

fn twoMonitorPlan() multimon.SessionPlan {
    var l: multimon.Layout = .{ .count = 2 };
    l.monitors[0] = .{
        .left = 0,
        .top = 0,
        .width = 1920,
        .height = 1080,
        .primary = true,
        .attributes = .{ .desktop_scale_factor = 100, .device_scale_factor = 100 },
    };
    l.monitors[1] = .{
        .left = 1920,
        .top = 0,
        .width = 3840,
        .height = 2160,
        .primary = false,
        .attributes = .{ .desktop_scale_factor = 200, .device_scale_factor = 100 },
    };
    return multimon.planSession(&l, .{ .base_x = 0 }) catch unreachable;
}

test "kde touch: deviceName and kwinOutputName mapping (omastation-touch/pen-N -> Virtual-RDP-N)" {
    const t0 = try DeviceBindingSpec.make(.touch, 0, "RDP-1");
    try testing.expectEqualStrings("omastation-touch-1", t0.deviceName());
    try testing.expectEqualStrings("Virtual-RDP-1", t0.outputName());

    const p1 = try DeviceBindingSpec.make(.pen, 1, "RDP-2");
    try testing.expectEqualStrings("omastation-pen-2", p1.deviceName());
    try testing.expectEqualStrings("Virtual-RDP-2", p1.outputName());

    const t2 = try DeviceBindingSpec.make(.touch, 2, "Virtual-RDP-3");
    try testing.expectEqualStrings("omastation-touch-3", t2.deviceName());
    try testing.expectEqualStrings("Virtual-RDP-3", t2.outputName());
}

test "kde touch: deviceObjectPath validates sysName and rejects path traversal" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("/org/kde/KWin/InputDevice/event7", try deviceObjectPath(&buf, "event7"));
    try testing.expectError(error.InvalidName, deviceObjectPath(&buf, ""));
    try testing.expectError(error.InvalidName, deviceObjectPath(&buf, "../bad"));
    try testing.expectError(error.InvalidName, deviceObjectPath(&buf, "event0/sub"));
}

test "kde touch: multi-monitor emulatedMotionToLogical accounts for scale and KWin logical offset" {
    const plan = twoMonitorPlan();
    const p0 = emulatedMotionToLogical(&plan, 0, 960, 540);
    try testing.expectApproxEqAbs(@as(f64, 960.0), p0[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 540.0), p0[1], 1e-6);

    const p1 = emulatedMotionToLogical(&plan, 1, 1000, 500);
    try testing.expectApproxEqAbs(@as(f64, 2420.0), p1[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 250.0), p1[1], 1e-6);
}

test "kde touch: TouchController falls back to EIS emulator when helper is unavailable and translates multi-monitor touch & pen" {
    const plan = twoMonitorPlan();
    var ctrl = TouchController.init();
    var helper: MockHelper = .{ .connected = false };
    var mock_eis: MockEisPointer = .{};

    const mode = try ctrl.open(testing.allocator, &plan, null, true, null, &helper, &mock_eis);
    try testing.expectEqual(desktop.TouchMode.emulated, mode);
    defer ctrl.close(testing.allocator, &plan, &helper, &mock_eis);

    const down_flags = rdpei.contact_flag_down | rdpei.contact_flag_inrange | rdpei.contact_flag_incontact;
    const up_flags = rdpei.contact_flag_up;
    const ct_down = [_]rdpei.TouchContact{.{ .contact_id = 1, .x = 2920, .y = 500, .contact_flags = down_flags }};
    const f_down = [_]rdpei.TouchFrame{.{ .contacts = &ct_down }};
    try ctrl.onTouch(testing.allocator, &plan, &.{ .frames = &f_down }, &helper, &mock_eis);

    try testing.expectEqual(@as(usize, 2), mock_eis.len);
    try testing.expectApproxEqAbs(@as(f64, 2420.0), mock_eis.events[0].abs[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 250.0), mock_eis.events[0].abs[1], 1e-6);
    try testing.expectEqual(rdpei.btn_left, mock_eis.events[1].button.code);
    try testing.expect(mock_eis.events[1].button.pressed);

    const ct_up = [_]rdpei.TouchContact{.{ .contact_id = 1, .x = 2920, .y = 500, .contact_flags = up_flags }};
    const f_up = [_]rdpei.TouchFrame{.{ .contacts = &ct_up }};
    try ctrl.onTouch(testing.allocator, &plan, &.{ .frames = &f_up }, &helper, &mock_eis);
    try testing.expectEqual(@as(usize, 3), mock_eis.len);
    try testing.expect(!mock_eis.events[2].button.pressed);

    mock_eis.len = 0;
    const p_down = [_]rdpei.PenContact{.{
        .device_id = 0,
        .x = 100,
        .y = 200,
        .contact_flags = down_flags,
        .pen_flags = rdpei.pen_flag_barrel_pressed,
    }};
    const pf_down = [_]rdpei.PenFrame{.{ .contacts = &p_down }};
    try ctrl.onPen(testing.allocator, &plan, &.{ .frames = &pf_down }, &helper, &mock_eis);
    try testing.expectEqual(@as(usize, 2), mock_eis.len);
    try testing.expectEqual(rdpei.btn_right, mock_eis.events[1].button.code);
    try testing.expect(mock_eis.events[1].button.pressed);
}

test "kde touch: TouchController devices mode sends uinput frames through helper and falls back on helperLost" {
    const plan = twoMonitorPlan();
    var ctrl = TouchController.init();
    var helper: MockHelper = .{ .connected = true };
    var mock_eis: MockEisPointer = .{};

    const mode = try ctrl.open(testing.allocator, &plan, null, true, null, &helper, &mock_eis);
    try testing.expectEqual(desktop.TouchMode.devices, mode);
    try testing.expectEqual(@as(u16, 0b11), helper.opened_touch);
    try testing.expectEqual(@as(u16, 0b11), helper.opened_pen);

    const down_flags = rdpei.contact_flag_down | rdpei.contact_flag_inrange | rdpei.contact_flag_incontact;
    const ct = [_]rdpei.TouchContact{.{ .contact_id = 3, .x = 500, .y = 300, .contact_flags = down_flags }};
    const f = [_]rdpei.TouchFrame{.{ .contacts = &ct }};
    try ctrl.onTouch(testing.allocator, &plan, &.{ .frames = &f }, &helper, &mock_eis);
    try testing.expect(helper.frames_bytes > 0);
    try testing.expectEqual(@as(usize, 0), mock_eis.len);

    helper.connected = false;
    ctrl.onHelperLost(&plan);
    try testing.expectEqual(desktop.TouchMode.emulated, ctrl.touchMode());
    ctrl.close(testing.allocator, &plan, &helper, &mock_eis);
    try testing.expectEqual(desktop.TouchMode.off, ctrl.touchMode());
}

test "kde touch: TouchController compiles cleanly with real eis.Client" {
    const plan = twoMonitorPlan();
    var ctrl = TouchController.init();
    var helper: MockHelper = .{ .connected = false };
    var client: eis.Client = .{};
    defer client.deinit();

    _ = try ctrl.open(testing.allocator, &plan, null, false, null, &helper, &client);
    ctrl.close(testing.allocator, &plan, &helper, &client);
}

test "kde touch: live private dbus-daemon test of devicesSysNames parsing, InputDevice bind, and missing-manager fallback" {
    const bin: [:0]const u8 = blk: {
        for ([_][:0]const u8{ "/usr/bin/dbus-daemon", "/bin/dbus-daemon" }) |p| {
            if (c.access(p.ptr, c.X_OK) == 0) break :blk p;
        }
        return error.SkipZigTest;
    };

    var pfd: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe2(&pfd, c.O_CLOEXEC));
    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        _ = c.close(pfd[0]);
        _ = c.fcntl(pfd[1], c.F_SETFD, @as(c_int, 0));
        const dn = c.open("/dev/null", c.O_RDWR);
        if (dn >= 0) {
            _ = c.dup2(dn, 0);
            _ = c.dup2(dn, 1);
            _ = c.dup2(dn, 2);
            if (dn > 2) _ = c.close(dn);
        }
        var arg_buf: [32]u8 = undefined;
        const fd_arg = std.fmt.bufPrintSentinel(&arg_buf, "--print-address={d}", .{pfd[1]}, 0) catch c._exit(127);
        var argv = [_:null]?[*:0]u8{
            @constCast(bin.ptr),
            @constCast("--session"),
            @constCast("--nofork"),
            @constCast("--nopidfile"),
            @constCast("--address=unix:tmpdir=/tmp"),
            @constCast(fd_arg.ptr),
        };
        _ = c.execv(bin.ptr, &argv);
        c._exit(127);
    }
    _ = c.close(pfd[1]);
    defer {
        _ = c.kill(pid, c.SIGTERM);
        _ = c.waitpid(pid, null, 0);
    }

    var addr_buf: [256]u8 = undefined;
    var total: usize = 0;
    var pollfd = c.struct_pollfd{ .fd = pfd[0], .events = c.POLLIN, .revents = 0 };
    while (total < addr_buf.len) {
        if (c.poll(&pollfd, 1, 3000) <= 0) break;
        const n = c.read(pfd[0], addr_buf[total..].ptr, addr_buf.len - total);
        if (n <= 0) break;
        total += @intCast(n);
        if (std.mem.indexOfScalar(u8, addr_buf[0..total], '\n') != null) break;
    }
    _ = c.close(pfd[0]);
    const nl = std.mem.indexOfScalar(u8, addr_buf[0..total], '\n') orelse return error.ConnectFailed;
    const addr = addr_buf[0..nl];

    const MockInputMgr = struct {
        addr: []const u8,
        ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        dest_buf: [64]u8 = undefined,
        dest_len: usize = 0,
        bound_output_buf: [64]u8 = undefined,
        bound_output_len: usize = 0,
        map_to_workspace: bool = true,
        queries: u32 = 0,

        fn handleMgr(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Get") > 0) {
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                const prop = dbus.readBasicString(m) catch return -c.EINVAL;
                if (std.mem.eql(u8, prop, prop_devices_sys_names)) {
                    st.queries += 1;
                    var reply: ?*c.sd_bus_message = null;
                    if (c.sd_bus_message_new_method_return(m, &reply) < 0 or reply == null) return -c.ENOMEM;
                    defer _ = c.sd_bus_message_unref(reply);
                    _ = c.sd_bus_message_open_container(reply, 'v', "as");
                    _ = c.sd_bus_message_open_container(reply, 'a', "s");
                    _ = c.sd_bus_message_append_basic(reply, 's', "event0");
                    if (st.queries >= 2) {
                        _ = c.sd_bus_message_append_basic(reply, 's', "event9");
                    }
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_send(reply);
                    return 1;
                }
            }
            return 0;
        }

        fn handleDev0(msg: ?*c.sd_bus_message, _: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Get") > 0) {
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                const prop = dbus.readBasicString(m) catch return -c.EINVAL;
                if (std.mem.eql(u8, prop, prop_name)) {
                    var reply: ?*c.sd_bus_message = null;
                    if (c.sd_bus_message_new_method_return(m, &reply) < 0 or reply == null) return -c.ENOMEM;
                    defer _ = c.sd_bus_message_unref(reply);
                    _ = c.sd_bus_message_open_container(reply, 'v', "s");
                    _ = c.sd_bus_message_append_basic(reply, 's', "AT Translated Set 2 keyboard");
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_send(reply);
                    return 1;
                }
            }
            return 0;
        }

        fn handleDev9(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Get") > 0) {
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                const prop = dbus.readBasicString(m) catch return -c.EINVAL;
                if (std.mem.eql(u8, prop, prop_name)) {
                    var reply: ?*c.sd_bus_message = null;
                    if (c.sd_bus_message_new_method_return(m, &reply) < 0 or reply == null) return -c.ENOMEM;
                    defer _ = c.sd_bus_message_unref(reply);
                    _ = c.sd_bus_message_open_container(reply, 'v', "s");
                    _ = c.sd_bus_message_append_basic(reply, 's', "omastation-touch-1");
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_send(reply);
                    return 1;
                }
            }
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Set") > 0) {
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                const prop = dbus.readBasicString(m) catch return -c.EINVAL;
                if (std.mem.eql(u8, prop, prop_map_to_workspace)) {
                    if (c.sd_bus_message_enter_container(m, 'v', "b") < 0) return -c.EINVAL;
                    st.map_to_workspace = dbus.readBasicBool(m) catch return -c.EINVAL;
                    _ = c.sd_bus_message_exit_container(m);
                    dbus.replyEmpty(m) catch return -c.EIO;
                    return 1;
                }
                if (std.mem.eql(u8, prop, prop_output_name)) {
                    if (c.sd_bus_message_enter_container(m, 'v', "s") < 0) return -c.EINVAL;
                    const s = dbus.readBasicString(m) catch return -c.EINVAL;
                    _ = c.sd_bus_message_exit_container(m);
                    st.bound_output_len = @min(s.len, st.bound_output_buf.len);
                    @memcpy(st.bound_output_buf[0..st.bound_output_len], s[0..st.bound_output_len]);
                    dbus.replyEmpty(m) catch return -c.EIO;
                    return 1;
                }
            }
            return 0;
        }

        fn run(st: *@This()) void {
            var srv = dbus.Bus.openAddress(st.addr) catch return;
            defer srv.deinit();
            const u = srv.uniqueName() catch return;
            st.dest_len = @min(u.len, st.dest_buf.len);
            @memcpy(st.dest_buf[0..st.dest_len], u[0..st.dest_len]);
            var s0 = srv.addObject(input_device_manager_path, handleMgr, st) catch return;
            defer s0.deinit();
            var s1 = srv.addObject("/org/kde/KWin/InputDevice/event0", handleDev0, st) catch return;
            defer s1.deinit();
            var s2 = srv.addObject("/org/kde/KWin/InputDevice/event9", handleDev9, st) catch return;
            defer s2.deinit();
            st.ready.store(true, .release);
            while (!st.stop.load(.acquire)) {
                var pf = c.struct_pollfd{ .fd = srv.fd(), .events = srv.events(), .revents = 0 };
                _ = c.poll(&pf, 1, 20);
                _ = srv.process() catch break;
            }
        }
    };

    var mock: MockInputMgr = .{ .addr = addr };
    const thread = try std.Thread.spawn(.{}, MockInputMgr.run, .{&mock});
    defer {
        mock.stop.store(true, .release);
        thread.join();
    }
    var spins: u32 = 0;
    while (!mock.ready.load(.acquire) and spins < 200) : (spins += 1) {
        var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expect(mock.ready.load(.acquire));

    var dest_buf: [65]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&dest_buf, "{s}", .{mock.dest_buf[0..mock.dest_len]}, 0);

    var client = try dbus.Bus.openAddress(addr);
    defer client.deinit();

    const res = bindDeviceToOutput(&client, testing.allocator, "omastation-touch-1", "Virtual-RDP-1", .{
        .service = dest,
        .max_wait_ms = 500,
        .poll_interval_ms = 10,
    });
    try testing.expectEqual(BindResult.bound, res);
    try testing.expectEqual(@as(u32, 2), mock.queries);
    try testing.expect(!mock.map_to_workspace);
    try testing.expectEqualStrings("Virtual-RDP-1", mock.bound_output_buf[0..mock.bound_output_len]);

    var plan_l: multimon.Layout = .{ .count = 1 };
    plan_l.monitors[0] = .{ .left = 0, .top = 0, .width = 1280, .height = 720, .primary = true };
    const plan = try multimon.planSession(&plan_l, .{});
    var ctrl = TouchController.init();
    ctrl.bind_opts = .{ .service = "org.omastation.NoSuchKWin", .max_wait_ms = 100 };
    var helper: MockHelper = .{ .connected = true };
    var mock_eis: MockEisPointer = .{};
    const mode = try ctrl.open(testing.allocator, &plan, null, true, &client, &helper, &mock_eis);
    try testing.expectEqual(desktop.TouchMode.emulated, mode);
    try testing.expectEqual(@as(u16, 0), helper.opened_touch);
    try testing.expectEqual(@as(u16, 0), helper.opened_pen);
}

test "kde touch: touchOutputsFromPlan and touchGeometryForPlan compute axes and physical DPI resolution" {
    var l: multimon.Layout = .{ .count = 2 };
    l.monitors[0] = .{
        .left = 0,
        .top = 0,
        .width = 1920,
        .height = 1080,
        .primary = true,
        .attributes = .{ .physical_width = 480, .physical_height = 270 },
    };
    l.monitors[1] = .{
        .left = 1920,
        .top = 0,
        .width = 3840,
        .height = 2160,
        .primary = false,
        .attributes = .{ .physical_width = 320, .physical_height = 180 },
    };
    const plan = try multimon.planSession(&l, .{});
    var buf: [touch_mod.max_outputs]touch_mod.Output = undefined;
    const outs = touchOutputsFromPlan(&plan, &buf);
    try testing.expectEqual(@as(usize, 2), outs.len);
    try testing.expectEqual(@as(i32, 1920), outs[1].left);
    try testing.expectEqual(@as(u32, 3840), outs[1].mode_width);

    const g0 = touchGeometryForPlan(&plan, &l, 0);
    const g1 = touchGeometryForPlan(&plan, &l, 1);
    const g_default = touchGeometryForPlan(&plan, null, 1);
    try testing.expectEqual(@as(u32, 4), g0.resolution);
    try testing.expectEqual(@as(u32, 12), g1.resolution);
    try testing.expectEqual(@as(u32, 4), g_default.resolution);
}

test "kde touch: relayout shrinking from 2 outputs to 1 closes removed helper devices" {
    const plan2 = twoMonitorPlan();
    var ctrl = TouchController.init();
    var helper: MockHelper = .{ .connected = true };
    var mock_eis: MockEisPointer = .{};

    try testing.expectEqual(desktop.TouchMode.devices, try ctrl.open(testing.allocator, &plan2, null, true, null, &helper, &mock_eis));
    try testing.expectEqual(@as(u16, 0b11), helper.opened_touch);
    try testing.expectEqual(@as(u16, 0b11), helper.opened_pen);

    var l1: multimon.Layout = .{ .count = 1 };
    l1.monitors[0] = .{ .left = 0, .top = 0, .width = 1600, .height = 900, .primary = true };
    const plan1 = try multimon.planSession(&l1, .{});

    ctrl.relayout(testing.allocator, &plan1, &l1, null, &helper, &mock_eis);
    try testing.expectEqual(desktop.TouchMode.devices, ctrl.touchMode());
    try testing.expectEqual(@as(u16, 0b01), helper.opened_touch);
    try testing.expectEqual(@as(u16, 0b01), helper.opened_pen);

    ctrl.close(testing.allocator, &plan1, &helper, &mock_eis);
    try testing.expectEqual(@as(u16, 0), helper.opened_touch);
    try testing.expectEqual(@as(u16, 0), helper.opened_pen);
}

test "kde touch: releaseAll lifts held emulated button and onDismissHovering clears hovering contact" {
    const plan = twoMonitorPlan();
    var ctrl = TouchController.init();
    var helper: MockHelper = .{ .connected = false };
    var mock_eis: MockEisPointer = .{};

    try testing.expectEqual(desktop.TouchMode.emulated, try ctrl.open(testing.allocator, &plan, null, false, null, &helper, &mock_eis));
    defer ctrl.close(testing.allocator, &plan, &helper, &mock_eis);

    const down_flags = rdpei.contact_flag_down | rdpei.contact_flag_inrange | rdpei.contact_flag_incontact;
    const ct = [_]rdpei.TouchContact{.{ .contact_id = 5, .x = 100, .y = 100, .contact_flags = down_flags }};
    const f = [_]rdpei.TouchFrame{.{ .contacts = &ct }};
    try ctrl.onTouch(testing.allocator, &plan, &.{ .frames = &f }, &helper, &mock_eis);
    try testing.expectEqual(@as(usize, 2), mock_eis.len);
    try testing.expect(mock_eis.events[1].button.pressed);

    mock_eis.len = 0;
    ctrl.releaseAll(testing.allocator, &plan, &helper, &mock_eis);
    try testing.expectEqual(@as(usize, 1), mock_eis.len);
    try testing.expectEqual(rdpei.btn_left, mock_eis.events[0].button.code);
    try testing.expect(!mock_eis.events[0].button.pressed);

    const hover_flags = rdpei.contact_flag_update | rdpei.contact_flag_inrange;
    const hct = [_]rdpei.TouchContact{.{ .contact_id = 7, .x = 200, .y = 200, .contact_flags = hover_flags }};
    const hf = [_]rdpei.TouchFrame{.{ .contacts = &hct }};
    try ctrl.onTouch(testing.allocator, &plan, &.{ .frames = &hf }, &helper, &mock_eis);
    try testing.expect(ctrl.emulator.?.owner != null);
    ctrl.onDismissHovering(7);
    try testing.expect(ctrl.emulator.?.owner == null);
}
