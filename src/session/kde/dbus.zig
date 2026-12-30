const std = @import("std");
const c = @import("c");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_dbus);

pub const Error = error{
    OutOfMemory,
    BadAddress,
    ConnectFailed,
    Disconnected,
    Timeout,
    ServiceUnavailable,
    UnknownTarget,
    AccessDenied,
    InvalidArgs,
    UnexpectedReply,
    BusError,
    FdDupFailed,
};

pub const default_timeout_ms: u32 = 5000;

pub const Arg = union(enum) {
    bool: bool,
    i32: i32,
    u32: u32,
    i64: i64,
    u64: u64,
    f64: f64,
    string: [:0]const u8,
    object_path: [:0]const u8,
    fd: c_int,
};

pub const Handler = *const fn (
    msg: ?*c.sd_bus_message,
    userdata: ?*anyopaque,
    ret_error: ?*c.sd_bus_error,
) callconv(.c) c_int;

pub const Slot = struct {
    raw: ?*c.sd_bus_slot = null,

    pub fn deinit(s: *Slot) void {
        if (s.raw) |r| {
            _ = c.sd_bus_slot_unref(r);
            s.raw = null;
        }
    }
};

pub const Bus = struct {
    raw: ?*c.sd_bus = null,

    pub fn openUser() Error!Bus {
        var bus: ?*c.sd_bus = null;
        const rc = c.sd_bus_open_user(&bus);
        if (rc < 0 or bus == null) return mapConnectRc(rc);
        return .{ .raw = bus };
    }

    pub fn openAddress(address: []const u8) Error!Bus {
        try validateAddress(address);
        var addr_buf: [1024]u8 = undefined;
        const addr_z = std.fmt.bufPrintSentinel(&addr_buf, "{s}", .{address}, 0) catch return error.BadAddress;

        var bus: ?*c.sd_bus = null;
        var rc = c.sd_bus_new(&bus);
        if (rc < 0 or bus == null) return mapConnectRc(rc);
        errdefer _ = c.sd_bus_unref(bus);

        rc = c.sd_bus_set_address(bus, addr_z.ptr);
        if (rc < 0) return mapConnectRc(rc);

        rc = c.sd_bus_set_bus_client(bus, 1);
        if (rc < 0) return mapConnectRc(rc);

        rc = c.sd_bus_negotiate_fds(bus, 1);
        if (rc < 0) return mapConnectRc(rc);

        rc = c.sd_bus_start(bus);
        if (rc < 0) return mapConnectRc(rc);

        return .{ .raw = bus };
    }

    pub fn deinit(self: *Bus) void {
        if (self.raw) |b| {
            _ = c.sd_bus_flush_close_unref(b);
            self.raw = null;
        }
    }

    fn ptr(self: *const Bus) Error!*c.sd_bus {
        return self.raw orelse error.Disconnected;
    }

    pub fn fd(self: *const Bus) c_int {
        const b = self.raw orelse return -1;
        const r = c.sd_bus_get_fd(b);
        return if (r < 0) -1 else r;
    }

    pub fn events(self: *const Bus) i16 {
        const b = self.raw orelse return 0;
        const r = c.sd_bus_get_events(b);
        return if (r < 0) 0 else @intCast(r);
    }

    pub fn timeoutUs(self: *const Bus) ?u64 {
        const b = self.raw orelse return null;
        var usec: u64 = 0;
        const r = c.sd_bus_get_timeout(b, &usec);
        if (r < 0 or usec == std.math.maxInt(u64)) return null;
        return usec;
    }

    pub fn timeoutMs(self: *const Bus) i32 {
        const deadline_us = self.timeoutUs() orelse return -1;
        if (deadline_us == 0) return 0;
        const now_us = monotonicUs();
        if (deadline_us <= now_us) return 0;
        const diff_ms = (deadline_us - now_us + 999) / 1000;
        return @intCast(@min(diff_ms, @as(u64, std.math.maxInt(i32))));
    }

    pub fn process(self: *Bus) Error!bool {
        const b = try self.ptr();
        var progressed = false;
        while (true) {
            const rc = c.sd_bus_process(b, null);
            if (rc < 0) return mapRc(rc, null);
            if (rc == 0) break;
            progressed = true;
        }
        const frc = c.sd_bus_flush(b);
        if (frc < 0) return mapRc(frc, null);
        return progressed;
    }

    pub fn uniqueName(self: *const Bus) Error![]const u8 {
        const b = try self.ptr();
        var name: [*c]const u8 = null;
        const rc = c.sd_bus_get_unique_name(b, &name);
        if (rc < 0 or name == null) return mapRc(rc, null);
        return std.mem.span(name);
    }

    pub fn callRaw(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!*c.sd_bus_message {
        const b = try self.ptr();
        const msg = try buildMethodCall(b, dest, path, iface, method, args);
        defer _ = c.sd_bus_message_unref(msg);

        var bus_err = std.mem.zeroes(c.sd_bus_error);
        defer c.sd_bus_error_free(&bus_err);
        var reply: ?*c.sd_bus_message = null;

        const rc = c.sd_bus_call(b, msg, timeoutToUs(timeout_ms), &bus_err, &reply);
        if (rc < 0) return mapRc(rc, &bus_err);
        return reply orelse error.UnexpectedReply;
    }

    pub fn callVoid(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!void {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        _ = c.sd_bus_message_unref(reply);
    }

    pub fn callBool(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!bool {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        defer _ = c.sd_bus_message_unref(reply);
        return readBasicBool(reply);
    }

    pub fn callInt32(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!i32 {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        defer _ = c.sd_bus_message_unref(reply);
        return readBasicInt32(reply);
    }

    pub fn callUint32(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!u32 {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        defer _ = c.sd_bus_message_unref(reply);
        return readBasicUint32(reply);
    }

    pub fn callString(
        self: *Bus,
        gpa: Allocator,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error![]u8 {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        defer _ = c.sd_bus_message_unref(reply);
        const s = try readBasicString(reply);
        return try gpa.dupe(u8, s);
    }

    pub fn callFd(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        arg: ?Arg,
        timeout_ms: u32,
    ) Error!c_int {
        var one: [1]Arg = undefined;
        const args: []const Arg = if (arg) |a| blk: {
            one[0] = a;
            break :blk &one;
        } else &.{};
        return self.callFdArgs(dest, path, iface, method, args, timeout_ms);
    }

    pub fn callFdArgs(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        timeout_ms: u32,
    ) Error!c_int {
        const reply = try self.callRaw(dest, path, iface, method, args, timeout_ms);
        defer _ = c.sd_bus_message_unref(reply);
        return readDupFd(reply);
    }

    pub fn getPropertyString(
        self: *Bus,
        gpa: Allocator,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        timeout_ms: u32,
    ) Error![]u8 {
        const reply = try self.callRaw(
            dest,
            path,
            "org.freedesktop.DBus.Properties",
            "Get",
            &.{ .{ .string = iface }, .{ .string = prop } },
            timeout_ms,
        );
        defer _ = c.sd_bus_message_unref(reply);
        if (c.sd_bus_message_enter_container(reply, 'v', "s") < 0) return error.UnexpectedReply;
        const s = try readBasicString(reply);
        const duped = try gpa.dupe(u8, s);
        _ = c.sd_bus_message_exit_container(reply);
        return duped;
    }

    pub fn getPropertyBool(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        timeout_ms: u32,
    ) Error!bool {
        const reply = try self.callRaw(
            dest,
            path,
            "org.freedesktop.DBus.Properties",
            "Get",
            &.{ .{ .string = iface }, .{ .string = prop } },
            timeout_ms,
        );
        defer _ = c.sd_bus_message_unref(reply);
        if (c.sd_bus_message_enter_container(reply, 'v', "b") < 0) return error.UnexpectedReply;
        const v = try readBasicBool(reply);
        _ = c.sd_bus_message_exit_container(reply);
        return v;
    }

    pub fn getPropertyStringListContains(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        needle: []const u8,
        timeout_ms: u32,
    ) Error!bool {
        const reply = try self.callRaw(
            dest,
            path,
            "org.freedesktop.DBus.Properties",
            "Get",
            &.{ .{ .string = iface }, .{ .string = prop } },
            timeout_ms,
        );
        defer _ = c.sd_bus_message_unref(reply);
        if (c.sd_bus_message_enter_container(reply, 'v', "as") < 0) return error.UnexpectedReply;
        defer _ = c.sd_bus_message_exit_container(reply);
        if (c.sd_bus_message_enter_container(reply, 'a', "s") < 0) return error.UnexpectedReply;
        defer _ = c.sd_bus_message_exit_container(reply);
        while (true) {
            var elem: [*c]const u8 = null;
            const rc = c.sd_bus_message_read_basic(reply, 's', @ptrCast(&elem));
            if (rc < 0) return error.UnexpectedReply;
            if (rc == 0) break;
            if (elem != null and std.mem.eql(u8, std.mem.span(elem), needle)) return true;
        }
        return false;
    }

    pub fn setPropertyString(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        value: [:0]const u8,
        timeout_ms: u32,
    ) Error!void {
        return self.setPropertyVariant(dest, path, iface, prop, "s", .{ .string = value }, timeout_ms);
    }

    pub fn setPropertyBool(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        value: bool,
        timeout_ms: u32,
    ) Error!void {
        return self.setPropertyVariant(dest, path, iface, prop, "b", .{ .bool = value }, timeout_ms);
    }

    fn setPropertyVariant(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        prop: [:0]const u8,
        sig: [:0]const u8,
        val: Arg,
        timeout_ms: u32,
    ) Error!void {
        const b = try self.ptr();
        var msg: ?*c.sd_bus_message = null;
        var rc = c.sd_bus_message_new_method_call(
            b,
            &msg,
            dest.ptr,
            path.ptr,
            "org.freedesktop.DBus.Properties",
            "Set",
        );
        if (rc < 0 or msg == null) return mapRc(rc, null);
        defer _ = c.sd_bus_message_unref(msg);

        try appendArg(msg.?, .{ .string = iface });
        try appendArg(msg.?, .{ .string = prop });
        rc = c.sd_bus_message_open_container(msg, 'v', sig.ptr);
        if (rc < 0) return mapRc(rc, null);
        try appendArg(msg.?, val);
        rc = c.sd_bus_message_close_container(msg);
        if (rc < 0) return mapRc(rc, null);

        var bus_err = std.mem.zeroes(c.sd_bus_error);
        defer c.sd_bus_error_free(&bus_err);
        var reply: ?*c.sd_bus_message = null;
        rc = c.sd_bus_call(b, msg, timeoutToUs(timeout_ms), &bus_err, &reply);
        if (reply) |r| _ = c.sd_bus_message_unref(r);
        if (rc < 0) return mapRc(rc, &bus_err);
    }

    pub fn callAsync(
        self: *Bus,
        dest: [:0]const u8,
        path: [:0]const u8,
        iface: [:0]const u8,
        method: [:0]const u8,
        args: []const Arg,
        callback: Handler,
        userdata: ?*anyopaque,
        timeout_ms: u32,
    ) Error!Slot {
        const b = try self.ptr();
        const msg = try buildMethodCall(b, dest, path, iface, method, args);
        defer _ = c.sd_bus_message_unref(msg);

        var slot: ?*c.sd_bus_slot = null;
        const rc = c.sd_bus_call_async(b, &slot, msg, callback, userdata, timeoutToUs(timeout_ms));
        if (rc < 0) return mapRc(rc, null);
        return .{ .raw = slot };
    }

    pub fn addMatch(
        self: *Bus,
        rule: [:0]const u8,
        callback: Handler,
        userdata: ?*anyopaque,
    ) Error!Slot {
        const b = try self.ptr();
        var slot: ?*c.sd_bus_slot = null;
        const rc = c.sd_bus_add_match(b, &slot, rule.ptr, callback, userdata);
        if (rc < 0) return mapRc(rc, null);
        return .{ .raw = slot };
    }

    pub fn matchSignal(
        self: *Bus,
        sender: ?[:0]const u8,
        path: ?[:0]const u8,
        iface: ?[:0]const u8,
        member: ?[:0]const u8,
        callback: Handler,
        userdata: ?*anyopaque,
    ) Error!Slot {
        const b = try self.ptr();
        var slot: ?*c.sd_bus_slot = null;
        const rc = c.sd_bus_match_signal(
            b,
            &slot,
            if (sender) |s| s.ptr else null,
            if (path) |p| p.ptr else null,
            if (iface) |i| i.ptr else null,
            if (member) |m| m.ptr else null,
            callback,
            userdata,
        );
        if (rc < 0) return mapRc(rc, null);
        return .{ .raw = slot };
    }

    pub fn addObject(
        self: *Bus,
        path: [:0]const u8,
        callback: Handler,
        userdata: ?*anyopaque,
    ) Error!Slot {
        const b = try self.ptr();
        var slot: ?*c.sd_bus_slot = null;
        const rc = c.sd_bus_add_object(b, &slot, path.ptr, callback, userdata);
        if (rc < 0) return mapRc(rc, null);
        return .{ .raw = slot };
    }

    pub fn addObjectVtable(
        self: *Bus,
        path: [:0]const u8,
        iface: [:0]const u8,
        vtable: [*]const c.sd_bus_vtable,
        userdata: ?*anyopaque,
    ) Error!Slot {
        const b = try self.ptr();
        var slot: ?*c.sd_bus_slot = null;
        const rc = c.sd_bus_add_object_vtable(b, &slot, path.ptr, iface.ptr, vtable, userdata);
        if (rc < 0) return mapRc(rc, null);
        return .{ .raw = slot };
    }

    pub fn emitSignal(
        self: *Bus,
        path: [:0]const u8,
        iface: [:0]const u8,
        member: [:0]const u8,
        args: []const Arg,
    ) Error!void {
        const b = try self.ptr();
        var msg: ?*c.sd_bus_message = null;
        var rc = c.sd_bus_message_new_signal(b, &msg, path.ptr, iface.ptr, member.ptr);
        if (rc < 0 or msg == null) return mapRc(rc, null);
        defer _ = c.sd_bus_message_unref(msg);
        for (args) |a| try appendArg(msg.?, a);
        rc = c.sd_bus_send(b, msg, null);
        if (rc < 0) return mapRc(rc, null);
        _ = c.sd_bus_flush(b);
    }
};

pub fn replyArgs(call_msg: *c.sd_bus_message, args: []const Arg) Error!void {
    var reply: ?*c.sd_bus_message = null;
    var rc = c.sd_bus_message_new_method_return(call_msg, &reply);
    if (rc < 0 or reply == null) return mapRc(rc, null);
    defer _ = c.sd_bus_message_unref(reply);
    for (args) |a| try appendArg(reply.?, a);
    rc = c.sd_bus_message_send(reply);
    if (rc < 0) return mapRc(rc, null);
}

pub fn replyEmpty(call_msg: *c.sd_bus_message) Error!void {
    return replyArgs(call_msg, &.{});
}

pub fn replyError(call_msg: *c.sd_bus_message, err_name: [:0]const u8, err_msg: [:0]const u8) Error!void {
    var bus_err = c.sd_bus_error{
        .name = err_name.ptr,
        .message = err_msg.ptr,
        ._need_free = 0,
    };
    const rc = c.sd_bus_reply_method_error(call_msg, &bus_err);
    if (rc < 0) return mapRc(rc, null);
}

pub fn readBasicString(msg: *c.sd_bus_message) Error![]const u8 {
    var s: [*c]const u8 = null;
    const rc = c.sd_bus_message_read_basic(msg, 's', @ptrCast(&s));
    if (rc <= 0 or s == null) return error.UnexpectedReply;
    return std.mem.span(s);
}

pub fn readBasicBool(msg: *c.sd_bus_message) Error!bool {
    var v: c_int = 0;
    const rc = c.sd_bus_message_read_basic(msg, 'b', @ptrCast(&v));
    if (rc <= 0) return error.UnexpectedReply;
    return v != 0;
}

pub fn readBasicInt32(msg: *c.sd_bus_message) Error!i32 {
    var v: i32 = 0;
    const rc = c.sd_bus_message_read_basic(msg, 'i', @ptrCast(&v));
    if (rc <= 0) return error.UnexpectedReply;
    return v;
}

pub fn readBasicUint32(msg: *c.sd_bus_message) Error!u32 {
    var v: u32 = 0;
    const rc = c.sd_bus_message_read_basic(msg, 'u', @ptrCast(&v));
    if (rc <= 0) return error.UnexpectedReply;
    return v;
}

pub fn readDupFd(msg: *c.sd_bus_message) Error!c_int {
    var raw_fd: c_int = -1;
    const rc = c.sd_bus_message_read_basic(msg, 'h', @ptrCast(&raw_fd));
    if (rc <= 0 or raw_fd < 0) return error.UnexpectedReply;
    const duped = c.fcntl(raw_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 0));
    if (duped < 0) return error.FdDupFailed;
    return duped;
}

pub fn validateAddress(address: []const u8) Error!void {
    if (address.len == 0 or address.len >= 1024) return error.BadAddress;
    if (std.mem.indexOfScalar(u8, address, 0) != null) return error.BadAddress;
    const colon = std.mem.indexOfScalar(u8, address, ':') orelse return error.BadAddress;
    if (colon == 0 or colon + 1 >= address.len) return error.BadAddress;
}

fn timeoutToUs(timeout_ms: u32) u64 {
    return @as(u64, timeout_ms) * 1000;
}

fn monotonicUs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(@divTrunc(ts.tv_nsec, 1000)));
}

fn buildMethodCall(
    bus: *c.sd_bus,
    dest: [:0]const u8,
    path: [:0]const u8,
    iface: [:0]const u8,
    method: [:0]const u8,
    args: []const Arg,
) Error!*c.sd_bus_message {
    var msg: ?*c.sd_bus_message = null;
    const rc = c.sd_bus_message_new_method_call(bus, &msg, dest.ptr, path.ptr, iface.ptr, method.ptr);
    if (rc < 0 or msg == null) return mapRc(rc, null);
    errdefer _ = c.sd_bus_message_unref(msg);
    for (args) |a| try appendArg(msg.?, a);
    return msg.?;
}

fn appendArg(msg: *c.sd_bus_message, arg: Arg) Error!void {
    const rc: c_int = switch (arg) {
        .bool => |v| blk: {
            const b: c_int = if (v) 1 else 0;
            break :blk c.sd_bus_message_append_basic(msg, 'b', @ptrCast(&b));
        },
        .i32 => |v| c.sd_bus_message_append_basic(msg, 'i', @ptrCast(&v)),
        .u32 => |v| c.sd_bus_message_append_basic(msg, 'u', @ptrCast(&v)),
        .i64 => |v| c.sd_bus_message_append_basic(msg, 'x', @ptrCast(&v)),
        .u64 => |v| c.sd_bus_message_append_basic(msg, 't', @ptrCast(&v)),
        .f64 => |v| c.sd_bus_message_append_basic(msg, 'd', @ptrCast(&v)),
        .string => |s| c.sd_bus_message_append_basic(msg, 's', s.ptr),
        .object_path => |o| c.sd_bus_message_append_basic(msg, 'o', o.ptr),
        .fd => |f| c.sd_bus_message_append_basic(msg, 'h', @ptrCast(&f)),
    };
    if (rc < 0) return mapRc(rc, null);
}

fn mapConnectRc(rc: c_int) Error {
    return switch (-rc) {
        c.ENOMEM => error.OutOfMemory,
        c.EINVAL, c.EBADMSG => error.BadAddress,
        c.ETIMEDOUT => error.Timeout,
        c.EACCES, c.EPERM => error.AccessDenied,
        else => error.ConnectFailed,
    };
}

fn mapRc(rc: c_int, bus_err: ?*const c.sd_bus_error) Error {
    if (bus_err) |e| {
        if (e.name != null) {
            const name = std.mem.span(e.name);
            const msg = if (e.message != null) std.mem.span(e.message) else "";
            log.debug("D-Bus error {s}: {s} (rc={d})", .{ name, msg, rc });
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_TIMEOUT) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_TIMED_OUT) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_NO_REPLY))
                return error.Timeout;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_SERVICE_UNKNOWN) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_NAME_HAS_NO_OWNER))
                return error.ServiceUnavailable;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_UNKNOWN_METHOD) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_UNKNOWN_OBJECT) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_UNKNOWN_INTERFACE) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_UNKNOWN_PROPERTY))
                return error.UnknownTarget;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_ACCESS_DENIED))
                return error.AccessDenied;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_INVALID_ARGS) or
                std.mem.eql(u8, name, c.SD_BUS_ERROR_INVALID_SIGNATURE))
                return error.InvalidArgs;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_DISCONNECTED))
                return error.Disconnected;
            if (std.mem.eql(u8, name, c.SD_BUS_ERROR_NO_MEMORY))
                return error.OutOfMemory;
        }
    }
    return switch (-rc) {
        c.ENOMEM => error.OutOfMemory,
        c.ETIMEDOUT => error.Timeout,
        c.ECONNRESET, c.ENOTCONN, c.EPIPE, c.ESHUTDOWN => error.Disconnected,
        c.EACCES, c.EPERM => error.AccessDenied,
        c.EINVAL => error.InvalidArgs,
        c.EHOSTUNREACH, c.ESRCH => error.ServiceUnavailable,
        else => error.BusError,
    };
}

