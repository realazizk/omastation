const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const types = @import("../types.zig");
const multimon = @import("../multimon.zig");
const window_fit = @import("../window_fit.zig");
const toplevels = @import("../toplevels.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kwin_bridge);

pub const plugin_name: [:0]const u8 = "omastation_bridge";
pub const default_object_path: [:0]const u8 = "/org/omastation/KWinBridge";
pub const bridge_interface: [:0]const u8 = "org.omastation.KWinBridge";

pub const kwin_service: [:0]const u8 = "org.kde.KWin";
pub const kwin_scripting_path: [:0]const u8 = "/Scripting";
pub const kwin_scripting_iface: [:0]const u8 = "org.kde.kwin.Scripting";

pub const heartbeat_interval_ms: i64 = 15_000;
pub const default_command_timeout_ms: u32 = 3000;

pub const script_template = @embedFile("kwin_bridge.js");

pub const Error = dbus.Error || error{
    BadJson,
    ScriptLoadFailed,
    WriteFailed,
    WindowNotFound,
    CommandFailed,
    InvalidTemplateArg,
    NotRunning,
};

pub const WindowId = struct {
    address: u64,
    stable_id: u64,
};

pub fn windowIdFromUuid(uuid: []const u8) WindowId {
    if (parseUuid128(uuid)) |v| {
        return .{
            .address = @truncate(v >> 64),
            .stable_id = @truncate(v),
        };
    }
    return .{
        .address = std.hash.Wyhash.hash(0x6f6d_6173_7461_7469, uuid),
        .stable_id = std.hash.Wyhash.hash(0x6b77_696e_5f62_7269, uuid),
    };
}

fn parseUuid128(raw: []const u8) ?u128 {
    var s = raw;
    if (s.len == 38 and s[0] == '{' and s[37] == '}') {
        s = s[1..37];
    }
    if (s.len != 36) return null;
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return null;

    var acc: u128 = 0;
    for (s, 0..) |ch, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) continue;
        const nib = hexNibble(ch) orelse return null;
        acc = (acc << 4) | nib;
    }
    return acc;
}

fn hexNibble(ch: u8) ?u4 {
    return switch (ch) {
        '0'...'9' => @intCast(ch - '0'),
        'a'...'f' => @intCast(ch - 'a' + 10),
        'A'...'F' => @intCast(ch - 'A' + 10),
        else => null,
    };
}

pub const ScreenInfo = struct {
    name: []const u8,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    scale: f64,
    max_x: i32,
    max_y: i32,
    max_w: i32,
    max_h: i32,
};

pub const WindowInfo = struct {
    uuid: []const u8,
    address: u64,
    stable_id: u64,
    caption: []const u8,
    resource_class: []const u8,
    resource_name: []const u8,
    pid: i64,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    output_name: []const u8,
    desktop_ids: []const []const u8,
    minimized: bool,
    maximized: bool,
    full_screen: bool,
    keep_above: bool,
    floating: bool,
    xwayland: bool,
    exclude_from_capture: bool,
    normal_window: bool,
    skip_taskbar: bool,
    on_all_desktops: bool = false,
    stack_index: usize = 0,
};

pub const Snapshot = struct {
    screens: []ScreenInfo = &.{},
    windows: []WindowInfo = &.{},
    active_uuid: []const u8 = "",
    current_desktop_id: []const u8 = "",

    pub fn findByAddress(self: *const Snapshot, address: u64) ?*const WindowInfo {
        for (self.windows) |*w| {
            if (w.address == address) return w;
        }
        return null;
    }

    pub fn findByUuid(self: *const Snapshot, uuid: []const u8) ?*const WindowInfo {
        for (self.windows) |*w| {
            if (std.mem.eql(u8, w.uuid, uuid)) return w;
        }
        return null;
    }

    pub fn findScreenIndex(self: *const Snapshot, name: []const u8) ?usize {
        for (self.screens, 0..) |s, i| {
            if (std.mem.eql(u8, s.name, name)) return i;
        }
        return null;
    }
};

const JsonNum = struct {
    v: f64 = 0,

    pub fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !JsonNum {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        return .{ .v = try std.json.innerParse(f64, gpa, source, options) };
    }
};

const JsonStr = struct {
    s: []const u8 = "",

    pub fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !JsonStr {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .s = try std.json.innerParse([]const u8, gpa, source, options) };
    }
};

const JsonScreen = struct {
    name: JsonStr = .{},
    x: JsonNum = .{},
    y: JsonNum = .{},
    width: JsonNum = .{},
    height: JsonNum = .{},
    scale: JsonNum = .{ .v = 1.0 },
    maxX: ?JsonNum = null,
    maxY: ?JsonNum = null,
    maxW: ?JsonNum = null,
    maxH: ?JsonNum = null,
};

const JsonWindow = struct {
    uuid: JsonStr = .{},
    caption: JsonStr = .{},
    resourceClass: JsonStr = .{},
    resourceName: JsonStr = .{},
    pid: JsonNum = .{},
    x: JsonNum = .{},
    y: JsonNum = .{},
    width: JsonNum = .{},
    height: JsonNum = .{},
    outputName: JsonStr = .{},
    desktopIds: []const JsonStr = &.{},
    minimized: bool = false,
    maximized: bool = false,
    fullScreen: bool = false,
    keepAbove: bool = false,
    floating: bool = true,
    xwayland: bool = false,
    excludeFromCapture: bool = false,
    normalWindow: bool = true,
    skipTaskbar: bool = false,
    onAllDesktops: bool = false,
    stackIndex: ?JsonNum = null,
};

const JsonSnapshot = struct {
    screens: []const JsonScreen = &.{},
    windows: []const JsonWindow = &.{},
    activeUuid: JsonStr = .{},
    currentDesktopId: JsonStr = .{},
};

const JsonOkReply = struct {
    ok: bool = false,
    @"error": ?JsonStr = null,
};

pub fn parseSnapshot(arena: Allocator, json_in: []const u8) Error!Snapshot {
    const clean = try utf8Clean(arena, json_in);
    const parsed = std.json.parseFromSliceLeaky(JsonSnapshot, arena, clean, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadJson;

    const screens = try arena.alloc(ScreenInfo, parsed.screens.len);
    for (parsed.screens, screens) |js, *out| {
        const sx = roundI32(js.x.v);
        const sy = roundI32(js.y.v);
        const sw = @max(@as(i32, 0), roundI32(js.width.v));
        const sh = @max(@as(i32, 0), roundI32(js.height.v));
        const scale = if (std.math.isFinite(js.scale.v) and js.scale.v > 0) js.scale.v else 1.0;
        const max_x = if (js.maxX) |v| roundI32(v.v) else sx;
        const max_y = if (js.maxY) |v| roundI32(v.v) else sy;
        const max_w = if (js.maxW) |v| @max(@as(i32, 0), roundI32(v.v)) else sw;
        const max_h = if (js.maxH) |v| @max(@as(i32, 0), roundI32(v.v)) else sh;
        out.* = .{
            .name = js.name.s,
            .x = sx,
            .y = sy,
            .width = sw,
            .height = sh,
            .scale = scale,
            .max_x = max_x,
            .max_y = max_y,
            .max_w = max_w,
            .max_h = max_h,
        };
    }

    const windows = try arena.alloc(WindowInfo, parsed.windows.len);
    for (parsed.windows, windows, 0..) |jw, *out, i| {
        const wid = windowIdFromUuid(jw.uuid.s);
        const dids = try arena.alloc([]const u8, jw.desktopIds.len);
        for (jw.desktopIds, dids) |d, *dst| dst.* = d.s;
        const stack_idx: usize = if (jw.stackIndex) |si| blk: {
            if (std.math.isFinite(si.v) and si.v >= 0) {
                break :blk @intFromFloat(@min(@round(si.v), @as(f64, @floatFromInt(std.math.maxInt(u32)))));
            }
            break :blk i;
        } else i;

        out.* = .{
            .uuid = jw.uuid.s,
            .address = wid.address,
            .stable_id = wid.stable_id,
            .caption = jw.caption.s,
            .resource_class = jw.resourceClass.s,
            .resource_name = jw.resourceName.s,
            .pid = roundI64(jw.pid.v),
            .x = roundI32(jw.x.v),
            .y = roundI32(jw.y.v),
            .width = @max(@as(i32, 0), roundI32(jw.width.v)),
            .height = @max(@as(i32, 0), roundI32(jw.height.v)),
            .output_name = jw.outputName.s,
            .desktop_ids = dids,
            .minimized = jw.minimized,
            .maximized = jw.maximized,
            .full_screen = jw.fullScreen,
            .keep_above = jw.keepAbove,
            .floating = jw.floating,
            .xwayland = jw.xwayland,
            .exclude_from_capture = jw.excludeFromCapture,
            .normal_window = jw.normalWindow,
            .skip_taskbar = jw.skipTaskbar,
            .on_all_desktops = jw.onAllDesktops or dids.len == 0,
            .stack_index = stack_idx,
        };
    }

    return .{
        .screens = screens,
        .windows = windows,
        .active_uuid = parsed.activeUuid.s,
        .current_desktop_id = parsed.currentDesktopId.s,
    };
}

pub fn renderScript(gpa: Allocator, bus_name: []const u8, obj_path: []const u8) Error![]u8 {
    if (!isSafeBusName(bus_name) or !isSafeObjectPath(obj_path)) {
        return error.InvalidTemplateArg;
    }
    const after_bus = try replaceAll(gpa, script_template, "__BUS_NAME__", bus_name);
    defer gpa.free(after_bus);
    return try replaceAll(gpa, after_bus, "__OBJ_PATH__", obj_path);
}

fn isSafeBusName(s: []const u8) bool {
    if (s.len == 0 or s.len > 255) return false;
    for (s) |ch| {
        const ok = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.' or ch == ':';
        if (!ok) return false;
    }
    return true;
}

fn isSafeObjectPath(s: []const u8) bool {
    if (s.len == 0 or s.len > 255 or s[0] != '/') return false;
    for (s) |ch| {
        const ok = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '/';
        if (!ok) return false;
    }
    return true;
}

fn replaceAll(gpa: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        try out.appendSlice(gpa, haystack[pos..idx]);
        try out.appendSlice(gpa, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(gpa, haystack[pos..]);
    return out.toOwnedSlice(gpa);
}

fn writeScriptFile(gpa: Allocator, runtime_dir: []const u8, contents: []const u8) Error![:0]u8 {
    if (runtime_dir.len == 0) return error.WriteFailed;
    const trimmed = std.mem.trimEnd(u8, runtime_dir, "/");
    if (trimmed.len == 0) return error.WriteFailed;

    const dir_z = try std.fmt.allocPrintSentinel(gpa, "{s}/omastation", .{trimmed}, 0);
    defer gpa.free(dir_z);
    if (c.mkdir(dir_z.ptr, 0o700) != 0) {
        if (c.__errno_location().* != c.EEXIST) return error.WriteFailed;
    }

    const pid: i64 = @intCast(c.getpid());
    const path_z = try std.fmt.allocPrintSentinel(gpa, "{s}/kwin-bridge-{d}.js", .{ dir_z, pid }, 0);
    errdefer gpa.free(path_z);

    const fd = c.open(
        path_z.ptr,
        c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC | c.O_NOFOLLOW,
        @as(c_uint, 0o600),
    );
    if (fd < 0) return error.WriteFailed;
    defer _ = c.close(fd);

    if (c.fchmod(fd, 0o600) != 0) {
        _ = c.unlink(path_z.ptr);
        return error.WriteFailed;
    }

    var written: usize = 0;
    while (written < contents.len) {
        const n = c.write(fd, contents.ptr + written, contents.len - written);
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            _ = c.unlink(path_z.ptr);
            return error.WriteFailed;
        }
        written += @intCast(n);
    }

    return path_z;
}

pub fn logicalToPhysical(logical: i32, scale: f64) u32 {
    if (logical <= 0 or !std.math.isFinite(scale) or scale <= 0) return 0;
    const raw = @as(f64, @floatFromInt(logical)) * scale;
    if (!std.math.isFinite(raw) or raw <= 0) return 0;
    var px: u32 = @intFromFloat(std.math.clamp(@round(raw), 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32)))));
    if (@as(i64, @intFromFloat(@floor(@as(f64, @floatFromInt(px)) / scale))) < logical) {
        if (px < std.math.maxInt(u32)) px += 1;
    }
    return px;
}

pub fn stripVirtualRdpPrefix(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "Virtual-RDP-")) return name["Virtual-".len..];
    return name;
}

pub fn kwinOutputName(arena: Allocator, plan_name: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, plan_name, "Virtual-")) return try arena.dupe(u8, plan_name);
    return try std.fmt.allocPrint(arena, "Virtual-{s}", .{plan_name});
}

pub fn outputNamesMatch(screen_name: []const u8, want: []const u8) bool {
    if (std.mem.eql(u8, screen_name, want)) return true;
    if (std.mem.startsWith(u8, want, "RDP-") and std.mem.startsWith(u8, screen_name, "Virtual-")) {
        return std.mem.eql(u8, screen_name["Virtual-".len..], want);
    }
    if (std.mem.startsWith(u8, screen_name, "RDP-") and std.mem.startsWith(u8, want, "Virtual-")) {
        return std.mem.eql(u8, want["Virtual-".len..], screen_name);
    }
    return false;
}