const testing = std.testing;

test "dbus: address validation rejects empty, malformed, and NUL addresses" {
    try testing.expectError(error.BadAddress, validateAddress(""));
    try testing.expectError(error.BadAddress, validateAddress("not-an-address"));
    try testing.expectError(error.BadAddress, validateAddress(":path=/tmp/x"));
    try testing.expectError(error.BadAddress, validateAddress("unix:"));
    try testing.expectError(error.BadAddress, validateAddress("unix:path=/tmp/\x00bad"));
    try validateAddress("unix:path=/tmp/bus");
    try validateAddress("unix:abstract=/tmp/dbus-12345");
}

test "dbus: openAddress fails cleanly on unreachable socket" {
    try testing.expectError(error.ConnectFailed, Bus.openAddress("unix:path=/tmp/omastation-no-such-dbus-socket-99999"));
}

test "dbus: default-initialized Bus behaves safely" {
    var b: Bus = .{};
    try testing.expectEqual(@as(c_int, -1), b.fd());
    try testing.expectEqual(@as(i16, 0), b.events());
    try testing.expectEqual(@as(?u64, null), b.timeoutUs());
    try testing.expectEqual(@as(i32, -1), b.timeoutMs());
    try testing.expectError(error.Disconnected, b.uniqueName());
    try testing.expectError(error.Disconnected, b.process());
    b.deinit();
}

const PrivateDaemon = struct {
    pid: c.pid_t,
    addr_buf: [256]u8 = undefined,
    addr_len: usize = 0,

    fn address(self: *const PrivateDaemon) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    fn start() !?PrivateDaemon {
        const bin: [:0]const u8 = blk: {
            const candidates = [_][:0]const u8{ "/usr/bin/dbus-daemon", "/bin/dbus-daemon" };
            for (candidates) |p| {
                if (c.access(p.ptr, c.X_OK) == 0) break :blk p;
            }
            return null;
        };

        var pipefds: [2]c_int = undefined;
        if (c.pipe2(&pipefds, c.O_CLOEXEC) != 0) return error.ConnectFailed;
        errdefer {
            _ = c.close(pipefds[0]);
            _ = c.close(pipefds[1]);
        }

        const pid = c.fork();
        if (pid < 0) return error.ConnectFailed;
        if (pid == 0) {
            _ = c.close(pipefds[0]);
            _ = c.fcntl(pipefds[1], c.F_SETFD, @as(c_int, 0));
            const devnull = c.open("/dev/null", c.O_RDWR);
            if (devnull >= 0) {
                _ = c.dup2(devnull, 0);
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
                if (devnull > 2) _ = c.close(devnull);
            }
            var fd_arg_buf: [32]u8 = undefined;
            const fd_arg = std.fmt.bufPrintSentinel(&fd_arg_buf, "--print-address={d}", .{pipefds[1]}, 0) catch c._exit(127);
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

        _ = c.close(pipefds[1]);
        defer _ = c.close(pipefds[0]);

        var d: PrivateDaemon = .{ .pid = pid };
        errdefer d.stop();

        var total: usize = 0;
        var pfd = c.struct_pollfd{ .fd = pipefds[0], .events = c.POLLIN, .revents = 0 };
        while (total < d.addr_buf.len) {
            const pr = c.poll(&pfd, 1, 3000);
            if (pr <= 0) return error.Timeout;
            const n = c.read(pipefds[0], d.addr_buf[total..].ptr, d.addr_buf.len - total);
            if (n <= 0) break;
            total += @intCast(n);
            if (std.mem.indexOfScalar(u8, d.addr_buf[0..total], '\n')) |nl| {
                d.addr_len = nl;
                break;
            }
        }
        if (d.addr_len == 0) return error.ConnectFailed;
        return d;
    }

    fn stop(self: *PrivateDaemon) void {
        if (self.pid > 0) {
            _ = c.kill(self.pid, c.SIGTERM);
            var status: c_int = 0;
            _ = c.waitpid(self.pid, &status, 0);
            self.pid = 0;
        }
    }
};

fn pumpPair(a: *Bus, b: *Bus, timeout_ms: i32) !void {
    var pfds = [2]c.struct_pollfd{
        .{ .fd = a.fd(), .events = a.events(), .revents = 0 },
        .{ .fd = b.fd(), .events = b.events(), .revents = 0 },
    };
    _ = c.poll(&pfds, 2, timeout_ms);
    _ = try a.process();
    _ = try b.process();
}

test "dbus: live private dbus-daemon roundtrip (GetId, object call, fd pass, signal match, async)" {
    var daemon = (try PrivateDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    var server = try Bus.openAddress(daemon.address());
    defer server.deinit();
    var client = try Bus.openAddress(daemon.address());
    defer client.deinit();

    try testing.expect(server.fd() >= 0);
    try testing.expect(client.fd() >= 0);

    const server_name = try server.uniqueName();
    const client_name = try client.uniqueName();
    try testing.expect(server_name.len > 1 and server_name[0] == ':');
    try testing.expect(!std.mem.eql(u8, server_name, client_name));

    const bus_id = try client.callString(
        testing.allocator,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "GetId",
        &.{},
        2000,
    );
    defer testing.allocator.free(bus_id);
    try testing.expect(bus_id.len > 0);

    const has_dbus = try client.callBool(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameHasOwner",
        &.{.{ .string = "org.freedesktop.DBus" }},
        2000,
    );
    try testing.expect(has_dbus);

    const ServerState = struct {
        called: bool = false,
        got_int: i32 = 0,
        got_str_buf: [64]u8 = undefined,
        got_str_len: usize = 0,
        pipe_read_fd: c_int = -1,

        fn handle(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.omastation.Test", "Echo") > 0) {
                const s = readBasicString(m) catch return -c.EINVAL;
                const n = readBasicInt32(m) catch return -c.EINVAL;
                st.called = true;
                st.got_int = n;
                st.got_str_len = @min(s.len, st.got_str_buf.len);
                @memcpy(st.got_str_buf[0..st.got_str_len], s[0..st.got_str_len]);
                replyArgs(m, &.{.{ .i32 = n * 2 }}) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, "org.omastation.Test", "GetFd") > 0) {
                replyArgs(m, &.{.{ .fd = st.pipe_read_fd }}) catch return -c.EIO;
                return 1;
            }
            return 0;
        }
    };

    var pfd: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe2(&pfd, c.O_CLOEXEC));
    defer _ = c.close(pfd[0]);
    defer _ = c.close(pfd[1]);
    _ = c.write(pfd[1], "OK", 2);

    var srv_state: ServerState = .{ .pipe_read_fd = pfd[0] };
    var obj_slot = try server.addObject("/org/omastation/Test", ServerState.handle, &srv_state);
    defer obj_slot.deinit();

    var srv_name_buf: [64]u8 = undefined;
    const srv_dest = try std.fmt.bufPrintSentinel(&srv_name_buf, "{s}", .{server_name}, 0);

    const AsyncReply = struct {
        done: bool = false,
        value: i32 = 0,
        fn cb(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const r: *@This() = @ptrCast(@alignCast(userdata.?));
            r.value = readBasicInt32(msg.?) catch -1;
            r.done = true;
            return 1;
        }
    };
    var async_reply: AsyncReply = .{};
    var async_slot = try client.callAsync(
        srv_dest,
        "/org/omastation/Test",
        "org.omastation.Test",
        "Echo",
        &.{ .{ .string = "kde-plasma" }, .{ .i32 = 21 } },
        AsyncReply.cb,
        &async_reply,
        2000,
    );
    defer async_slot.deinit();

    var iter: u32 = 0;
    while (!async_reply.done and iter < 50) : (iter += 1) {
        try pumpPair(&server, &client, 50);
    }
    try testing.expect(srv_state.called);
    try testing.expect(async_reply.done);
    try testing.expectEqual(@as(i32, 21), srv_state.got_int);
    try testing.expectEqualStrings("kde-plasma", srv_state.got_str_buf[0..srv_state.got_str_len]);
    try testing.expectEqual(@as(i32, 42), async_reply.value);

    const FdReply = struct {
        done: bool = false,
        fd: c_int = -1,
        fn cb(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const r: *@This() = @ptrCast(@alignCast(userdata.?));
            r.fd = readDupFd(msg.?) catch -1;
            r.done = true;
            return 1;
        }
    };
    var fd_reply: FdReply = .{};
    var fd_slot = try client.callAsync(
        srv_dest,
        "/org/omastation/Test",
        "org.omastation.Test",
        "GetFd",
        &.{},
        FdReply.cb,
        &fd_reply,
        2000,
    );
    defer fd_slot.deinit();

    iter = 0;
    while (!fd_reply.done and iter < 50) : (iter += 1) {
        try pumpPair(&server, &client, 50);
    }
    try testing.expect(fd_reply.done and fd_reply.fd >= 0);
    defer _ = c.close(fd_reply.fd);
    var rb: [2]u8 = undefined;
    try testing.expectEqual(@as(isize, 2), c.read(fd_reply.fd, &rb, 2));
    try testing.expectEqualStrings("OK", &rb);

    const SigState = struct {
        got: bool = false,
        payload_buf: [64]u8 = undefined,
        payload_len: usize = 0,
        fn cb(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(userdata.?));
            const txt = readBasicString(msg.?) catch return 0;
            s.payload_len = @min(txt.len, s.payload_buf.len);
            @memcpy(s.payload_buf[0..s.payload_len], txt[0..s.payload_len]);
            s.got = true;
            return 1;
        }
    };
    var sig_state: SigState = .{};
    var match_slot = try client.addMatch(
        "type='signal',interface='org.omastation.Test',member='Ping'",
        SigState.cb,
        &sig_state,
    );
    defer match_slot.deinit();

    try server.emitSignal(
        "/org/omastation/Test",
        "org.omastation.Test",
        "Ping",
        &.{.{ .string = "hello-signal" }},
    );

    iter = 0;
    while (!sig_state.got and iter < 50) : (iter += 1) {
        try pumpPair(&server, &client, 50);
    }
    try testing.expect(sig_state.got);
    try testing.expectEqualStrings("hello-signal", sig_state.payload_buf[0..sig_state.payload_len]);

    try testing.expectError(
        error.ServiceUnavailable,
        client.callVoid("org.omastation.NoSuchService", "/", "org.omastation.NoSuch", "Nope", &.{}, 1000),
    );
}