pub fn snapshotToMonitors(arena: Allocator, snap: *const Snapshot, normalize_rdp_names: bool) Error![]types.MonitorState {
    const out = try arena.alloc(types.MonitorState, snap.screens.len);
    for (snap.screens, out, 0..) |s, *m, i| {
        const scale = if (std.math.isFinite(s.scale) and s.scale > 0) s.scale else 1.0;
        const px_w = logicalToPhysical(s.width, scale);
        const px_h = logicalToPhysical(s.height, scale);
        const reserved: [4]i32 = if (s.max_w > 0 and s.max_h > 0 and px_w > 0 and px_h > 0) blk: {
            const derived_w: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(px_w)) / scale));
            const derived_h: i64 = @intFromFloat(@floor(@as(f64, @floatFromInt(px_h)) / scale));
            const left = @max(@as(i64, 0), @as(i64, s.max_x) - s.x);
            const top = @max(@as(i64, 0), @as(i64, s.max_y) - s.y);
            const right = @max(@as(i64, 0), (@as(i64, s.x) + derived_w) - (@as(i64, s.max_x) + s.max_w));
            const bottom = @max(@as(i64, 0), (@as(i64, s.y) + derived_h) - (@as(i64, s.max_y) + s.max_h));
            break :blk .{ clampI32(left), clampI32(top), clampI32(right), clampI32(bottom) };
        } else .{ 0, 0, 0, 0 };

        m.* = .{
            .name = if (normalize_rdp_names) stripVirtualRdpPrefix(s.name) else s.name,
            .width = px_w,
            .height = px_h,
            .refresh = 60,
            .x = s.x,
            .y = s.y,
            .scale = scale,
            .transform = 0,
            .disabled = false,
            .workspace = snap.current_desktop_id,
            .id = @intCast(i + 1),
            .reserved = reserved,
        };
    }
    return out;
}

pub fn snapshotToClients(arena: Allocator, snap: *const Snapshot) Error![]types.ClientState {
    const out = try arena.alloc(types.ClientState, snap.windows.len);
    for (snap.windows, out) |w, *cl| {
        const mon_id: i64 = if (snap.findScreenIndex(w.output_name)) |idx| @intCast(idx + 1) else -1;
        const fs: u8 = if (w.full_screen) 2 else if (w.maximized) 1 else 0;
        const active = snap.active_uuid.len > 0 and std.mem.eql(u8, w.uuid, snap.active_uuid);
        cl.* = .{
            .address = w.address,
            .stable_id = w.stable_id,
            .mapped = true,
            .hidden = w.minimized,
            .x = w.x,
            .y = w.y,
            .width = w.width,
            .height = w.height,
            .workspace = if (w.desktop_ids.len > 0) w.desktop_ids[0] else "",
            .floating = w.floating,
            .monitor = mon_id,
            .class = w.resource_class,
            .title = w.caption,
            .initial_class = w.resource_name,
            .initial_title = w.caption,
            .pid = w.pid,
            .xwayland = w.xwayland,
            .pinned = w.on_all_desktops or w.keep_above,
            .fullscreen = fs,
            .focus_history_id = if (active) 0 else -1,
        };
    }
    return out;
}

pub fn placeOutputs(arena: Allocator, snap: *const Snapshot, outputs: []const toplevels.Output) Error![]toplevels.Placed {
    const mons = try snapshotToMonitors(arena, snap, false);
    var list: std.ArrayList(toplevels.Placed) = .empty;
    for (outputs, 0..) |o, i| {
        for (mons) |m| {
            if (!outputNamesMatch(m.name, o.name) or m.disabled) continue;
            try list.append(arena, .{ .output = o, .index = i, .monitor = m });
            break;
        }
    }
    return list.toOwnedSlice(arena);
}

pub fn buildToplevelModel(arena: Allocator, snap: *const Snapshot, outputs: []const toplevels.Output) Error!toplevels.Model {
    const placed = try placeOutputs(arena, snap, outputs);
    if (placed.len == 0) return .{};

    const Entry = struct {
        w: toplevels.Window,
        stack_index: usize,
        minimized: bool,
    };

    var entries: std.ArrayList(Entry) = .empty;
    for (snap.windows) |w| {
        if (w.skip_taskbar) continue;

        const p = blk: {
            for (placed) |*pl| {
                if (outputNamesMatch(w.output_name, pl.monitor.name)) break :blk pl;
            }
            break :blk null;
        } orelse continue;

        if (snap.current_desktop_id.len > 0 and !w.on_all_desktops and w.desktop_ids.len > 0) {
            const on_cur = for (w.desktop_ids) |did| {
                if (std.mem.eql(u8, did, snap.current_desktop_id)) break true;
            } else false;
            if (!on_cur) continue;
        }

        const show: toplevels.Show = if (w.minimized)
            .minimized
        else if (w.full_screen)
            .fullscreen
        else if (w.maximized)
            .maximized
        else
            .normal;

        const rect = p.toRdp(w.x, w.y, w.width, w.height);
        const tw: toplevels.Window = .{
            .address = w.address,
            .stable_id = w.stable_id,
            .title = w.caption,
            .class = w.resource_class,
            .initial_class = w.resource_name,
            .pid = w.pid,
            .rect = rect,
            .visible = if (show == .minimized) null else rect.intersect(p.rdpRect()),
            .show = show,
            .floating = w.floating,
            .pinned = w.keep_above or w.on_all_desktops,
            .xwayland = w.xwayland,
            .workspace_id = 0,
            .workspace = if (w.desktop_ids.len > 0) w.desktop_ids[0] else "",
            .output = p.index,
        };
        try entries.append(arena, .{
            .w = tw,
            .stack_index = w.stack_index,
            .minimized = show == .minimized,
        });
    }

    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            if (a.minimized != b.minimized) return !a.minimized;
            return a.stack_index > b.stack_index;
        }
    }.lt);

    const windows = try arena.alloc(toplevels.Window, entries.items.len);
    for (entries.items, windows) |e, *dst| dst.* = e.w;

    const focused: ?u64 = blk: {
        if (snap.active_uuid.len == 0) break :blk null;
        const addr = windowIdFromUuid(snap.active_uuid).address;
        for (windows) |w| {
            if (w.address == addr and w.show != .minimized) break :blk addr;
        }
        break :blk null;
    };

    return .{ .windows = windows, .active = focused };
}

pub const SavedWindow = struct {
    uuid: []const u8,
    output_name: []const u8,
    desktop_ids: []const []const u8,
    minimized: bool,
    full_screen: bool,
    keep_above: bool,
    exclude_from_capture: bool,
};

pub const SavedPlacement = struct {
    items: []const SavedWindow = &.{},
    current_desktop_id: []const u8 = "",
};

pub const OutputMapping = struct {
    from_output: []const u8,
    to_output: []const u8,
};

pub fn placementFromSnapshot(arena: Allocator, snap: *const Snapshot) Error!SavedPlacement {
    var list: std.ArrayList(SavedWindow) = .empty;
    for (snap.windows) |w| {
        if (w.output_name.len == 0 or types.isRdpOutput(w.output_name)) continue;
        const dids = try arena.alloc([]const u8, w.desktop_ids.len);
        for (w.desktop_ids, dids) |d, *dst| dst.* = try arena.dupe(u8, d);
        try list.append(arena, .{
            .uuid = try arena.dupe(u8, w.uuid),
            .output_name = try arena.dupe(u8, w.output_name),
            .desktop_ids = dids,
            .minimized = w.minimized,
            .full_screen = w.full_screen,
            .keep_above = w.keep_above,
            .exclude_from_capture = w.exclude_from_capture,
        });
    }
    return .{
        .items = try list.toOwnedSlice(arena),
        .current_desktop_id = try arena.dupe(u8, snap.current_desktop_id),
    };
}

pub fn buildMoveToRdpMapping(
    arena: Allocator,
    plan: *const multimon.SessionPlan,
    physical_monitors: []const types.MonitorState,
) Error![]OutputMapping {
    const n = @min(plan.count, multimon.max_monitors);
    if (n == 0) return &.{};

    const Pos = struct { i: usize, x: i64, y: i64 };
    const less = struct {
        fn f(_: void, a: Pos, b: Pos) bool {
            return a.x < b.x or (a.x == b.x and (a.y < b.y or (a.y == b.y and a.i < b.i)));
        }
    }.f;

    var phys: std.ArrayList(Pos) = .empty;
    for (physical_monitors, 0..) |m, i| {
        if (types.isRdpOutput(m.name) or m.disabled) continue;
        try phys.append(arena, .{ .i = i, .x = m.x, .y = m.y });
    }
    std.mem.sort(Pos, phys.items, {}, less);

    var outs: [multimon.max_monitors]Pos = undefined;
    for (plan.outputs[0..n], outs[0..n], 0..) |o, *p, i| {
        const gm = plan.monitors[o.monitor];
        p.* = .{ .i = i, .x = gm.left, .y = gm.top };
    }
    std.mem.sort(Pos, outs[0..n], {}, less);

    const out = try arena.alloc(OutputMapping, phys.items.len);
    for (phys.items, out, 0..) |p, *dst, k| {
        const target_idx = if (k < n) outs[k].i else 0;
        dst.* = .{
            .from_output = try arena.dupe(u8, physical_monitors[p.i].name),
            .to_output = try kwinOutputName(arena, plan.outputs[target_idx].name()),
        };
    }
    return out;
}

pub fn formatMoveToOutputsJson(gpa: Allocator, mappings: []const OutputMapping, default_target: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"op\":\"move_to_outputs\",\"mapping\":[");
    for (mappings, 0..) |m, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"fromOutput\":");
        try appendJsonString(&out, gpa, m.from_output);
        try out.appendSlice(gpa, ",\"toOutput\":");
        try appendJsonString(&out, gpa, m.to_output);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"defaultTarget\":");
    try appendJsonString(&out, gpa, default_target);
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

pub fn formatRestoreWindowsJson(gpa: Allocator, placement: *const SavedPlacement) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"op\":\"restore_windows\",\"items\":[");
    for (placement.items, 0..) |it, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"uuid\":");
        try appendJsonString(&out, gpa, it.uuid);
        try out.appendSlice(gpa, ",\"outputName\":");
        try appendJsonString(&out, gpa, it.output_name);
        try out.appendSlice(gpa, ",\"desktopIds\":[");
        for (it.desktop_ids, 0..) |did, j| {
            if (j > 0) try out.append(gpa, ',');
            try appendJsonString(&out, gpa, did);
        }
        try out.appendSlice(gpa, "],\"minimized\":");
        try out.appendSlice(gpa, if (it.minimized) "true" else "false");
        try out.appendSlice(gpa, ",\"fullScreen\":");
        try out.appendSlice(gpa, if (it.full_screen) "true" else "false");
        try out.appendSlice(gpa, ",\"keepAbove\":");
        try out.appendSlice(gpa, if (it.keep_above) "true" else "false");
        try out.appendSlice(gpa, ",\"excludeFromCapture\":");
        try out.appendSlice(gpa, if (it.exclude_from_capture) "true" else "false");
        try out.append(gpa, '}');
    }
    try out.append(gpa, ']');
    if (placement.current_desktop_id.len > 0) {
        try out.appendSlice(gpa, ",\"currentDesktopId\":");
        try appendJsonString(&out, gpa, placement.current_desktop_id);
    }
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

pub fn formatSetGeometryJson(gpa: Allocator, uuid: []const u8, x: i32, y: i32, width: i32, height: i32) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"op\":\"set_geometry\",\"uuid\":");
    try appendJsonString(&out, gpa, uuid);
    const tail = try std.fmt.allocPrint(gpa, ",\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}}}", .{ x, y, width, height });
    defer gpa.free(tail);
    try out.appendSlice(gpa, tail);
    return out.toOwnedSlice(gpa);
}

fn formatUuidOpJson(gpa: Allocator, op: []const u8, uuid: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"op\":");
    try appendJsonString(&out, gpa, op);
    try out.appendSlice(gpa, ",\"uuid\":");
    try appendJsonString(&out, gpa, uuid);
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

fn formatUuidBoolOpJson(gpa: Allocator, op: []const u8, uuid: []const u8, field: []const u8, val: bool) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"op\":");
    try appendJsonString(&out, gpa, op);
    try out.appendSlice(gpa, ",\"uuid\":");
    try appendJsonString(&out, gpa, uuid);
    try out.appendSlice(gpa, ",\"");
    try out.appendSlice(gpa, field);
    try out.appendSlice(gpa, "\":");
    try out.appendSlice(gpa, if (val) "true" else "false");
    try out.append(gpa, '}');
    return out.toOwnedSlice(gpa);
}

pub fn injectCommandHeader(gpa: Allocator, op_json: []const u8, id: u64, seq: u64) Error![:0]u8 {
    const trimmed = std.mem.trim(u8, op_json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return error.BadJson;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    if (inner.len == 0) {
        return try std.fmt.allocPrintSentinel(gpa, "{{\"id\":{d},\"seq\":{d}}}", .{ id, seq }, 0);
    }
    return try std.fmt.allocPrintSentinel(gpa, "{{\"id\":{d},\"seq\":{d},{s}}}", .{ id, seq, inner }, 0);
}

pub const InitOptions = struct {
    runtime_dir: ?[]const u8 = null,
    object_path: [:0]const u8 = default_object_path,
    kwin_service: [:0]const u8 = kwin_service,
    load_script: bool = true,
};

const PendingCommand = struct {
    id: u64,
    seq: u64,
    json: [:0]u8,
};

const ReplyEntry = struct {
    id: u64,
    payload: []u8,
};

pub const Bridge = struct {
    gpa: Allocator,
    bus: *dbus.Bus,
    obj_slot: dbus.Slot = .{},
    object_path: [:0]u8,
    kwin_dest: [:0]u8,
    script_path: ?[:0]u8 = null,
    script_loaded: bool = false,
    script_id: i32 = -1,
    stopped: bool = false,

    next_cmd_id: u64 = 1,
    next_seq: u64 = 1,
    parked_call: ?*c.sd_bus_message = null,
    parked_since_ms: i64 = 0,
    pending_notify: ?*c.sd_bus_message = null,
    pending_notify_due_ms: i64 = 0,
    notify_coalesce_ms: i64 = default_notify_coalesce_ms,
    cmd_queue: std.ArrayList(PendingCommand) = .empty,
    replies: std.ArrayList(ReplyEntry) = .empty,

    snap_arena: std.heap.ArenaAllocator,
    snapshot: Snapshot = .{},
    has_snapshot: bool = false,
    generation: u64 = 0,

    saved_arena: std.heap.ArenaAllocator,
    saved_placement: ?SavedPlacement = null,

    pub const default_notify_coalesce_ms: i64 = 100;
    pub const remoteapp_notify_coalesce_ms: i64 = 33;

    pub fn init(gpa: Allocator, bus: *dbus.Bus, runtime_dir: []const u8) Error!*Bridge {
        return initWithOptions(gpa, bus, .{
            .runtime_dir = runtime_dir,
            .load_script = true,
        });
    }

    pub fn initWithOptions(gpa: Allocator, bus: *dbus.Bus, opts: InitOptions) Error!*Bridge {
        const self = try gpa.create(Bridge);
        errdefer gpa.destroy(self);

        const obj_path = try gpa.dupeSentinel(u8, opts.object_path, 0);
        errdefer gpa.free(obj_path);
        const kwin_dest = try gpa.dupeSentinel(u8, opts.kwin_service, 0);
        errdefer gpa.free(kwin_dest);

        self.* = .{
            .gpa = gpa,
            .bus = bus,
            .object_path = obj_path,
            .kwin_dest = kwin_dest,
            .snap_arena = std.heap.ArenaAllocator.init(gpa),
            .saved_arena = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer {
            self.snap_arena.deinit();
            self.saved_arena.deinit();
        }

        self.obj_slot = try bus.addObject(self.object_path, handleBusMessage, self);
        errdefer self.obj_slot.deinit();

        if (opts.load_script) {
            const rt = opts.runtime_dir orelse return error.WriteFailed;
            const bus_name = try bus.uniqueName();
            const rendered = try renderScript(gpa, bus_name, self.object_path);
            defer gpa.free(rendered);

            _ = bus.callBool(
                self.kwin_dest,
                kwin_scripting_path,
                kwin_scripting_iface,
                "unloadScript",
                &.{.{ .string = plugin_name }},
                2000,
            ) catch {};

            const path_z = try writeScriptFile(gpa, rt, rendered);
            errdefer {
                _ = c.unlink(path_z.ptr);
                gpa.free(path_z);
            }

            const sid = try bus.callInt32(
                self.kwin_dest,
                kwin_scripting_path,
                kwin_scripting_iface,
                "loadScript",
                &.{ .{ .string = path_z }, .{ .string = plugin_name } },
                3000,
            );
            if (sid < 0) return error.ScriptLoadFailed;
            errdefer {
                _ = bus.callBool(
                    self.kwin_dest,
                    kwin_scripting_path,
                    kwin_scripting_iface,
                    "unloadScript",
                    &.{.{ .string = plugin_name }},
                    1500,
                ) catch {};
            }

            try bus.callVoid(
                self.kwin_dest,
                kwin_scripting_path,
                kwin_scripting_iface,
                "start",
                &.{},
                3000,
            );

            self.script_path = path_z;
            self.script_id = sid;
            self.script_loaded = true;
        }

        return self;
    }

    pub fn deinit(self: *Bridge) void {
        self.stopped = true;

        if (self.parked_call) |call| {
            self.parked_call = null;
            dbus.replyArgs(call, &.{.{ .string = "{\"op\":\"stop\",\"seq\":0}" }}) catch {};
            _ = c.sd_bus_message_unref(call);
        }
        self.flushPendingNotify();

        for (self.cmd_queue.items) |cmd| self.gpa.free(cmd.json);
        self.cmd_queue.deinit(self.gpa);

        for (self.replies.items) |r| self.gpa.free(r.payload);
        self.replies.deinit(self.gpa);

        if (self.bus.raw) |b| _ = c.sd_bus_flush(b);
        self.obj_slot.deinit();

        if (self.script_loaded) {
            _ = self.bus.callBool(
                self.kwin_dest,
                kwin_scripting_path,
                kwin_scripting_iface,
                "unloadScript",
                &.{.{ .string = plugin_name }},
                1500,
            ) catch {};
            self.script_loaded = false;
        }

        if (self.script_path) |p| {
            _ = c.unlink(p.ptr);
            self.gpa.free(p);
            self.script_path = null;
        }

        self.snap_arena.deinit();
        self.saved_arena.deinit();
        self.gpa.free(self.object_path);
        self.gpa.free(self.kwin_dest);
        self.gpa.destroy(self);
    }

    pub fn setNotifyCoalesceMs(self: *Bridge, ms: i64) void {
        self.notify_coalesce_ms = @max(0, ms);
        if (self.notify_coalesce_ms == 0) {
            self.flushPendingNotify();
        } else if (self.pending_notify != null) {
            const cap = nowMs() + self.notify_coalesce_ms;
            if (self.pending_notify_due_ms > cap) self.pending_notify_due_ms = cap;
        }
    }

    pub fn nextNotifyFlushMs(self: *const Bridge) ?i64 {
        return if (self.pending_notify != null) self.pending_notify_due_ms else null;
    }

    fn flushPendingNotify(self: *Bridge) void {
        if (self.pending_notify) |call| {
            self.pending_notify = null;
            defer _ = c.sd_bus_message_unref(call);
            dbus.replyEmpty(call) catch {};
            if (self.bus.raw) |b| _ = c.sd_bus_flush(b);
        }
    }

    pub fn tick(self: *Bridge, now_ms: i64) void {
        if (self.stopped) return;
        _ = self.bus.process() catch {};
        if (self.pending_notify != null and now_ms >= self.pending_notify_due_ms) {
            self.flushPendingNotify();
        }
        if (self.parked_call) |call| {
            if (now_ms - self.parked_since_ms >= heartbeat_interval_ms) {
                self.parked_call = null;
                defer _ = c.sd_bus_message_unref(call);
                const seq = self.next_seq;
                self.next_seq += 1;
                var buf: [64]u8 = undefined;
                const noop = std.fmt.bufPrintSentinel(&buf, "{{\"op\":\"noop\",\"seq\":{d}}}", .{seq}, 0) catch "{\"op\":\"noop\",\"seq\":0}";
                dbus.replyArgs(call, &.{.{ .string = noop }}) catch {};
                if (self.bus.raw) |b| _ = c.sd_bus_flush(b);
            }
        }
    }

    pub fn currentSnapshot(self: *const Bridge) *const Snapshot {
        return &self.snapshot;
    }

    pub fn currentGeneration(self: *const Bridge) u64 {
        return self.generation;
    }

    pub fn savedPlacement(self: *const Bridge) ?*const SavedPlacement {
        if (self.saved_placement) |*p| return p;
        return null;
    }

    pub fn ingestSnapshotJson(self: *Bridge, json: []const u8) Error!void {
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();
        const parsed = try parseSnapshot(next_arena.allocator(), json);
        self.snap_arena.deinit();
        self.snap_arena = next_arena;
        self.snapshot = parsed;
        self.has_snapshot = true;
        self.generation += 1;
    }

    pub fn sendCommand(self: *Bridge, op_json: []const u8, timeout_ms: u32) Error!?[]u8 {
        if (self.stopped) return error.NotRunning;
        const id = self.next_cmd_id;
        self.next_cmd_id += 1;
        const seq = self.next_seq;
        self.next_seq += 1;

        const payload = try injectCommandHeader(self.gpa, op_json, id, seq);
        if (self.parked_call) |call| {
            self.parked_call = null;
            defer {
                _ = c.sd_bus_message_unref(call);
                self.gpa.free(payload);
            }
            try dbus.replyArgs(call, &.{.{ .string = payload }});
            if (self.bus.raw) |b| _ = c.sd_bus_flush(b);
        } else {
            errdefer self.gpa.free(payload);
            try self.cmd_queue.append(self.gpa, .{ .id = id, .seq = seq, .json = payload });
        }

        const deadline = nowMs() + @as(i64, timeout_ms);
        while (true) {
            if (self.takeReply(id)) |reply| return reply;
            _ = try self.bus.process();
            if (self.takeReply(id)) |reply| return reply;

            const remaining = deadline - nowMs();
            if (remaining <= 0) break;

            const fd = self.bus.fd();
            if (fd < 0) return error.Disconnected;
            var pfd = c.struct_pollfd{
                .fd = fd,
                .events = self.bus.events() | @as(i16, c.POLLIN),
                .revents = 0,
            };
            const wait_ms: c_int = @intCast(@min(remaining, 50));
            const pr = c.poll(&pfd, 1, wait_ms);
            if (pr < 0 and c.__errno_location().* != c.EINTR) return error.BusError;
        }

        self.dropQueuedCommand(id);
        return null;
    }

    pub fn refreshSnapshot(self: *Bridge, timeout_ms: u32) Error!void {
        const reply = (try self.sendCommand("{\"op\":\"snapshot\"}", timeout_ms)) orelse return error.Timeout;
        defer self.gpa.free(reply);
        try self.ingestSnapshotJson(reply);
    }

    fn ensureFreshSnapshot(self: *Bridge) Error!void {
        if (self.script_loaded or self.parked_call != null) {
            try self.refreshSnapshot(default_command_timeout_ms);
        }
    }

    pub fn capturePlacement(self: *Bridge, gpa: Allocator) Error!void {
        _ = gpa;
        try self.ensureFreshSnapshot();
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();
        const saved = try placementFromSnapshot(next_arena.allocator(), &self.snapshot);
        self.saved_arena.deinit();
        self.saved_arena = next_arena;
        self.saved_placement = saved;
    }

    pub fn moveWindowsToRdp(
        self: *Bridge,
        plan: *const multimon.SessionPlan,
        physical_monitors: []const types.MonitorState,
    ) Error!void {
        if (plan.count == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const mappings = try buildMoveToRdpMapping(a, plan, physical_monitors);
        const default_target = try kwinOutputName(a, plan.outputs[0].name());
        const cmd = try formatMoveToOutputsJson(self.gpa, mappings, default_target);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn restorePlacement(self: *Bridge) Error!void {
        const saved = &(self.saved_placement orelse return);
        if (saved.items.len == 0 and saved.current_desktop_id.len == 0) return;
        const cmd = try formatRestoreWindowsJson(self.gpa, saved);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub const FitAdapter = struct {
        bridge: *Bridge,

        pub fn monitors(a: FitAdapter, arena: Allocator) Error![]types.MonitorState {
            try a.bridge.ensureFreshSnapshot();
            return snapshotToMonitors(arena, &a.bridge.snapshot, true);
        }

        pub fn clients(a: FitAdapter, arena: Allocator) Error![]types.ClientState {
            return snapshotToClients(arena, &a.bridge.snapshot);
        }

        pub fn apply(a: FitAdapter, gpa: Allocator, ch: window_fit.Change) Error!void {
            _ = gpa;
            try a.bridge.setWindowGeometry(ch.address, ch.to.x, ch.to.y, ch.to.w, ch.to.h);
        }
    };

    pub fn fitAdapter(self: *Bridge) FitAdapter {
        return .{ .bridge = self };
    }

    pub fn toplevelModel(self: *const Bridge, arena: Allocator, outputs: []const toplevels.Output) Error!toplevels.Model {
        return buildToplevelModel(arena, &self.snapshot, outputs);
    }

    pub fn uuidForAddress(self: *const Bridge, address: u64) Error![]const u8 {
        const w = self.snapshot.findByAddress(address) orelse return error.WindowNotFound;
        return w.uuid;
    }

    pub fn activateWindow(self: *Bridge, address: u64) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidOpJson(self.gpa, "activate", uuid);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn minimizeWindow(self: *Bridge, address: u64) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "minimize", uuid, "minimized", true);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn unminimizeWindow(self: *Bridge, address: u64) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "minimize", uuid, "minimized", false);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn maximizeWindow(self: *Bridge, address: u64) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "maximize", uuid, "maximize", true);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn restoreWindow(self: *Bridge, address: u64) Error!void {
        const w = self.snapshot.findByAddress(address) orelse return error.WindowNotFound;
        if (w.minimized) {
            try self.unminimizeWindow(address);
            try self.activateWindow(address);
            return;
        }
        if (w.full_screen) {
            try self.setFullscreen(address, false);
            return;
        }
        const cmd = try formatUuidBoolOpJson(self.gpa, "maximize", w.uuid, "maximize", false);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn setFullscreen(self: *Bridge, address: u64, full_screen: bool) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "fullscreen", uuid, "fullScreen", full_screen);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn setKeepAbove(self: *Bridge, address: u64, keep_above: bool) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "keep_above", uuid, "keepAbove", keep_above);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn setWindowGeometry(self: *Bridge, address: u64, x: i32, y: i32, width: i32, height: i32) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatSetGeometryJson(self.gpa, uuid, x, y, width, height);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn closeWindow(self: *Bridge, address: u64) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidOpJson(self.gpa, "close", uuid);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    pub fn setExcludeFromCapture(self: *Bridge, address: u64, exclude: bool) Error!void {
        const uuid = try self.uuidForAddress(address);
        const cmd = try formatUuidBoolOpJson(self.gpa, "set_exclude_capture", uuid, "exclude", exclude);
        defer self.gpa.free(cmd);
        try self.execOkCommand(cmd);
    }

    fn execOkCommand(self: *Bridge, op_json: []const u8) Error!void {
        const reply = (try self.sendCommand(op_json, default_command_timeout_ms)) orelse return error.Timeout;
        defer self.gpa.free(reply);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(JsonOkReply, arena.allocator(), reply, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadJson;
        if (parsed.ok) return;
        if (parsed.@"error") |err_s| {
            if (std.mem.eql(u8, err_s.s, "not_found")) return error.WindowNotFound;
        }
        return error.CommandFailed;
    }

    fn takeReply(self: *Bridge, id: u64) ?[]u8 {
        for (self.replies.items, 0..) |entry, i| {
            if (entry.id == id) {
                const removed = self.replies.orderedRemove(i);
                return removed.payload;
            }
        }
        return null;
    }

    fn dropQueuedCommand(self: *Bridge, id: u64) void {
        for (self.cmd_queue.items, 0..) |cmd, i| {
            if (cmd.id == id) {
                const removed = self.cmd_queue.orderedRemove(i);
                self.gpa.free(removed.json);
                return;
            }
        }
    }

    fn handleBusMessage(
        msg: ?*c.sd_bus_message,
        userdata: ?*anyopaque,
        _: ?*c.sd_bus_error,
    ) callconv(.c) c_int {
        const self: *Bridge = @ptrCast(@alignCast(userdata orelse return 0));
        const m = msg orelse return 0;

        if (c.sd_bus_message_is_method_call(m, bridge_interface.ptr, "NextCommand") > 0) {
            _ = readFlexU64(m) catch 0;
            if (self.stopped) {
                dbus.replyArgs(m, &.{.{ .string = "{\"op\":\"stop\",\"seq\":0}" }}) catch {};
                return 1;
            }
            if (self.cmd_queue.items.len > 0) {
                const cmd = self.cmd_queue.orderedRemove(0);
                defer self.gpa.free(cmd.json);
                dbus.replyArgs(m, &.{.{ .string = cmd.json }}) catch return -c.EIO;
                return 1;
            }
            if (self.parked_call) |prev| {
                self.parked_call = null;
                dbus.replyArgs(prev, &.{.{ .string = "{\"op\":\"noop\",\"seq\":0}" }}) catch {};
                _ = c.sd_bus_message_unref(prev);
            }
            self.parked_call = c.sd_bus_message_ref(m);
            self.parked_since_ms = nowMs();
            return 1;
        }

        if (c.sd_bus_message_is_method_call(m, bridge_interface.ptr, "CommandReply") > 0) {
            const id = readFlexU64(m) catch return -c.EINVAL;
            const reply_json = dbus.readBasicString(m) catch return -c.EINVAL;
            dbus.replyEmpty(m) catch {};
            if (self.replies.items.len >= 64) {
                const oldest = self.replies.orderedRemove(0);
                self.gpa.free(oldest.payload);
            }
            const copy = self.gpa.dupe(u8, reply_json) catch return -c.ENOMEM;
            self.replies.append(self.gpa, .{ .id = id, .payload = copy }) catch {
                self.gpa.free(copy);
                return -c.ENOMEM;
            };
            return 1;
        }

        if (c.sd_bus_message_is_method_call(m, bridge_interface.ptr, "Notify") > 0) {
            const json = dbus.readBasicString(m) catch return -c.EINVAL;
            if (self.notify_coalesce_ms > 0 and !self.stopped) {
                self.flushPendingNotify();
                self.pending_notify = c.sd_bus_message_ref(m);
                self.pending_notify_due_ms = nowMs() + self.notify_coalesce_ms;
            } else {
                dbus.replyEmpty(m) catch {};
            }
            self.ingestSnapshotJson(json) catch |err| {
                log.warn("ignoring malformed KWin bridge snapshot: {t}", .{err});
            };
            return 1;
        }

        return 0;
    }
};

pub fn readFlexU64(msg: *c.sd_bus_message) dbus.Error!u64 {
    var typ: u8 = 0;
    var contents: [*c]const u8 = null;
    const prc = c.sd_bus_message_peek_type(msg, &typ, &contents);
    if (prc <= 0) return error.UnexpectedReply;
    switch (typ) {
        't' => {
            var v: u64 = 0;
            if (c.sd_bus_message_read_basic(msg, 't', @ptrCast(&v)) <= 0) return error.UnexpectedReply;
            return v;
        },
        'x' => {
            var v: i64 = 0;
            if (c.sd_bus_message_read_basic(msg, 'x', @ptrCast(&v)) <= 0 or v < 0) return error.UnexpectedReply;
            return @intCast(v);
        },
        'u' => {
            var v: u32 = 0;
            if (c.sd_bus_message_read_basic(msg, 'u', @ptrCast(&v)) <= 0) return error.UnexpectedReply;
            return v;
        },
        'i' => {
            var v: i32 = 0;
            if (c.sd_bus_message_read_basic(msg, 'i', @ptrCast(&v)) <= 0 or v < 0) return error.UnexpectedReply;
            return @intCast(v);
        },
        'd' => {
            var v: f64 = 0;
            if (c.sd_bus_message_read_basic(msg, 'd', @ptrCast(&v)) <= 0) return error.UnexpectedReply;
            if (!std.math.isFinite(v) or v < 0) return error.UnexpectedReply;
            return @intFromFloat(@round(v));
        },
        's' => {
            const s = try dbus.readBasicString(msg);
            return std.fmt.parseInt(u64, s, 10) catch return error.UnexpectedReply;
        },
        else => return error.UnexpectedReply,
    }
}

fn appendJsonString(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) error{OutOfMemory}!void {
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\x08' => try out.appendSlice(gpa, "\\b"),
            '\x0c' => try out.appendSlice(gpa, "\\f"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                var esc: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(gpa, &esc);
            },
            else => try out.append(gpa, ch),
        }
    }
    try out.append(gpa, '"');
}