test "dbus: live sync properties (Get/Set string & bool) and callFd/callInt32 via server thread" {
    var daemon = (try PrivateDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    const Shared = struct {
        addr: []const u8,
        ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        dest_buf: [64]u8 = undefined,
        dest_len: usize = 0,
        str_buf: [64]u8 = undefined,
        str_len: usize = 0,
        flag: bool = false,
        pipe_fd: c_int = -1,
        got_cap: i32 = 0,

        fn handle(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Get") > 0) {
                _ = readBasicString(m) catch return -c.EINVAL;
                const prop = readBasicString(m) catch return -c.EINVAL;
                var reply: ?*c.sd_bus_message = null;
                if (c.sd_bus_message_new_method_return(m, &reply) < 0 or reply == null) return -c.ENOMEM;
                defer _ = c.sd_bus_message_unref(reply);
                if (std.mem.eql(u8, prop, "outputName")) {
                    var zbuf: [65]u8 = undefined;
                    @memcpy(zbuf[0..st.str_len], st.str_buf[0..st.str_len]);
                    zbuf[st.str_len] = 0;
                    _ = c.sd_bus_message_open_container(reply, 'v', "s");
                    _ = c.sd_bus_message_append_basic(reply, 's', @ptrCast(&zbuf));
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_send(reply);
                    return 1;
                }
                if (std.mem.eql(u8, prop, "mapToWorkspace")) {
                    const b: c_int = if (st.flag) 1 else 0;
                    _ = c.sd_bus_message_open_container(reply, 'v', "b");
                    _ = c.sd_bus_message_append_basic(reply, 'b', @ptrCast(&b));
                    _ = c.sd_bus_message_close_container(reply);
                    _ = c.sd_bus_message_send(reply);
                    return 1;
                }
            }
            if (c.sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Set") > 0) {
                _ = readBasicString(m) catch return -c.EINVAL;
                const prop = readBasicString(m) catch return -c.EINVAL;
                if (std.mem.eql(u8, prop, "outputName")) {
                    if (c.sd_bus_message_enter_container(m, 'v', "s") < 0) return -c.EINVAL;
                    const s = readBasicString(m) catch return -c.EINVAL;
                    _ = c.sd_bus_message_exit_container(m);
                    st.str_len = @min(s.len, st.str_buf.len);
                    @memcpy(st.str_buf[0..st.str_len], s[0..st.str_len]);
                    replyEmpty(m) catch return -c.EIO;
                    return 1;
                }
                if (std.mem.eql(u8, prop, "mapToWorkspace")) {
                    if (c.sd_bus_message_enter_container(m, 'v', "b") < 0) return -c.EINVAL;
                    st.flag = readBasicBool(m) catch return -c.EINVAL;
                    _ = c.sd_bus_message_exit_container(m);
                    replyEmpty(m) catch return -c.EIO;
                    return 1;
                }
            }
            if (c.sd_bus_message_is_method_call(m, "org.kde.KWin.EIS.RemoteDesktop", "connectToEIS") > 0) {
                st.got_cap = readBasicInt32(m) catch return -c.EINVAL;
                replyArgs(m, &.{ .{ .fd = st.pipe_fd }, .{ .i32 = 99 } }) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, "org.kde.kwin.Scripting", "loadScript") > 0) {
                _ = readBasicString(m) catch return -c.EINVAL;
                replyArgs(m, &.{.{ .i32 = 7 }}) catch return -c.EIO;
                return 1;
            }
            return 0;
        }

        fn run(st: *@This()) void {
            var srv = Bus.openAddress(st.addr) catch return;
            defer srv.deinit();
            const u = srv.uniqueName() catch return;
            st.dest_len = @min(u.len, st.dest_buf.len);
            @memcpy(st.dest_buf[0..st.dest_len], u[0..st.dest_len]);
            var s1 = srv.addObject("/org/kde/KWin/InputDevice/event0", handle, st) catch return;
            defer s1.deinit();
            var s2 = srv.addObject("/org/kde/KWin/EIS/RemoteDesktop", handle, st) catch return;
            defer s2.deinit();
            var s3 = srv.addObject("/Scripting", handle, st) catch return;
            defer s3.deinit();
            st.ready.store(true, .release);
            while (!st.stop.load(.acquire)) {
                var pfd = c.struct_pollfd{ .fd = srv.fd(), .events = srv.events(), .revents = 0 };
                _ = c.poll(&pfd, 1, 20);
                _ = srv.process() catch break;
            }
        }
    };

    var pfd: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe2(&pfd, c.O_CLOEXEC));
    defer _ = c.close(pfd[0]);
    defer _ = c.close(pfd[1]);
    _ = c.write(pfd[1], "EIS!", 4);

    var shared: Shared = .{ .addr = daemon.address(), .pipe_fd = pfd[0] };
    const thread = try std.Thread.spawn(.{}, Shared.run, .{&shared});
    defer {
        shared.stop.store(true, .release);
        thread.join();
    }

    var spins: u32 = 0;
    while (!shared.ready.load(.acquire) and spins < 200) : (spins += 1) {
        var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expect(shared.ready.load(.acquire));

    var dest_z_buf: [65]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&dest_z_buf, "{s}", .{shared.dest_buf[0..shared.dest_len]}, 0);

    var client = try Bus.openAddress(daemon.address());
    defer client.deinit();

    try client.setPropertyString(dest, "/org/kde/KWin/InputDevice/event0", "org.kde.KWin.InputDevice", "outputName", "RDP-1", 2000);
    const out_name = try client.getPropertyString(testing.allocator, dest, "/org/kde/KWin/InputDevice/event0", "org.kde.KWin.InputDevice", "outputName", 2000);
    defer testing.allocator.free(out_name);
    try testing.expectEqualStrings("RDP-1", out_name);

    try client.setPropertyBool(dest, "/org/kde/KWin/InputDevice/event0", "org.kde.KWin.InputDevice", "mapToWorkspace", true, 2000);
    try testing.expect(try client.getPropertyBool(dest, "/org/kde/KWin/InputDevice/event0", "org.kde.KWin.InputDevice", "mapToWorkspace", 2000));

    const eis_fd = try client.callFd(dest, "/org/kde/KWin/EIS/RemoteDesktop", "org.kde.KWin.EIS.RemoteDesktop", "connectToEIS", .{ .i32 = 7 }, 2000);
    defer _ = c.close(eis_fd);
    try testing.expectEqual(@as(i32, 7), shared.got_cap);
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 4), c.read(eis_fd, &buf, 4));
    try testing.expectEqualStrings("EIS!", &buf);

    const script_id = try client.callInt32(dest, "/Scripting", "org.kde.kwin.Scripting", "loadScript", &.{.{ .string = "/tmp/bridge.js" }}, 2000);
    try testing.expectEqual(@as(i32, 7), script_id);
}