fn utf8Clean(arena: Allocator, json: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(json)) return json;
    var out = try arena.alloc(u8, json.len);
    var i: usize = 0;
    while (i < json.len) {
        const n = std.unicode.utf8ByteSequenceLength(json[i]) catch 0;
        if (n != 0 and i + n <= json.len and std.unicode.utf8ValidateSlice(json[i .. i + n])) {
            @memcpy(out[i .. i + n], json[i .. i + n]);
            i += n;
        } else {
            out[i] = '?';
            i += 1;
        }
    }
    return out;
}

fn roundI32(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -2147483648.0, 2147483647.0));
}

fn roundI64(v: f64) i64 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -9.0e18, 9.0e18));
}

fn clampI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

const testing = std.testing;

test "kwin_bridge: UUID to (address, stable_id) bijective parsing and fallback hashing" {
    const id1 = windowIdFromUuid("{e420c051-0ab3-4fad-b196-a0e4acd9b0ac}");
    try testing.expectEqual(@as(u64, 0xe420c051_0ab3_4fad), id1.address);
    try testing.expectEqual(@as(u64, 0xb196_a0e4acd9b0ac), id1.stable_id);

    const id1_bare = windowIdFromUuid("E420C051-0AB3-4FAD-B196-A0E4ACD9B0AC");
    try testing.expectEqual(id1, id1_bare);

    const id2 = windowIdFromUuid("{e420c051-0ab3-4fad-b196-a0e4acd9b0ad}");
    try testing.expectEqual(id1.address, id2.address);
    try testing.expect(id1.stable_id != id2.stable_id);

    const fb1 = windowIdFromUuid("custom-window-id-1");
    const fb1_again = windowIdFromUuid("custom-window-id-1");
    const fb2 = windowIdFromUuid("custom-window-id-2");
    try testing.expectEqual(fb1, fb1_again);
    try testing.expect(fb1.address != fb1.stable_id);
    try testing.expect(fb1.address != fb2.address);
}

test "kwin_bridge: parseSnapshot handles realistic KWin 6.8.4 JSON, fractional scales, panels, UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const json =
        \\{
        \\  "screens": [
        \\    {"name":"DP-1","x":0,"y":0,"width":2560,"height":1440,"scale":1.5,"maxX":0,"maxY":32,"maxW":2560,"maxH":1360},
        \\    {"name":"Virtual-RDP-1","x":2560,"y":0,"width":1536,"height":864,"scale":1.25,"maxX":2560,"maxY":0,"maxW":1536,"maxH":820}
        \\  ],
        \\  "windows": [
        \\    {
        \\      "uuid":"{11111111-2222-3333-4444-555555555555}",
        \\      "caption":"Konsole — 日本語 / \"Quotes\"",
        \\      "resourceClass":"org.kde.konsole",
        \\      "resourceName":"konsole",
        \\      "pid":4242,
        \\      "x":2600,"y":40,"width":900,"height":600,
        \\      "outputName":"Virtual-RDP-1",
        \\      "desktopIds":["desk-1"],
        \\      "minimized":false,"maximized":false,"fullScreen":false,
        \\      "keepAbove":false,"floating":true,"xwayland":false,
        \\      "excludeFromCapture":true,"normalWindow":true,"skipTaskbar":false,
        \\      "stackIndex":0
        \\    },
        \\    {
        \\      "uuid":"{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}",
        \\      "caption":"Firefox",
        \\      "resourceClass":"firefox",
        \\      "resourceName":"Navigator",
        \\      "pid":5151,
        \\      "x":2560,"y":0,"width":1536,"height":820,
        \\      "outputName":"Virtual-RDP-1",
        \\      "desktopIds":["desk-1","desk-2"],
        \\      "minimized":false,"maximized":true,"fullScreen":false,
        \\      "keepAbove":true,"floating":false,"xwayland":true,
        \\      "excludeFromCapture":false,"normalWindow":true,"skipTaskbar":false,
        \\      "stackIndex":1
        \\    }
        \\  ],
        \\  "activeUuid":"{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}",
        \\  "currentDesktopId":"desk-1"
        \\}
    ;

    const snap = try parseSnapshot(arena.allocator(), json);
    try testing.expectEqual(@as(usize, 2), snap.screens.len);
    try testing.expectEqualStrings("DP-1", snap.screens[0].name);
    try testing.expectEqual(@as(f64, 1.5), snap.screens[0].scale);
    try testing.expectEqual(@as(i32, 32), snap.screens[0].max_y);
    try testing.expectEqual(@as(i32, 1360), snap.screens[0].max_h);
    try testing.expectEqualStrings("Virtual-RDP-1", snap.screens[1].name);
    try testing.expectEqual(@as(f64, 1.25), snap.screens[1].scale);

    try testing.expectEqual(@as(usize, 2), snap.windows.len);
    const w0 = snap.windows[0];
    try testing.expectEqual(@as(u64, 0x11111111_2222_3333), w0.address);
    try testing.expectEqual(@as(u64, 0x4444_555555555555), w0.stable_id);
    try testing.expectEqualStrings("Konsole — 日本語 / \"Quotes\"", w0.caption);
    try testing.expectEqual(@as(i64, 4242), w0.pid);
    try testing.expect(w0.floating);
    try testing.expect(w0.exclude_from_capture);
    try testing.expect(!w0.maximized);
    try testing.expectEqual(@as(usize, 1), w0.desktop_ids.len);

    const w1 = snap.windows[1];
    try testing.expect(w1.maximized);
    try testing.expect(w1.keep_above);
    try testing.expect(!w1.floating);
    try testing.expect(w1.xwayland);
    try testing.expectEqual(@as(usize, 2), w1.desktop_ids.len);
    try testing.expectEqualStrings("desk-1", snap.current_desktop_id);
    try testing.expectEqualStrings("{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}", snap.active_uuid);
}

test "kwin_bridge: parseSnapshot rejects malformed JSON and sanitizes degenerate scale/UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.BadJson, parseSnapshot(arena.allocator(), "{not-json"));
    try testing.expectError(error.BadJson, parseSnapshot(arena.allocator(), "{\"screens\":[{\"name\":123}]}"));

    const raw = "{\"screens\":[{\"name\":\"Virtual-RDP-1\",\"x\":0,\"y\":0,\"width\":800,\"height\":600,\"scale\":0}],\"windows\":[{\"uuid\":\"u1\",\"caption\":\"a\xffb\",\"x\":10.4,\"y\":20.6,\"width\":300,\"height\":200,\"outputName\":\"Virtual-RDP-1\"}]}";
    const snap = try parseSnapshot(arena.allocator(), raw);
    try testing.expectEqual(@as(f64, 1.0), snap.screens[0].scale);
    try testing.expectEqualStrings("a?b", snap.windows[0].caption);
    try testing.expectEqual(@as(i32, 10), snap.windows[0].x);
    try testing.expectEqual(@as(i32, 21), snap.windows[0].y);
}

test "kwin_bridge: MaximizeArea -> reserved[4] -> window_fit.workArea() pixel-exact roundtrip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const cases = [_]ScreenInfo{
        .{ .name = "Virtual-RDP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1.0, .max_x = 0, .max_y = 32, .max_w = 1920, .max_h = 1000 },
        .{ .name = "Virtual-RDP-2", .x = 1920, .y = 0, .width = 1536, .height = 864, .scale = 1.25, .max_x = 1980, .max_y = 0, .max_w = 1476, .max_h = 820 },
        .{ .name = "Virtual-RDP-3", .x = -2560, .y = -100, .width = 2560, .height = 1440, .scale = 1.5, .max_x = -2540, .max_y = -70, .max_w = 2500, .max_h = 1350 },
        .{ .name = "Virtual-RDP-4", .x = 0, .y = 1080, .width = 1920, .height = 1080, .scale = 2.0, .max_x = 0, .max_y = 1108, .max_w = 1920, .max_h = 1052 },
        .{ .name = "Virtual-RDP-5", .x = 100, .y = 50, .width = 1001, .height = 701, .scale = 1.25, .max_x = 110, .max_y = 80, .max_w = 980, .max_h = 650 },
    };

    const snap: Snapshot = .{ .screens = @constCast(&cases) };
    const mons = try snapshotToMonitors(arena.allocator(), &snap, false);
    try testing.expectEqual(cases.len, mons.len);

    for (cases, mons) |sc, m| {
        const wa = window_fit.workArea(m).?;
        try testing.expectEqualDeep(
            window_fit.Rect{ .x = sc.max_x, .y = sc.max_y, .w = sc.max_w, .h = sc.max_h },
            wa,
        );
    }
}

test "kwin_bridge: snapshotToMonitors normalizes Virtual-RDP-N for window_fit.settled()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var screens = [_]ScreenInfo{
        .{ .name = "DP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1.0, .max_x = 0, .max_y = 0, .max_w = 1920, .max_h = 1080 },
        .{ .name = "Virtual-0", .x = 0, .y = 1080, .width = 1024, .height = 768, .scale = 1.0, .max_x = 0, .max_y = 1080, .max_w = 1024, .max_h = 768 },
        .{ .name = "Virtual-RDP-1", .x = 1920, .y = 0, .width = 1536, .height = 864, .scale = 1.25, .max_x = 1920, .max_y = 32, .max_w = 1536, .max_h = 832 },
        .{ .name = "Virtual-RDP-2", .x = 3456, .y = 0, .width = 1280, .height = 720, .scale = 1.5, .max_x = 3456, .max_y = 0, .max_w = 1280, .max_h = 720 },
    };
    const snap: Snapshot = .{ .screens = &screens };
    const norm = try snapshotToMonitors(arena.allocator(), &snap, true);

    try testing.expectEqualStrings("DP-1", norm[0].name);
    try testing.expectEqualStrings("Virtual-0", norm[1].name);
    try testing.expect(!types.isRdpOutput(norm[1].name));
    try testing.expectEqualStrings("RDP-1", norm[2].name);
    try testing.expectEqualStrings("RDP-2", norm[3].name);

    var plan: multimon.SessionPlan = .{ .count = 2 };
    plan.outputs[0] = .{ .monitor = 0, .width = 1920, .height = 1080, .scale_k = 150, .x = 1920, .y = 0, .origin_x = 0, .origin_y = 0 };
    plan.outputs[0].name_len = @intCast((try multimon.outputName(&plan.outputs[0].name_buf, 0)).len);
    plan.outputs[1] = .{ .monitor = 1, .width = 1920, .height = 1080, .scale_k = 180, .x = 3456, .y = 0, .origin_x = 1920, .origin_y = 0 };
    plan.outputs[1].name_len = @intCast((try multimon.outputName(&plan.outputs[1].name_buf, 1)).len);

    try testing.expect(window_fit.settled(&plan, norm));
    const raw = try snapshotToMonitors(arena.allocator(), &snap, false);
    try testing.expectEqualStrings("Virtual-RDP-1", raw[2].name);
    try testing.expect(types.isRdpOutput(raw[2].name));
}

test "kwin_bridge: window_fit.changes() fits KDE floating windows and grows back via Memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const w_oversized = windowIdFromUuid("{00000001-0000-0000-0000-000000000001}");
    const w_offscreen = windowIdFromUuid("{00000002-0000-0000-0000-000000000002}");
    const w_minimized = windowIdFromUuid("{00000003-0000-0000-0000-000000000003}");
    const w_fullscreen = windowIdFromUuid("{00000004-0000-0000-0000-000000000004}");
    const w_maximized = windowIdFromUuid("{00000005-0000-0000-0000-000000000005}");
    const w_tiled = windowIdFromUuid("{00000006-0000-0000-0000-000000000006}");
    const w_physical = windowIdFromUuid("{00000007-0000-0000-0000-000000000007}");

    var screens_small = [_]ScreenInfo{
        .{ .name = "DP-1", .x = 0, .y = 0, .width = 2560, .height = 1440, .scale = 1.0, .max_x = 0, .max_y = 0, .max_w = 2560, .max_h = 1440 },
        .{ .name = "Virtual-RDP-1", .x = 2560, .y = 0, .width = 800, .height = 1000, .scale = 1.0, .max_x = 2560, .max_y = 40, .max_w = 800, .max_h = 960 },
    };
    var windows_small = [_]WindowInfo{
        .{ .uuid = "{00000001-0000-0000-0000-000000000001}", .address = w_oversized.address, .stable_id = w_oversized.stable_id, .caption = "Big", .resource_class = "app", .resource_name = "app", .pid = 1, .x = 2700, .y = 100, .width = 1200, .height = 1100, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000002-0000-0000-0000-000000000002}", .address = w_offscreen.address, .stable_id = w_offscreen.stable_id, .caption = "Off", .resource_class = "app", .resource_name = "app", .pid = 2, .x = 3600, .y = 200, .width = 400, .height = 300, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000003-0000-0000-0000-000000000003}", .address = w_minimized.address, .stable_id = w_minimized.stable_id, .caption = "Min", .resource_class = "app", .resource_name = "app", .pid = 3, .x = 4000, .y = 200, .width = 1200, .height = 1200, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = true, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000004-0000-0000-0000-000000000004}", .address = w_fullscreen.address, .stable_id = w_fullscreen.stable_id, .caption = "FS", .resource_class = "app", .resource_name = "app", .pid = 4, .x = 4000, .y = 0, .width = 1200, .height = 1200, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = true, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000005-0000-0000-0000-000000000005}", .address = w_maximized.address, .stable_id = w_maximized.stable_id, .caption = "Max", .resource_class = "app", .resource_name = "app", .pid = 5, .x = 2560, .y = 40, .width = 1200, .height = 1200, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = true, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000006-0000-0000-0000-000000000006}", .address = w_tiled.address, .stable_id = w_tiled.stable_id, .caption = "Tile", .resource_class = "app", .resource_name = "app", .pid = 6, .x = 4000, .y = 100, .width = 1200, .height = 1200, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = false, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{00000007-0000-0000-0000-000000000007}", .address = w_physical.address, .stable_id = w_physical.stable_id, .caption = "Phys", .resource_class = "app", .resource_name = "app", .pid = 7, .x = 3000, .y = 100, .width = 1200, .height = 1200, .output_name = "DP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
    };

    const snap_small: Snapshot = .{ .screens = &screens_small, .windows = &windows_small, .current_desktop_id = "d1" };
    var mem: window_fit.Memory = .{};
    const list1 = try window_fit.changes(
        a,
        try snapshotToMonitors(a, &snap_small, false),
        try snapshotToClients(a, &snap_small),
        &mem,
        .size,
    );
    try testing.expectEqual(@as(usize, 2), list1.len);
    try testing.expectEqual(w_oversized.address, list1[0].address);
    try testing.expectEqualDeep(window_fit.Rect{ .x = 2560, .y = 40, .w = 800, .h = 960 }, list1[0].to);
    try testing.expect(list1[0].resize);
    try testing.expectEqual(w_offscreen.address, list1[1].address);
    try testing.expectEqualDeep(window_fit.Rect{ .x = 2960, .y = 200, .w = 400, .h = 300 }, list1[1].to);
    try testing.expect(!list1[1].resize);

    windows_small[0].x = list1[0].to.x;
    windows_small[0].y = list1[0].to.y;
    windows_small[0].width = list1[0].to.w;
    windows_small[0].height = list1[0].to.h;
    windows_small[1].x = list1[1].to.x;
    windows_small[1].y = list1[1].to.y;

    screens_small[1] = .{ .name = "Virtual-RDP-1", .x = 2560, .y = 0, .width = 1920, .height = 1200, .scale = 1.0, .max_x = 2560, .max_y = 40, .max_w = 1920, .max_h = 1160 };
    const snap_big: Snapshot = .{ .screens = &screens_small, .windows = &windows_small, .current_desktop_id = "d1" };
    const list2 = try window_fit.changes(
        a,
        try snapshotToMonitors(a, &snap_big, false),
        try snapshotToClients(a, &snap_big),
        &mem,
        .size,
    );
    try testing.expectEqual(@as(usize, 2), list2.len);
    try testing.expectEqual(w_oversized.address, list2[0].address);
    try testing.expectEqualDeep(window_fit.Rect{ .x = 2700, .y = 100, .w = 1200, .h = 1100 }, list2[0].to);
    try testing.expect(list2[0].resize);
}

test "kwin_bridge: buildToplevelModel reverses stackingOrder, clips visibility, and filters desktops" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const w_bot = windowIdFromUuid("{00000010-0000-0000-0000-000000000001}");
    const w_mid = windowIdFromUuid("{00000020-0000-0000-0000-000000000002}");
    const w_top = windowIdFromUuid("{00000030-0000-0000-0000-000000000003}");
    const w_min = windowIdFromUuid("{00000040-0000-0000-0000-000000000004}");
    const w_other_desk = windowIdFromUuid("{00000050-0000-0000-0000-000000000005}");
    const w_skip = windowIdFromUuid("{00000060-0000-0000-0000-000000000006}");

    var screens = [_]ScreenInfo{
        .{ .name = "Virtual-RDP-1", .x = 0, .y = 0, .width = 1920, .height = 1080, .scale = 1.0, .max_x = 0, .max_y = 0, .max_w = 1920, .max_h = 1080 },
    };
    var windows = [_]WindowInfo{
        .{ .uuid = "{00000010-0000-0000-0000-000000000001}", .address = w_bot.address, .stable_id = w_bot.stable_id, .caption = "Bottom", .resource_class = "bot", .resource_name = "bot", .pid = 10, .x = 100, .y = 100, .width = 600, .height = 400, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 0 },
        .{ .uuid = "{00000020-0000-0000-0000-000000000002}", .address = w_mid.address, .stable_id = w_mid.stable_id, .caption = "MaxWin", .resource_class = "mid", .resource_name = "mid", .pid = 20, .x = 0, .y = 0, .width = 1920, .height = 1080, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = true, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 1 },
        .{ .uuid = "{00000030-0000-0000-0000-000000000003}", .address = w_top.address, .stable_id = w_top.stable_id, .caption = "TopFS", .resource_class = "top", .resource_name = "top", .pid = 30, .x = 1500, .y = -20, .width = 600, .height = 500, .output_name = "Virtual-RDP-1", .desktop_ids = &.{}, .on_all_desktops = true, .minimized = false, .maximized = false, .full_screen = true, .keep_above = true, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 2 },
        .{ .uuid = "{00000040-0000-0000-0000-000000000004}", .address = w_min.address, .stable_id = w_min.stable_id, .caption = "Minimized", .resource_class = "min", .resource_name = "min", .pid = 40, .x = 50, .y = 50, .width = 400, .height = 300, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = true, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 5 },
        .{ .uuid = "{00000050-0000-0000-0000-000000000005}", .address = w_other_desk.address, .stable_id = w_other_desk.stable_id, .caption = "OtherDesk", .resource_class = "od", .resource_name = "od", .pid = 50, .x = 0, .y = 0, .width = 300, .height = 300, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d2"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 3 },
        .{ .uuid = "{00000060-0000-0000-0000-000000000006}", .address = w_skip.address, .stable_id = w_skip.stable_id, .caption = "Skip", .resource_class = "sk", .resource_name = "sk", .pid = 60, .x = 0, .y = 0, .width = 200, .height = 200, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = true, .stack_index = 4 },
    };

    const snap: Snapshot = .{
        .screens = &screens,
        .windows = &windows,
        .active_uuid = "{00000030-0000-0000-0000-000000000003}",
        .current_desktop_id = "d1",
    };

    const model = try buildToplevelModel(arena.allocator(), &snap, &.{.{ .name = "Virtual-RDP-1" }});
    try testing.expectEqual(@as(usize, 4), model.windows.len);
    try testing.expectEqual(w_top.address, model.windows[0].address);
    try testing.expectEqual(toplevels.Show.fullscreen, model.windows[0].show);
    try testing.expect(model.windows[0].pinned);
    try testing.expectEqual(@as(?toplevels.Rect, .{ .x = 1500, .y = 0, .width = 420, .height = 480 }), model.windows[0].visible);

    try testing.expectEqual(w_mid.address, model.windows[1].address);
    try testing.expectEqual(toplevels.Show.maximized, model.windows[1].show);

    try testing.expectEqual(w_bot.address, model.windows[2].address);
    try testing.expectEqual(toplevels.Show.normal, model.windows[2].show);

    try testing.expectEqual(w_min.address, model.windows[3].address);
    try testing.expectEqual(toplevels.Show.minimized, model.windows[3].show);
    try testing.expectEqual(@as(?toplevels.Rect, null), model.windows[3].visible);

    try testing.expectEqual(@as(?u64, w_top.address), model.active);

    var snap_min_active = snap;
    snap_min_active.active_uuid = "{00000040-0000-0000-0000-000000000004}";
    const m2 = try buildToplevelModel(arena.allocator(), &snap_min_active, &.{.{ .name = "RDP-1" }});
    try testing.expectEqual(@as(?u64, null), m2.active);
}

test "kwin_bridge: buildToplevelModel multi-monitor fractional DPI (1.25x + 1.5x) coordinates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const w1 = windowIdFromUuid("{10000000-0000-0000-0000-000000000001}");
    const w2 = windowIdFromUuid("{20000000-0000-0000-0000-000000000002}");

    var screens = [_]ScreenInfo{
        .{ .name = "Virtual-RDP-1", .x = 0, .y = 0, .width = 1536, .height = 864, .scale = 1.25, .max_x = 0, .max_y = 0, .max_w = 1536, .max_h = 864 },
        .{ .name = "Virtual-RDP-2", .x = 1536, .y = 0, .width = 1280, .height = 720, .scale = 1.5, .max_x = 1536, .max_y = 0, .max_w = 1280, .max_h = 720 },
    };
    var windows = [_]WindowInfo{
        .{ .uuid = "{10000000-0000-0000-0000-000000000001}", .address = w1.address, .stable_id = w1.stable_id, .caption = "Left", .resource_class = "l", .resource_name = "l", .pid = 1, .x = 80, .y = 40, .width = 800, .height = 600, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 0 },
        .{ .uuid = "{20000000-0000-0000-0000-000000000002}", .address = w2.address, .stable_id = w2.stable_id, .caption = "Right", .resource_class = "r", .resource_name = "r", .pid = 2, .x = 1536 + 100, .y = 40, .width = 800, .height = 600, .output_name = "Virtual-RDP-2", .desktop_ids = &.{"d1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false, .stack_index = 1 },
    };
    const snap: Snapshot = .{ .screens = &screens, .windows = &windows, .current_desktop_id = "d1" };
    const outs = [_]toplevels.Output{
        .{ .name = "RDP-1", .rdp_x = 0, .rdp_y = 0 },
        .{ .name = "RDP-2", .rdp_x = 1920, .rdp_y = 0 },
    };

    const model = try buildToplevelModel(arena.allocator(), &snap, &outs);
    try testing.expectEqual(@as(usize, 2), model.windows.len);
    try testing.expectEqual(w2.address, model.windows[0].address);
    try testing.expectEqual(@as(usize, 1), model.windows[0].output);
    try testing.expectEqualDeep(
        toplevels.Rect{ .x = 1920 + 150, .y = 60, .width = 1200, .height = 900 },
        model.windows[0].rect,
    );
    try testing.expectEqualDeep(
        @as(?toplevels.Rect, .{ .x = 2070, .y = 60, .width = 1200, .height = 900 }),
        model.windows[0].visible,
    );
    try testing.expectEqual(w1.address, model.windows[1].address);
    try testing.expectEqual(@as(usize, 0), model.windows[1].output);
    try testing.expectEqualDeep(
        toplevels.Rect{ .x = 100, .y = 50, .width = 1000, .height = 750 },
        model.windows[1].rect,
    );
}

test "kwin_bridge: placeOutputs roundtrips RDP desktop pixels back to KWin logical coordinates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var screens = [_]ScreenInfo{
        .{ .name = "Virtual-RDP-1", .x = 1920, .y = 0, .width = 1536, .height = 864, .scale = 1.25, .max_x = 1920, .max_y = 0, .max_w = 1536, .max_h = 864 },
    };
    const snap: Snapshot = .{ .screens = &screens };
    const placed = try placeOutputs(arena.allocator(), &snap, &.{.{ .name = "RDP-1", .rdp_x = 0, .rdp_y = 0 }});
    try testing.expectEqual(@as(usize, 1), placed.len);

    const rdp_rect = placed[0].toRdp(1920 + 80, 40, 640, 480);
    try testing.expectEqualDeep(toplevels.Rect{ .x = 100, .y = 50, .width = 800, .height = 600 }, rdp_rect);
    const logical_back = placed[0].toLogical(rdp_rect);
    try testing.expectEqualDeep(toplevels.Rect{ .x = 2000, .y = 40, .width = 640, .height = 480 }, logical_back);
}

test "kwin_bridge: outputNamesMatch handles exact, RDP-N, Virtual-RDP-N, and rejects mismatches" {
    try testing.expect(outputNamesMatch("Virtual-RDP-1", "Virtual-RDP-1"));
    try testing.expect(outputNamesMatch("Virtual-RDP-1", "RDP-1"));
    try testing.expect(outputNamesMatch("RDP-2", "Virtual-RDP-2"));
    try testing.expect(outputNamesMatch("DP-1", "DP-1"));
    try testing.expect(!outputNamesMatch("Virtual-RDP-1", "RDP-2"));
    try testing.expect(!outputNamesMatch("Virtual-0", "0"));
    try testing.expect(!outputNamesMatch("DP-1", "HDMI-A-1"));
}

test "kwin_bridge: placementFromSnapshot skips RDP outputs and captures all window flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var windows = [_]WindowInfo{
        .{ .uuid = "{11111111-0000-0000-0000-000000000001}", .address = 1, .stable_id = 1, .caption = "A", .resource_class = "a", .resource_name = "a", .pid = 1, .x = 0, .y = 0, .width = 500, .height = 400, .output_name = "DP-1", .desktop_ids = &.{"desk-1"}, .minimized = true, .maximized = false, .full_screen = false, .keep_above = true, .floating = true, .xwayland = false, .exclude_from_capture = true, .normal_window = true, .skip_taskbar = false },
        .{ .uuid = "{22222222-0000-0000-0000-000000000002}", .address = 2, .stable_id = 2, .caption = "B", .resource_class = "b", .resource_name = "b", .pid = 2, .x = 0, .y = 0, .width = 500, .height = 400, .output_name = "Virtual-RDP-1", .desktop_ids = &.{"desk-1"}, .minimized = false, .maximized = false, .full_screen = false, .keep_above = false, .floating = true, .xwayland = false, .exclude_from_capture = false, .normal_window = true, .skip_taskbar = false },
    };
    const snap: Snapshot = .{ .windows = &windows, .current_desktop_id = "desk-1" };
    const saved = try placementFromSnapshot(a, &snap);
    try testing.expectEqual(@as(usize, 1), saved.items.len);
    try testing.expectEqualStrings("DP-1", saved.items[0].output_name);
    try testing.expect(saved.items[0].minimized);
    try testing.expect(saved.items[0].keep_above);
    try testing.expect(saved.items[0].exclude_from_capture);
    try testing.expectEqualStrings("desk-1", saved.current_desktop_id);
}

test "kwin_bridge: buildMoveToRdpMapping mirrors console.workspaceTargets left-to-right order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var layout: multimon.Layout = .{ .count = 2 };
    layout.monitors[0] = .{ .left = 0, .top = 0, .width = 1920, .height = 1080, .primary = true };
    layout.monitors[1] = .{ .left = -1920, .top = 0, .width = 1920, .height = 1080, .primary = false };
    const plan = try multimon.planSession(&layout, .{});

    const phys = [_]types.MonitorState{
        .{ .name = "HDMI-A-1", .width = 1920, .height = 1080, .refresh = 60, .x = 1920, .y = 0, .scale = 1, .transform = 0, .disabled = false, .workspace = "" },
        .{ .name = "DP-1", .width = 1920, .height = 1080, .refresh = 60, .x = 0, .y = 0, .scale = 1, .transform = 0, .disabled = false, .workspace = "" },
        .{ .name = "DP-2", .width = 1920, .height = 1080, .refresh = 60, .x = 3840, .y = 0, .scale = 1, .transform = 0, .disabled = false, .workspace = "" },
        .{ .name = "Virtual-RDP-1", .width = 1920, .height = 1080, .refresh = 60, .x = 6000, .y = 0, .scale = 1, .transform = 0, .disabled = false, .workspace = "" },
    };
    const maps = try buildMoveToRdpMapping(a, &plan, &phys);
    try testing.expectEqual(@as(usize, 3), maps.len);
    try testing.expectEqualStrings("DP-1", maps[0].from_output);
    try testing.expectEqualStrings("Virtual-RDP-2", maps[0].to_output);
    try testing.expectEqualStrings("HDMI-A-1", maps[1].from_output);
    try testing.expectEqualStrings("Virtual-RDP-1", maps[1].to_output);
    try testing.expectEqualStrings("DP-2", maps[2].from_output);
    try testing.expectEqualStrings("Virtual-RDP-1", maps[2].to_output);
}

test "kwin_bridge: JSON command formatters escape special chars and roundtrip cleanly" {
    const maps = [_]OutputMapping{
        .{ .from_output = "DP-1", .to_output = "Virtual-RDP-1" },
    };
    const mv = try formatMoveToOutputsJson(testing.allocator, &maps, "Virtual-RDP-1");
    defer testing.allocator.free(mv);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed_mv = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), mv, .{});
    try testing.expectEqualStrings("move_to_outputs", parsed_mv.object.get("op").?.string);
    try testing.expectEqualStrings("Virtual-RDP-1", parsed_mv.object.get("defaultTarget").?.string);

    const saved_items = [_]SavedWindow{.{
        .uuid = "{a\"b\\c\n\t\x01}",
        .output_name = "DP-1",
        .desktop_ids = &.{"d-1"},
        .minimized = true,
        .full_screen = false,
        .keep_above = true,
        .exclude_from_capture = true,
    }};
    const rest = try formatRestoreWindowsJson(testing.allocator, &.{ .items = &saved_items, .current_desktop_id = "d-1" });
    defer testing.allocator.free(rest);
    const parsed_rest = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), rest, .{});
    try testing.expectEqualStrings("{a\"b\\c\n\t\x01}", parsed_rest.object.get("items").?.array.items[0].object.get("uuid").?.string);

    const geom = try formatSetGeometryJson(testing.allocator, "{u}", -10, 20, 800, 600);
    defer testing.allocator.free(geom);
    const parsed_g = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), geom, .{});
    try testing.expectEqual(@as(i64, -10), parsed_g.object.get("x").?.integer);
    try testing.expectEqual(@as(i64, 800), parsed_g.object.get("width").?.integer);
}

test "kwin_bridge: injectCommandHeader handles normal, whitespace, empty, and malformed JSON" {
    const wrapped = try injectCommandHeader(testing.allocator, "  {\"op\":\"snapshot\"}  ", 7, 12);
    defer testing.allocator.free(wrapped);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), wrapped, .{});
    try testing.expectEqual(@as(i64, 7), parsed.object.get("id").?.integer);
    try testing.expectEqual(@as(i64, 12), parsed.object.get("seq").?.integer);
    try testing.expectEqualStrings("snapshot", parsed.object.get("op").?.string);

    const empty_hdr = try injectCommandHeader(testing.allocator, "{}", 3, 4);
    defer testing.allocator.free(empty_hdr);
    try testing.expectEqualStrings("{\"id\":3,\"seq\":4}", empty_hdr);
    try testing.expectError(error.BadJson, injectCommandHeader(testing.allocator, "not-obj", 1, 1));
    try testing.expectError(error.BadJson, injectCommandHeader(testing.allocator, "{", 1, 1));
}

test "kwin_bridge: script template rendering substitutes placeholders and rejects unsafe args" {
    const rendered = try renderScript(testing.allocator, ":1.42", "/org/omastation/KWinBridge");
    defer testing.allocator.free(rendered);

    try testing.expect(std.mem.indexOf(u8, rendered, "__BUS_NAME__") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "__OBJ_PATH__") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\":1.42\"") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\"/org/omastation/KWinBridge\"") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "devicePixelRatio") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "Qt.rect") == null);
    try testing.expect(std.mem.indexOf(u8, rendered, "excludeFromCapture") != null);

    try testing.expectError(error.InvalidTemplateArg, renderScript(testing.allocator, "bad\";alert(1);//", "/org/a"));
    try testing.expectError(error.InvalidTemplateArg, renderScript(testing.allocator, ":1.42", "no-leading-slash"));
    try testing.expectError(error.InvalidTemplateArg, renderScript(testing.allocator, "", "/org/a"));
}

const TestDaemon = struct {
    pid: c.pid_t,
    addr_buf: [256]u8 = undefined,
    addr_len: usize = 0,

    fn address(self: *const TestDaemon) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }

    fn start() !?TestDaemon {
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

        var d: TestDaemon = .{ .pid = pid };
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

    fn stop(self: *TestDaemon) void {
        if (self.pid > 0) {
            _ = c.kill(self.pid, c.SIGTERM);
            var status: c_int = 0;
            _ = c.waitpid(self.pid, &status, 0);
            self.pid = 0;
        }
    }
};

fn pumpPair(a: *dbus.Bus, b: *dbus.Bus, timeout_ms: i32) !void {
    var pfds = [2]c.struct_pollfd{
        .{ .fd = a.fd(), .events = a.events() | @as(i16, c.POLLIN), .revents = 0 },
        .{ .fd = b.fd(), .events = b.events() | @as(i16, c.POLLIN), .revents = 0 },
    };
    _ = c.poll(&pfds, 2, timeout_ms);
    _ = try a.process();
    _ = try b.process();
}

test "kwin_bridge: readFlexU64 reads u64, i64, u32, i32, f64, and decimal strings on D-Bus" {
    var daemon = (try TestDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    var srv = try dbus.Bus.openAddress(daemon.address());
    defer srv.deinit();
    var cli = try dbus.Bus.openAddress(daemon.address());
    defer cli.deinit();

    const State = struct {
        count: usize = 0,
        vals: [6]u64 = @splat(0),
        fn handle(msg: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, "org.omastation.FlexTest", "Send") > 0) {
                const v = readFlexU64(m) catch return -c.EINVAL;
                if (s.count < s.vals.len) {
                    s.vals[s.count] = v;
                    s.count += 1;
                }
                dbus.replyEmpty(m) catch return -c.EIO;
                return 1;
            }
            return 0;
        }
    };
    var st: State = .{};
    var slot = try srv.addObject("/FlexTest", State.handle, &st);
    defer slot.deinit();

    var dbuf: [64]u8 = undefined;
    const dest = try std.fmt.bufPrintSentinel(&dbuf, "{s}", .{try srv.uniqueName()}, 0);

    const args = [_]dbus.Arg{
        .{ .u64 = 101 },
        .{ .i64 = 202 },
        .{ .u32 = 303 },
        .{ .i32 = 404 },
        .{ .f64 = 505.0 },
        .{ .string = "606" },
    };
    const Done = struct {
        n: usize = 0,
        fn cb(_: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const d: *@This() = @ptrCast(@alignCast(ud.?));
            d.n += 1;
            return 1;
        }
    };
    var done: Done = .{};
    var slots: [args.len]dbus.Slot = @splat(.{});
    defer for (&slots) |*sl| sl.deinit();
    for (args, 0..) |a, i| {
        slots[i] = try cli.callAsync(dest, "/FlexTest", "org.omastation.FlexTest", "Send", &.{a}, Done.cb, &done, 2000);
    }

    var iter: u32 = 0;
    while (done.n < args.len and iter < 100) : (iter += 1) try pumpPair(&srv, &cli, 20);
    try testing.expectEqual(args.len, st.count);
    try testing.expectEqualSlices(u64, &.{ 101, 202, 303, 404, 505, 606 }, &st.vals);
}

test "kwin_bridge: live private dbus-daemon NextCommand parking, immediate reply, Notify & 15s keepalive" {
    var daemon = (try TestDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    var srv_bus = try dbus.Bus.openAddress(daemon.address());
    defer srv_bus.deinit();
    var js_bus = try dbus.Bus.openAddress(daemon.address());
    defer js_bus.deinit();

    const bridge = try Bridge.initWithOptions(testing.allocator, &srv_bus, .{ .load_script = false });
    defer bridge.deinit();

    var dest_buf: [64]u8 = undefined;
    const srv_dest = try std.fmt.bufPrintSentinel(&dest_buf, "{s}", .{try srv_bus.uniqueName()}, 0);

    const notify_json: [:0]const u8 =
        "{\"screens\":[{\"name\":\"Virtual-RDP-1\",\"x\":0,\"y\":0,\"width\":1280,\"height\":720,\"scale\":1.5,\"maxX\":0,\"maxY\":0,\"maxW\":1280,\"maxH\":680}]," ++
        "\"windows\":[{\"uuid\":\"{01020304-0506-0708-090a-0b0c0d0e0f10}\",\"caption\":\"Editor\",\"resourceClass\":\"kate\",\"resourceName\":\"kate\",\"pid\":77,\"x\":10,\"y\":20,\"width\":600,\"height\":400,\"outputName\":\"Virtual-RDP-1\",\"desktopIds\":[\"d1\"],\"minimized\":false,\"maximized\":false,\"fullScreen\":false,\"keepAbove\":false,\"floating\":true,\"xwayland\":false,\"excludeFromCapture\":false,\"normalWindow\":true,\"skipTaskbar\":false,\"stackIndex\":0}]," ++
        "\"activeUuid\":\"{01020304-0506-0708-090a-0b0c0d0e0f10}\",\"currentDesktopId\":\"d1\"}";

    const EmptyCb = struct {
        done: bool = false,
        fn cb(_: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            s.done = true;
            return 1;
        }
    };
    var notify_cb: EmptyCb = .{};
    var notify_slot = try js_bus.callAsync(srv_dest, default_object_path, bridge_interface, "Notify", &.{.{ .string = notify_json }}, EmptyCb.cb, &notify_cb, 2000);
    defer notify_slot.deinit();

    var iter: u32 = 0;
    while (!notify_cb.done and iter < 50) : (iter += 1) {
        bridge.tick(nowMs());
        try pumpPair(&srv_bus, &js_bus, 20);
    }
    try testing.expect(notify_cb.done);
    try testing.expectEqual(@as(u64, 1), bridge.currentGeneration());
    try testing.expectEqual(@as(usize, 1), bridge.currentSnapshot().windows.len);
    try testing.expectEqualStrings("Editor", bridge.currentSnapshot().windows[0].caption);

    const CmdWait = struct {
        got: bool = false,
        buf: [512]u8 = undefined,
        len: usize = 0,
        fn cb(msg: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            const txt = dbus.readBasicString(msg.?) catch return 0;
            s.len = @min(txt.len, s.buf.len);
            @memcpy(s.buf[0..s.len], txt[0..s.len]);
            s.got = true;
            return 1;
        }
    };
    var wait1: CmdWait = .{};
    var next_slot1 = try js_bus.callAsync(srv_dest, default_object_path, bridge_interface, "NextCommand", &.{.{ .f64 = 0.0 }}, CmdWait.cb, &wait1, 5000);
    defer next_slot1.deinit();

    iter = 0;
    while (bridge.parked_call == null and iter < 50) : (iter += 1) try pumpPair(&srv_bus, &js_bus, 20);
    try testing.expect(bridge.parked_call != null);
    try testing.expect(!wait1.got);

    bridge.tick(bridge.parked_since_ms + heartbeat_interval_ms - 1);
    try testing.expect(bridge.parked_call != null);
    bridge.tick(bridge.parked_since_ms + heartbeat_interval_ms);
    try testing.expect(bridge.parked_call == null);

    iter = 0;
    while (!wait1.got and iter < 50) : (iter += 1) try pumpPair(&srv_bus, &js_bus, 20);
    try testing.expect(wait1.got);
    try testing.expect(std.mem.indexOf(u8, wait1.buf[0..wait1.len], "\"op\":\"noop\"") != null);

    var wait2: CmdWait = .{};
    var next_slot2 = try js_bus.callAsync(srv_dest, default_object_path, bridge_interface, "NextCommand", &.{.{ .u64 = 1 }}, CmdWait.cb, &wait2, 5000);
    defer next_slot2.deinit();

    iter = 0;
    while (bridge.parked_call == null and iter < 50) : (iter += 1) try pumpPair(&srv_bus, &js_bus, 20);
    try testing.expect(bridge.parked_call != null);

    const Responder = struct {
        bus: *dbus.Bus,
        dest: [:0]const u8,
        wait: *CmdWait,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(r: *@This()) void {
            var k: u32 = 0;
            while (!r.wait.got and k < 200) : (k += 1) {
                var pfd = c.struct_pollfd{ .fd = r.bus.fd(), .events = r.bus.events() | @as(i16, c.POLLIN), .revents = 0 };
                _ = c.poll(&pfd, 1, 20);
                _ = r.bus.process() catch break;
            }
            if (r.wait.got) {
                var a = std.heap.ArenaAllocator.init(testing.allocator);
                defer a.deinit();
                const val = std.json.parseFromSliceLeaky(std.json.Value, a.allocator(), r.wait.buf[0..r.wait.len], .{}) catch return;
                const cmd_id: i32 = @intCast(val.object.get("id").?.integer);
                r.bus.callVoid(r.dest, default_object_path, bridge_interface, "CommandReply", &.{ .{ .i32 = cmd_id }, .{ .string = "{\"ok\":true}" } }, 2000) catch {};
            }
            r.done.store(true, .release);
        }
    };
    var resp: Responder = .{ .bus = &js_bus, .dest = srv_dest, .wait = &wait2 };
    const th = try std.Thread.spawn(.{}, Responder.run, .{&resp});
    defer th.join();

    const reply = (try bridge.sendCommand("{\"op\":\"close\",\"uuid\":\"{01020304-0506-0708-090a-0b0c0d0e0f10}\"}", 3000)).?;
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"ok\":true}", reply);
    try testing.expect(std.mem.indexOf(u8, wait2.buf[0..wait2.len], "\"op\":\"close\"") != null);
}

test "kwin_bridge: live private dbus-daemon full lifecycle (init, 0600 script, window_fit.runWith, actions, placement, deinit)" {
    var daemon = (try TestDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    var rt_buf: [128]u8 = undefined;
    const rt_dir = try std.fmt.bufPrint(&rt_buf, "/tmp/omastation-kb-test-{d}", .{c.getpid()});
    const rt_z = try testing.allocator.dupeSentinel(u8, rt_dir, 0);
    defer testing.allocator.free(rt_z);
    _ = c.mkdir(rt_z.ptr, 0o700);
    defer {
        const sub = std.fmt.allocPrintSentinel(testing.allocator, "{s}/omastation", .{rt_dir}, 0) catch null;
        if (sub) |s| {
            _ = c.rmdir(s.ptr);
            testing.allocator.free(s);
        }
        _ = c.rmdir(rt_z.ptr);
    }

    const win_uuid = "{deadbeef-1234-5678-9abc-def012345678}";
    const win_id = windowIdFromUuid(win_uuid);

    const MockKWin = struct {
        addr: []const u8,
        ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        dest_buf: [64]u8 = undefined,
        dest_len: usize = 0,
        unload_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        load_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        start_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        stop_received: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        file_mode: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        bridge_dest_buf: [64]u8 = undefined,
        bridge_dest_len: usize = 0,
        ops_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        last_geom_x: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),
        last_geom_w: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1),
        got_move_to_outputs: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        got_restore_windows: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        got_exclude_capture: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        snap_mode: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        started_script: bool = false,
        next_slot: dbus.Slot = .{},

        fn handleScripting(msg: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, kwin_scripting_iface.ptr, "unloadScript") > 0) {
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                _ = st.unload_count.fetchAdd(1, .acq_rel);
                dbus.replyArgs(m, &.{.{ .bool = true }}) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, kwin_scripting_iface.ptr, "loadScript") > 0) {
                const path = dbus.readBasicString(m) catch return -c.EINVAL;
                _ = dbus.readBasicString(m) catch return -c.EINVAL;
                var pbuf: [256]u8 = undefined;
                if (std.fmt.bufPrintSentinel(&pbuf, "{s}", .{path}, 0)) |pz| {
                    var sb: c.struct_stat = undefined;
                    if (c.stat(pz.ptr, &sb) == 0) {
                        st.file_mode.store(@intCast(sb.st_mode & 0o777), .release);
                    }
                } else |_| {}
                if (c.sd_bus_message_get_sender(m)) |sender| {
                    const s = std.mem.span(sender);
                    st.bridge_dest_len = @min(s.len, st.bridge_dest_buf.len);
                    @memcpy(st.bridge_dest_buf[0..st.bridge_dest_len], s[0..st.bridge_dest_len]);
                }
                _ = st.load_count.fetchAdd(1, .acq_rel);
                dbus.replyArgs(m, &.{.{ .i32 = 42 }}) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, kwin_scripting_iface.ptr, "start") > 0) {
                _ = st.start_count.fetchAdd(1, .acq_rel);
                st.started_script = true;
                dbus.replyEmpty(m) catch return -c.EIO;
                return 1;
            }
            return 0;
        }

        fn armNext(st: *@This(), bus: *dbus.Bus, seq: u64) void {
            st.next_slot.deinit();
            var dbuf: [65]u8 = undefined;
            const dest = std.fmt.bufPrintSentinel(&dbuf, "{s}", .{st.bridge_dest_buf[0..st.bridge_dest_len]}, 0) catch return;
            st.next_slot = bus.callAsync(dest, default_object_path, bridge_interface, "NextCommand", &.{.{ .u64 = seq }}, onNextCmd, st, 5000) catch return;
        }

        fn onNextCmd(msg: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            const m = msg orelse return 0;
            const txt = dbus.readBasicString(m) catch return 0;
            var a = std.heap.ArenaAllocator.init(testing.allocator);
            defer a.deinit();
            const val = std.json.parseFromSliceLeaky(std.json.Value, a.allocator(), txt, .{}) catch return 1;
            const op = val.object.get("op").?.string;
            if (std.mem.eql(u8, op, "stop")) {
                st.stop_received.store(true, .release);
                return 1;
            }
            const id: u64 = if (val.object.get("id")) |v| @intCast(v.integer) else 0;
            const seq: u64 = if (val.object.get("seq")) |v| @intCast(v.integer) else 0;
            var reply_txt: [:0]const u8 = "{\"ok\":true}";

            if (std.mem.eql(u8, op, "snapshot")) {
                if (st.snap_mode.load(.acquire) == 0) {
                    reply_txt =
                        "{\"screens\":[{\"name\":\"DP-1\",\"x\":0,\"y\":0,\"width\":1920,\"height\":1080,\"scale\":1.0,\"maxX\":0,\"maxY\":0,\"maxW\":1920,\"maxH\":1080}]," ++
                        "\"windows\":[{\"uuid\":\"" ++ win_uuid ++ "\",\"caption\":\"App\",\"resourceClass\":\"app\",\"resourceName\":\"app\",\"pid\":100,\"x\":200,\"y\":100,\"width\":1000,\"height\":800,\"outputName\":\"DP-1\",\"desktopIds\":[\"d1\"],\"minimized\":false,\"maximized\":false,\"fullScreen\":false,\"keepAbove\":false,\"floating\":true,\"xwayland\":false,\"excludeFromCapture\":false,\"normalWindow\":true,\"skipTaskbar\":false,\"stackIndex\":0}]," ++
                        "\"activeUuid\":\"" ++ win_uuid ++ "\",\"currentDesktopId\":\"d1\"}";
                } else {
                    reply_txt =
                        "{\"screens\":[{\"name\":\"Virtual-RDP-1\",\"x\":0,\"y\":0,\"width\":800,\"height\":600,\"scale\":1.0,\"maxX\":0,\"maxY\":32,\"maxW\":800,\"maxH\":568}]," ++
                        "\"windows\":[{\"uuid\":\"" ++ win_uuid ++ "\",\"caption\":\"App\",\"resourceClass\":\"app\",\"resourceName\":\"app\",\"pid\":100,\"x\":100,\"y\":50,\"width\":1000,\"height\":800,\"outputName\":\"Virtual-RDP-1\",\"desktopIds\":[\"d1\"],\"minimized\":false,\"maximized\":false,\"fullScreen\":false,\"keepAbove\":false,\"floating\":true,\"xwayland\":false,\"excludeFromCapture\":false,\"normalWindow\":true,\"skipTaskbar\":false,\"stackIndex\":0}]," ++
                        "\"activeUuid\":\"" ++ win_uuid ++ "\",\"currentDesktopId\":\"d1\"}";
                }
            } else {
                _ = st.ops_count.fetchAdd(1, .acq_rel);
                if (std.mem.eql(u8, op, "set_geometry")) {
                    st.last_geom_x.store(@intCast(val.object.get("x").?.integer), .release);
                    st.last_geom_w.store(@intCast(val.object.get("width").?.integer), .release);
                } else if (std.mem.eql(u8, op, "move_to_outputs")) {
                    st.got_move_to_outputs.store(true, .release);
                } else if (std.mem.eql(u8, op, "restore_windows")) {
                    st.got_restore_windows.store(true, .release);
                } else if (std.mem.eql(u8, op, "set_exclude_capture")) {
                    st.got_exclude_capture.store(val.object.get("exclude").?.bool, .release);
                }
            }

            if (id > 0) {
                const raw_bus = c.sd_bus_message_get_bus(m);
                var tmp_bus: dbus.Bus = .{ .raw = raw_bus };
                var dbuf: [65]u8 = undefined;
                const dest = std.fmt.bufPrintSentinel(&dbuf, "{s}", .{st.bridge_dest_buf[0..st.bridge_dest_len]}, 0) catch return 1;
                sendFireAndForget(raw_bus.?, dest, default_object_path, bridge_interface, "CommandReply", id, reply_txt);
                st.armNext(&tmp_bus, seq);
            }
            return 1;
        }

        fn sendFireAndForget(bus: *c.sd_bus, dest: [:0]const u8, path: [:0]const u8, iface: [:0]const u8, member: [:0]const u8, id: u64, payload: [:0]const u8) void {
            var m: ?*c.sd_bus_message = null;
            if (c.sd_bus_message_new_method_call(bus, &m, dest.ptr, path.ptr, iface.ptr, member.ptr) < 0 or m == null) return;
            defer _ = c.sd_bus_message_unref(m);
            _ = c.sd_bus_message_append_basic(m, 't', @ptrCast(&id));
            _ = c.sd_bus_message_append_basic(m, 's', payload.ptr);
            _ = c.sd_bus_send(bus, m, null);
            _ = c.sd_bus_flush(bus);
        }

        fn run(st: *@This()) void {
            var bus = dbus.Bus.openAddress(st.addr) catch return;
            defer {
                st.next_slot.deinit();
                bus.deinit();
            }
            const u = bus.uniqueName() catch return;
            st.dest_len = @min(u.len, st.dest_buf.len);
            @memcpy(st.dest_buf[0..st.dest_len], u[0..st.dest_len]);

            var slot = bus.addObject(kwin_scripting_path, handleScripting, st) catch return;
            defer slot.deinit();
            st.ready.store(true, .release);

            var armed = false;
            while (!st.stop.load(.acquire)) {
                if (st.started_script and !armed) {
                    armed = true;
                    st.armNext(&bus, 0);
                }
                var pfd = c.struct_pollfd{ .fd = bus.fd(), .events = bus.events() | @as(i16, c.POLLIN), .revents = 0 };
                _ = c.poll(&pfd, 1, 15);
                _ = bus.process() catch break;
            }
        }
    };

    var mock: MockKWin = .{ .addr = daemon.address() };
    const thread = try std.Thread.spawn(.{}, MockKWin.run, .{&mock});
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

    var kwin_dest_buf: [65]u8 = undefined;
    const kwin_dest = try std.fmt.bufPrintSentinel(&kwin_dest_buf, "{s}", .{mock.dest_buf[0..mock.dest_len]}, 0);

    var client_bus = try dbus.Bus.openAddress(daemon.address());
    defer client_bus.deinit();

    const bridge = try Bridge.initWithOptions(testing.allocator, &client_bus, .{
        .runtime_dir = rt_dir,
        .kwin_service = kwin_dest,
        .load_script = true,
    });
    const saved_script_path = try testing.allocator.dupeSentinel(u8, bridge.script_path.?, 0);
    defer testing.allocator.free(saved_script_path);

    try testing.expectEqual(@as(u32, 1), mock.unload_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), mock.load_count.load(.acquire));
    try testing.expectEqual(@as(u32, 1), mock.start_count.load(.acquire));
    try testing.expectEqual(@as(u32, 0o600), mock.file_mode.load(.acquire));

    try bridge.capturePlacement(testing.allocator);
    try testing.expect(bridge.savedPlacement() != null);
    try testing.expectEqual(@as(usize, 1), bridge.savedPlacement().?.items.len);
    try testing.expectEqualStrings("DP-1", bridge.savedPlacement().?.items[0].output_name);

    var plan: multimon.SessionPlan = .{ .count = 1 };
    plan.monitors[0] = .{ .left = 0, .top = 0, .right = 799, .bottom = 599, .primary = true };
    plan.outputs[0] = .{ .monitor = 0, .width = 800, .height = 600, .scale_k = 120, .x = 0, .y = 0, .origin_x = 0, .origin_y = 0 };
    plan.outputs[0].name_len = @intCast((try multimon.outputName(&plan.outputs[0].name_buf, 0)).len);
    const phys = [_]types.MonitorState{
        .{ .name = "DP-1", .width = 1920, .height = 1080, .refresh = 60, .x = 0, .y = 0, .scale = 1, .transform = 0, .disabled = false, .workspace = "" },
    };
    try bridge.moveWindowsToRdp(&plan, &phys);
    try testing.expect(mock.got_move_to_outputs.load(.acquire));

    var mem: window_fit.Memory = .{};
    try testing.expectError(error.NotSettled, window_fit.runWith(bridge.fitAdapter(), testing.allocator, &plan, &mem, .size));
    mock.snap_mode.store(1, .release);
    try window_fit.runWith(bridge.fitAdapter(), testing.allocator, &plan, &mem, .size);
    try testing.expectEqual(@as(i32, 0), mock.last_geom_x.load(.acquire));
    try testing.expectEqual(@as(i32, 800), mock.last_geom_w.load(.acquire));

    try bridge.activateWindow(win_id.address);
    try bridge.minimizeWindow(win_id.address);
    try bridge.unminimizeWindow(win_id.address);
    try bridge.maximizeWindow(win_id.address);
    try bridge.restoreWindow(win_id.address);
    try bridge.setFullscreen(win_id.address, true);
    try bridge.setKeepAbove(win_id.address, true);
    try bridge.setExcludeFromCapture(win_id.address, true);
    try testing.expect(mock.got_exclude_capture.load(.acquire));
    try bridge.closeWindow(win_id.address);
    try testing.expectError(error.WindowNotFound, bridge.closeWindow(0x9999_9999));

    try bridge.restorePlacement();
    try testing.expect(mock.got_restore_windows.load(.acquire));

    spins = 0;
    while (bridge.parked_call == null and spins < 100) : (spins += 1) {
        _ = try client_bus.process();
        var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    bridge.deinit();

    try testing.expectEqual(@as(u32, 2), mock.unload_count.load(.acquire));
    spins = 0;
    while (!mock.stop_received.load(.acquire) and spins < 100) : (spins += 1) {
        var ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expect(mock.stop_received.load(.acquire));
    try testing.expect(c.access(saved_script_path.ptr, c.F_OK) != 0);
}

test "kwin_bridge: Notify reply is held for notify_coalesce_ms and released in tick() or deinit()" {
    var daemon = (try TestDaemon.start()) orelse return error.SkipZigTest;
    defer daemon.stop();

    var srv_bus = try dbus.Bus.openAddress(daemon.address());
    defer srv_bus.deinit();
    var cli_bus = try dbus.Bus.openAddress(daemon.address());
    defer cli_bus.deinit();

    const bridge = try Bridge.initWithOptions(testing.allocator, &srv_bus, .{
        .runtime_dir = "/tmp",
        .load_script = false,
    });
    defer bridge.deinit();
    bridge.setNotifyCoalesceMs(80);
    const dest = try srv_bus.uniqueName();

    var slot: dbus.Slot = .{};
    defer slot.deinit();
    const ReplyState = struct {
        replied: bool = false,
        fn cb(_: ?*c.sd_bus_message, ud: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(ud.?));
            st.replied = true;
            return 1;
        }
    };
    var st: ReplyState = .{};
    const payload: [:0]const u8 = "{\"screens\":[],\"windows\":[],\"activeUuid\":\"\",\"currentDesktopId\":\"\"}";
    var raw_slot: ?*c.sd_bus_slot = null;
    const rc = c.sd_bus_call_method_async(
        cli_bus.raw.?,
        &raw_slot,
        dest.ptr,
        bridge.object_path.ptr,
        bridge_interface.ptr,
        "Notify",
        ReplyState.cb,
        &st,
        "s",
        payload.ptr,
    );
    try testing.expect(rc >= 0);
    slot.raw = raw_slot;
    _ = try cli_bus.process();

    var spins: u32 = 0;
    while (bridge.generation == 0 and spins < 100) : (spins += 1) {
        var pf = c.struct_pollfd{ .fd = srv_bus.fd(), .events = srv_bus.events(), .revents = 0 };
        _ = c.poll(&pf, 1, 20);
        bridge.tick(bridge.pending_notify_due_ms - 50);
    }
    try testing.expectEqual(@as(u64, 1), bridge.generation);
    try testing.expect(bridge.pending_notify != null);
    _ = try cli_bus.process();
    try testing.expect(!st.replied);

    bridge.tick(bridge.pending_notify_due_ms - 1);
    try testing.expect(bridge.pending_notify != null);
    bridge.tick(bridge.pending_notify_due_ms);
    try testing.expect(bridge.pending_notify == null);

    spins = 0;
    while (!st.replied and spins < 100) : (spins += 1) {
        var pf = c.struct_pollfd{ .fd = cli_bus.fd(), .events = cli_bus.events(), .revents = 0 };
        _ = c.poll(&pf, 1, 20);
        _ = try cli_bus.process();
    }
    try testing.expect(st.replied);

    bridge.setNotifyCoalesceMs(Bridge.remoteapp_notify_coalesce_ms);
    try testing.expectEqual(Bridge.remoteapp_notify_coalesce_ms, bridge.notify_coalesce_ms);
}
