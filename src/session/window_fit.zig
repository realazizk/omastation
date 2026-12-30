//! Floating windows on the RDP outputs after the outputs change (size, scale, layout): one that
//! no longer fits its monitor's work area is shrunk, then moved inside it. Nothing is enlarged,
//! except a window this shrank, back towards its earlier geometry while nobody has touched it.
//! Tiled, fullscreen, maximized, hidden and special-workspace windows are left to Hyprland, and
//! windows on physical monitors are never changed.

const std = @import("std");
const types = @import("types.zig");
const hypr = @import("hypr.zig");
const multimon = @import("multimon.zig");

const log = std.log.scoped(.window_fit);

/// Global logical coordinates, as `j/clients` and `j/monitors` report them.
pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn of(c: types.ClientState) Rect {
        return .{ .x = c.x, .y = c.y, .w = c.width, .h = c.height };
    }

    fn offset(r: Rect, dx: i32, dy: i32) Rect {
        return .{ .x = r.x +| dx, .y = r.y +| dy, .w = r.w, .h = r.h };
    }

    fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }

    /// Hyprland rounds geometry at fractional scales: a pixel or two is not a user's move.
    fn near(a: Rect, b: Rect) bool {
        const slack = 2;
        return @abs(@as(i64, a.x) - b.x) <= slack and @abs(@as(i64, a.y) - b.y) <= slack and
            @abs(@as(i64, a.w) - b.w) <= slack and @abs(@as(i64, a.h) - b.h) <= slack;
    }

    fn area(r: Rect) i64 {
        return @as(i64, @max(r.w, 0)) * @max(r.h, 0);
    }

    fn overlap(a: Rect, b: Rect) i64 {
        const w = @min(@as(i64, a.x) + a.w, @as(i64, b.x) + b.w) - @max(a.x, b.x);
        const h = @min(@as(i64, a.y) + a.h, @as(i64, b.y) + b.h) - @max(a.y, b.y);
        return if (w > 0 and h > 0) w * h else 0;
    }
};

/// The monitor less its layer-shell exclusive zones (bars, docks). Hyprland reports the mode in
/// pixels and everything else in logical pixels.
pub fn workArea(m: types.MonitorState) ?Rect {
    if (m.disabled or !std.math.isFinite(m.scale) or m.scale <= 0) return null;
    const turned = m.transform % 2 == 1;
    const w = @floor(@as(f64, @floatFromInt(if (turned) m.height else m.width)) / m.scale);
    const h = @floor(@as(f64, @floatFromInt(if (turned) m.width else m.height)) / m.scale);
    if (!(w >= 1 and h >= 1 and w <= std.math.maxInt(i32) and h <= std.math.maxInt(i32))) return null;
    const left: i64 = @max(0, m.reserved[0]);
    const top: i64 = @max(0, m.reserved[1]);
    const aw = @as(i64, @intFromFloat(w)) - left - @max(0, m.reserved[2]);
    const ah = @as(i64, @intFromFloat(h)) - top - @max(0, m.reserved[3]);
    if (aw <= 0 or ah <= 0) return null;
    return .{ .x = m.x +| @as(i32, @intCast(left)), .y = m.y +| @as(i32, @intCast(top)), .w = @intCast(aw), .h = @intCast(ah) };
}

/// `r` moved inside `area`, shrunk first if `shrink`. Still too big, it keeps its top-left in.
fn fitInto(r: Rect, area: Rect, shrink: bool) Rect {
    const w = if (shrink) @min(r.w, area.w) else r.w;
    const h = if (shrink) @min(r.h, area.h) else r.h;
    return .{ .x = clampStart(r.x, area.x, area.w, w), .y = clampStart(r.y, area.y, area.h, h), .w = w, .h = h };
}

fn clampStart(at: i32, lo: i32, room: i32, size: i32) i32 {
    const hi = @max(@as(i64, lo), @as(i64, lo) + room - size);
    return @intCast(std.math.clamp(@as(i64, at), lo, hi));
}

/// What this may change: mapped, shown, floating, neither fullscreen nor maximized, on a normal workspace.
fn movable(c: types.ClientState) bool {
    return c.mapped and !c.hidden and c.floating and c.fullscreen == 0 and c.width > 0 and c.height > 0 and
        !std.mem.startsWith(u8, c.workspace, "special:");
}

/// An enabled RDP output: physical monitors are never touched.
fn remoteMonitor(monitors: []const types.MonitorState, id: i64) ?types.MonitorState {
    for (monitors) |m| {
        if (m.id == id) return if (types.isRdpOutput(m.name) and !m.disabled) m else null;
    }
    return null;
}

/// Inside the RDP outputs' work areas taken together: a window spanning two monitors is left there.
fn covered(r: Rect, monitors: []const types.MonitorState) bool {
    var inside: i64 = 0;
    for (monitors) |m| {
        if (!types.isRdpOutput(m.name)) continue;
        inside += r.overlap(workArea(m) orelse continue);
    }
    return inside == r.area();
}

pub const Pass = enum {
    /// Shrink what does not fit; grow what this shrank back towards its earlier size.
    size,
    /// Move inside with the size the app settled on: it may enforce a minimum, then re-center.
    place,
};

/// Windows this changed: their geometry before (`home`) and what this left (`left`), relative to
/// their monitor. A window found elsewhere was moved by someone else and is forgotten.
pub const Memory = struct {
    pub const capacity = 64;

    entries: [capacity]Entry = undefined,
    len: usize = 0,

    pub const Entry = struct {
        address: u64,
        stable_id: u64,
        /// Hyprland's monitor id: an output removed and created again is another monitor.
        monitor: i64,
        home: Rect,
        left: Rect,
    };

    pub fn clear(mem: *Memory) void {
        mem.len = 0;
    }

    fn find(mem: *Memory, c: types.ClientState) ?*Entry {
        for (mem.entries[0..mem.len]) |*e| {
            if (e.address == c.address and e.stable_id == c.stable_id) return e;
        }
        return null;
    }

    fn drop(mem: *Memory, e: *Entry) void {
        mem.len -= 1;
        e.* = mem.entries[mem.len];
    }

    /// Full, the window is still fitted; it just never grows back.
    fn add(mem: *Memory, e: Entry) void {
        if (mem.len == capacity) return;
        mem.entries[mem.len] = e;
        mem.len += 1;
    }

    /// Closed windows go (an address may be reused, the stable id tells).
    fn prune(mem: *Memory, clients: []const types.ClientState) void {
        var i: usize = 0;
        while (i < mem.len) {
            const e = &mem.entries[i];
            const open = for (clients) |c| {
                if (c.address == e.address and c.stable_id == e.stable_id) break true;
            } else false;
            if (open) i += 1 else mem.drop(e);
        }
    }
};

pub const Change = struct {
    address: u64,
    to: Rect,
    resize: bool,
};

/// One pass over the floating windows on RDP outputs; `mem` follows what it changes.
pub fn changes(arena: std.mem.Allocator, monitors: []const types.MonitorState, clients: []const types.ClientState, mem: *Memory, pass: Pass) error{OutOfMemory}![]Change {
    mem.prune(clients);
    var out: std.ArrayList(Change) = .empty;
    for (clients) |c| {
        const m = remoteMonitor(monitors, c.monitor) orelse continue;
        const area = workArea(m) orelse continue;
        const cur = Rect.of(c);
        var entry = mem.find(c);
        if (entry) |e| {
            // The place pass follows this pass's own resize, which the app may have overruled.
            const touched = pass == .size and !cur.offset(-m.x, -m.y).near(e.left);
            if (!movable(c) or e.monitor != m.id or touched) {
                mem.drop(e);
                entry = null;
            }
        }
        if (!movable(c)) continue;
        if (entry == null and covered(cur, monitors)) continue;
        const to = switch (pass) {
            .size => if (entry) |e| fitInto(e.home.offset(m.x, m.y), area, true) else fitInto(cur, area, true),
            .place => fitInto(cur, area, false),
        };
        if (entry) |e| {
            if (pass == .size and to.eql(e.home.offset(m.x, m.y))) mem.drop(e) else e.left = to.offset(-m.x, -m.y);
        } else if (!to.eql(cur)) {
            mem.add(.{ .address = c.address, .stable_id = c.stable_id, .monitor = m.id, .home = cur.offset(-m.x, -m.y), .left = to.offset(-m.x, -m.y) });
        }
        if (to.eql(cur)) continue;
        try out.append(arena, .{ .address = c.address, .to = to, .resize = to.w != cur.w or to.h != cur.h });
    }
    return out.toOwnedSlice(arena);
}

pub fn settled(session: *const multimon.SessionPlan, monitors: []const types.MonitorState) bool {
    for (session.outputs[0..session.count]) |*o| {
        const m = for (monitors) |m| {
            if (std.mem.eql(u8, m.name, o.name())) break m;
        } else return false;
        const scale = @as(f64, @floatFromInt(o.scale_k)) / 120.0;
        if (m.disabled or m.width != o.width or m.height != o.height or m.x != o.x or m.y != o.y or
            @abs(m.scale - scale) > 0.001) return false;
    }
    return true;
}

pub fn runWith(ctx: anytype, gpa: std.mem.Allocator, session: *const multimon.SessionPlan, mem: *Memory, pass: Pass) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const monitors = try ctx.monitors(a);
    if (!settled(session, monitors)) return error.NotSettled;
    const list = try changes(a, monitors, try ctx.clients(a), mem, pass);
    var done: usize = 0;
    for (list) |ch| {
        // A window may close meanwhile: the others still go.
        ctx.apply(gpa, ch) catch |err| {
            log.warn("window 0x{x} not fitted: {t}", .{ ch.address, err });
            continue;
        };
        done += 1;
    }
    if (done != 0) log.info("{t} pass: {d} floating window(s) fitted to the RDP work area", .{ pass, done });
}

const HyprRunner = struct {
    ipc: *const hypr.Ipc,

    fn monitors(r: HyprRunner, a: std.mem.Allocator) hypr.Error![]types.MonitorState {
        return hypr.monitors(r.ipc, a);
    }

    fn clients(r: HyprRunner, a: std.mem.Allocator) hypr.Error![]types.ClientState {
        return hypr.clients(r.ipc, a);
    }

    fn apply(r: HyprRunner, gpa: std.mem.Allocator, ch: Change) (hypr.Error || error{NoSpaceLeft})!void {
        var buf: [256]u8 = undefined;
        if (ch.resize) try r.ipc.command(gpa, try hypr.formatResizeWindowPixel(&buf, ch.address, ch.to.w, ch.to.h));
        try r.ipc.command(gpa, try hypr.formatMoveWindowPixel(&buf, ch.address, ch.to.x, ch.to.y));
    }
};

pub fn run(ipc: *const hypr.Ipc, gpa: std.mem.Allocator, session: *const multimon.SessionPlan, mem: *Memory, pass: Pass) (hypr.Error || error{NotSettled})!void {
    return runWith(HyprRunner{ .ipc = ipc }, gpa, session, mem, pass);
}

/// When to fit: each display change starts over, so a live resize fits once, after the last step.
pub const Schedule = struct {
    /// Debounce, and time for bars to take their exclusive zones on a new output.
    pub const settle_ms = 250;
    pub const retry_ms = 100;
    /// Hyprland never applying the planned mode leaves the windows as they are.
    pub const give_up_ms = 3000;

    due_ms: ?i64 = null,
    give_up_at_ms: i64 = 0,
    pass: Pass = .size,

    pub fn request(s: *Schedule, now: i64) void {
        s.* = .{ .due_ms = now + settle_ms, .give_up_at_ms = now + settle_ms + give_up_ms };
    }

    pub fn cancel(s: *Schedule) void {
        s.due_ms = null;
    }

    pub fn due(s: *const Schedule, now: i64) ?Pass {
        const at = s.due_ms orelse return null;
        return if (now >= at) s.pass else null;
    }

    /// The pass ran: the size pass is followed by the place pass.
    pub fn ran(s: *Schedule, now: i64) void {
        if (s.pass == .size) {
            s.pass = .place;
            s.due_ms = now + settle_ms;
        } else s.due_ms = null;
    }

    /// The outputs were not settled yet. False: given up.
    pub fn notSettled(s: *Schedule, now: i64) bool {
        if (now >= s.give_up_at_ms) {
            s.due_ms = null;
            return false;
        }
        s.due_ms = now + retry_ms;
        return true;
    }
};

const testing = std.testing;

fn rdp(id: i64, name: []const u8, x: i32, w: u32, h: u32, scale: f64) types.MonitorState {
    return .{ .id = id, .name = name, .width = w, .height = h, .refresh = 60, .x = x, .y = 0, .scale = scale, .transform = 0, .disabled = false, .workspace = "1" };
}

fn float(address: u64, monitor: i64, r: Rect) types.ClientState {
    return .{ .address = address, .stable_id = address + 100, .floating = true, .monitor = monitor, .workspace = "1", .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

fn onlyChange(arena: std.mem.Allocator, monitors: []const types.MonitorState, clients: []const types.ClientState, mem: *Memory, pass: Pass) !?Change {
    const list = try changes(arena, monitors, clients, mem, pass);
    try testing.expect(list.len <= 1);
    return if (list.len == 1) list[0] else null;
}

test "work area: fractional scale, rotation, bars and docks; none for a degenerate monitor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ms = try hypr.parseMonitors(arena.allocator(),
        \\[{"id":3,"name":"RDP-1","width":1280,"height":2560,"refreshRate":60,"x":-1024,"y":-20,
        \\  "scale":1.25,"reserved":[10,32,14,48]}]
    );
    var m = ms[0];
    try testing.expectEqualDeep(Rect{ .x = -1014, .y = 12, .w = 1000, .h = 1968 }, workArea(m).?);
    m.transform = 1; // 90 degrees: the mode's width is the height on screen
    try testing.expectEqualDeep(Rect{ .x = -1014, .y = 12, .w = 2024, .h = 944 }, workArea(m).?);
    m.reserved[0] = 3000; // a dock wider than the monitor
    try testing.expect(workArea(m) == null);
    m.reserved[0] = -5; // nonsense reads as none
    try testing.expectEqual(@as(i32, -1024), workArea(m).?.x);
    m.scale = 0;
    try testing.expect(workArea(m) == null);
    m.scale = std.math.nan(f64);
    try testing.expect(workArea(m) == null);
    m.scale = 1;
    m.disabled = true;
    try testing.expect(workArea(m) == null);
}

test "2K to portrait: off-screen windows come back, oversized ones shrink only where they overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var portrait = rdp(1, "RDP-1", 1920, 656, 1280, 1);
    portrait.reserved = .{ 0, 32, 0, 0 };
    const ms = [_]types.MonitorState{portrait};
    var mem: Memory = .{};
    // Right of the output, as it was on the 2560-wide one.
    var ch = (try onlyChange(a, &ms, &.{float(1, 1, .{ .x = 3900, .y = 900, .w = 600, .h = 500 })}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 1976, .y = 780, .w = 600, .h = 500 }, ch.to);
    try testing.expect(!ch.resize);
    // Too wide and too tall: the whole work area.
    ch = (try onlyChange(a, &ms, &.{float(2, 1, .{ .x = 2000, .y = 100, .w = 1600, .h = 1500 })}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 1920, .y = 32, .w = 656, .h = 1248 }, ch.to);
    try testing.expect(ch.resize);
    // Too wide only: the height stays, and so does y.
    ch = (try onlyChange(a, &ms, &.{float(3, 1, .{ .x = 2000, .y = 100, .w = 1600, .h = 400 })}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 1920, .y = 100, .w = 656, .h = 400 }, ch.to);
    // Under the bar: moved below it.
    ch = (try onlyChange(a, &ms, &.{float(4, 1, .{ .x = 1950, .y = 0, .w = 300, .h = 300 })}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 1950, .y = 32, .w = 300, .h = 300 }, ch.to);
}

test "a float left beside the output, a desk monitor's width aside, comes back in at the near edge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bar = rdp(1, "RDP-1", 2400, 3840, 2160, 1.5);
    bar.reserved = .{ 0, 30, 0, 0 };
    var mem: Memory = .{};
    // Where it was on the 2400-wide desk monitor, which is off now.
    const ch = (try onlyChange(arena.allocator(), &.{bar}, &.{float(1, 1, .{ .x = 762, .y = 390, .w = 875, .h = 600 })}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 2400, .y = 390, .w = 875, .h = 600 }, ch.to);
}

test "a window that fits stays, and growing the screen enlarges nothing this did not shrink" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: Memory = .{};
    const w = float(1, 1, .{ .x = -950, .y = 40, .w = 400, .h = 500 });
    try testing.expect(try onlyChange(a, &.{rdp(1, "RDP-1", -1000, 656, 1280, 1)}, &.{w}, &mem, .size) == null);
    try testing.expect(try onlyChange(a, &.{rdp(1, "RDP-1", -1000, 2560, 1440, 1)}, &.{w}, &mem, .size) == null);
    try testing.expect(try onlyChange(a, &.{rdp(1, "RDP-1", -1000, 2560, 1440, 1)}, &.{w}, &mem, .place) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);
}

test "tiled, fullscreen, maximized, hidden, unmapped, scratchpad and desk windows are left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ms = [_]types.MonitorState{ rdp(1, "RDP-1", 0, 400, 800, 1), rdp(2, "DP-1", 400, 3840, 2160, 1) };
    var mem: Memory = .{};
    const w = float(1, 1, .{ .x = 1500, .y = 100, .w = 1000, .h = 1000 });
    try testing.expect(try onlyChange(a, &ms, &.{w}, &mem, .size) != null);
    mem.clear();
    var skipped = w;
    skipped.floating = false;
    try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    for ([_]u8{ 1, 2 }) |mode| {
        skipped = w;
        skipped.fullscreen = mode;
        try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    }
    skipped = w;
    skipped.hidden = true;
    try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    skipped = w;
    skipped.mapped = false;
    try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    skipped = w;
    skipped.workspace = "special:magic";
    try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    // On a physical monitor (lit during a desk look), off its right edge.
    skipped = float(1, 2, .{ .x = 4000, .y = 100, .w = 1000, .h = 1000 });
    try testing.expect(try onlyChange(a, &ms, &.{skipped}, &mem, .size) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);
}

test "the place pass keeps the app's minimum and pins an oversized window to the top-left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var portrait = rdp(1, "RDP-1", 1920, 656, 1280, 1);
    portrait.reserved = .{ 0, 32, 0, 0 };
    const ms = [_]types.MonitorState{portrait};
    var mem: Memory = .{};
    var w = float(1, 1, .{ .x = 3900, .y = 300, .w = 1000, .h = 1500 });
    const shrunk = (try onlyChange(a, &ms, &.{w}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 1920, .y = 32, .w = 656, .h = 1248 }, shrunk.to);
    // The app refused anything under 900x1400 and re-centered.
    w = float(1, 1, .{ .x = 1798, .y = -60, .w = 900, .h = 1400 });
    const placed = (try onlyChange(a, &ms, &.{w}, &mem, .place)).?;
    try testing.expectEqualDeep(Rect{ .x = 1920, .y = 32, .w = 900, .h = 1400 }, placed.to);
    try testing.expect(!placed.resize);
    // Left there, it is still the window this shrank: the next display change does not take it for the user's.
    w = float(1, 1, placed.to);
    try testing.expect(try onlyChange(a, &ms, &.{w}, &mem, .place) == null);
    const asked = (try onlyChange(a, &ms, &.{w}, &mem, .size)).?;
    try testing.expectEqualDeep(shrunk.to, asked.to);
    try testing.expectEqual(@as(usize, 1), mem.len);
}

test "a window this shrank grows back when the screen does, by as much as fits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = [_]types.MonitorState{rdp(7, "RDP-1", 2400, 3840, 2160, 1.5)};
    const phone = [_]types.MonitorState{rdp(7, "RDP-1", 2400, 1080, 2340, 3)};
    const mid = [_]types.MonitorState{rdp(7, "RDP-1", 2400, 1600, 1000, 1)};
    const home: Rect = .{ .x = 2400 + 900, .y = 300, .w = 1200, .h = 800 };
    var mem: Memory = .{};

    var ch = (try onlyChange(a, &phone, &.{float(1, 7, home)}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 2400, .y = 0, .w = 360, .h = 780 }, ch.to);
    try testing.expect(try onlyChange(a, &phone, &.{float(1, 7, ch.to)}, &mem, .place) == null);

    // Bigger, not big enough: as much of the old size as fits, kept as close to the old spot.
    ch = (try onlyChange(a, &mid, &.{float(1, 7, ch.to)}, &mem, .size)).?;
    try testing.expectEqualDeep(Rect{ .x = 2400 + 400, .y = 200, .w = 1200, .h = 800 }, ch.to);
    try testing.expect(ch.resize);
    try testing.expect(try onlyChange(a, &mid, &.{float(1, 7, ch.to)}, &mem, .place) == null);

    // Big again: exactly where it was, and forgotten.
    ch = (try onlyChange(a, &big, &.{float(1, 7, ch.to)}, &mem, .size)).?;
    try testing.expectEqualDeep(home, ch.to);
    try testing.expectEqual(@as(usize, 0), mem.len);
}

test "a window moved, resized, closed or sent to another output since is not grown back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = [_]types.MonitorState{rdp(7, "RDP-1", 0, 2560, 1440, 1)};
    const small = [_]types.MonitorState{rdp(7, "RDP-1", 0, 800, 600, 1)};
    const home: Rect = .{ .x = 1000, .y = 500, .w = 1200, .h = 800 };
    var mem: Memory = .{};

    const shrunk = (try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size)).?.to;
    try testing.expectEqualDeep(Rect{ .x = 0, .y = 0, .w = 800, .h = 600 }, shrunk);
    // A pixel off is Hyprland rounding, not the user.
    var w = float(1, 7, shrunk);
    w.x += 1;
    try testing.expectEqualDeep(home, (try onlyChange(a, &big, &.{w}, &mem, .size)).?.to);

    // The user dragged it after it was shrunk.
    _ = try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size);
    w = float(1, 7, shrunk);
    w.x += 40;
    try testing.expect(try onlyChange(a, &big, &.{w}, &mem, .size) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);

    // Resized by the user.
    _ = try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size);
    w = float(1, 7, shrunk);
    w.height -= 100;
    try testing.expect(try onlyChange(a, &big, &.{w}, &mem, .size) == null);

    // Now on another output (removed and created again: another monitor id).
    _ = try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size);
    const again = [_]types.MonitorState{rdp(8, "RDP-1", 0, 2560, 1440, 1)};
    try testing.expect(try onlyChange(a, &again, &.{float(1, 8, shrunk)}, &mem, .size) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);

    // Closed, and its address reused by a new window.
    _ = try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size);
    try testing.expectEqual(@as(usize, 1), mem.len);
    var reused = float(1, 7, shrunk);
    reused.stable_id = 999;
    try testing.expect(try onlyChange(a, &big, &.{reused}, &mem, .size) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);

    // Gone fullscreen meanwhile.
    _ = try onlyChange(a, &small, &.{float(1, 7, home)}, &mem, .size);
    w = float(1, 7, shrunk);
    w.fullscreen = 2;
    try testing.expect(try onlyChange(a, &big, &.{w}, &mem, .size) == null);
    try testing.expectEqual(@as(usize, 0), mem.len);
}

test "the output moving (another layout) keeps what a window grows back to relative to it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: Memory = .{};
    const home: Rect = .{ .x = 100 + 900, .y = 300, .w = 1200, .h = 800 };
    const shrunk = (try onlyChange(a, &.{rdp(4, "RDP-1", 100, 800, 600, 1)}, &.{float(1, 4, home)}, &mem, .size)).?.to;
    // Hyprland moved the window along with its output, now 500 to the right.
    const back = (try onlyChange(a, &.{rdp(4, "RDP-1", 600, 2560, 1440, 1)}, &.{float(1, 4, shrunk.offset(500, 0))}, &mem, .size)).?.to;
    try testing.expectEqualDeep(home.offset(500, 0), back);
}

test "a window across two RDP outputs stays while their work areas hold it, else fits its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var left = rdp(1, "RDP-1", 0, 1920, 1080, 1);
    left.reserved = .{ 0, 30, 0, 0 };
    var right = rdp(2, "RDP-2", 1920, 1920, 1080, 1);
    right.reserved = .{ 0, 30, 0, 0 };
    const ms = [_]types.MonitorState{ left, right };
    var mem: Memory = .{};
    const across = float(1, 1, .{ .x = 1500, .y = 100, .w = 1000, .h = 700 });
    try testing.expect(try onlyChange(a, &ms, &.{across}, &mem, .size) == null);
    try testing.expect(try onlyChange(a, &ms, &.{across}, &mem, .place) == null);
    // Under the bar of the right one: in neither work area, so it fits its own monitor.
    const under = float(1, 1, .{ .x = 1500, .y = 10, .w = 1000, .h = 700 });
    try testing.expectEqualDeep(Rect{ .x = 920, .y = 30, .w = 1000, .h = 700 }, (try onlyChange(a, &ms, &.{under}, &mem, .size)).?.to);
    // Off the right edge of RDP-2.
    const off = float(1, 2, .{ .x = 3500, .y = 100, .w = 1000, .h = 700 });
    try testing.expectEqualDeep(Rect{ .x = 2840, .y = 100, .w = 1000, .h = 700 }, (try onlyChange(a, &ms, &.{off}, &mem, .size)).?.to);
}

test "memory full: windows are still fitted, just not grown back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small = [_]types.MonitorState{rdp(1, "RDP-1", 0, 800, 600, 1)};
    var clients: [Memory.capacity + 1]types.ClientState = undefined;
    for (&clients, 0..) |*c, i| c.* = float(i + 1, 1, .{ .x = 0, .y = 0, .w = 1000, .h = 1000 });
    var mem: Memory = .{};
    const list = try changes(a, &small, &clients, &mem, .size);
    try testing.expectEqual(clients.len, list.len);
    try testing.expectEqual(@as(usize, Memory.capacity), mem.len);
}

test "settled: every planned output in its planned mode, position and scale" {
    var plan: multimon.SessionPlan = .{ .count = 2 };
    for (plan.outputs[0..2], 0..) |*o, i| {
        o.* = .{ .monitor = @intCast(i), .width = 2560, .height = 1440, .scale_k = 180, .x = @intCast(2400 + 1706 * i), .y = 0, .origin_x = 0, .origin_y = 0 };
        o.name_len = @intCast((try multimon.outputName(&o.name_buf, i)).len);
    }
    var ms = [_]types.MonitorState{ rdp(1, "DP-1", 0, 3840, 2160, 1.6), rdp(2, "RDP-1", 2400, 2560, 1440, 1.5), rdp(3, "RDP-2", 4106, 2560, 1440, 1.5) };
    try testing.expect(settled(&plan, &ms));
    ms[2].scale = 1.25; // the rule not applied yet
    try testing.expect(!settled(&plan, &ms));
    ms[2].scale = 1.5;
    ms[1].width = 3840;
    try testing.expect(!settled(&plan, &ms));
    ms[1].width = 2560;
    ms[2].x = 4960;
    try testing.expect(!settled(&plan, &ms));
    try testing.expect(!settled(&plan, ms[0..2])); // RDP-2 not created yet
}

test "schedule: debounced, retried while unsettled, size then place, given up in time" {
    var s: Schedule = .{};
    try testing.expect(s.due(0) == null);
    s.request(1000);
    s.request(1100); // a live resize: the clock starts over
    try testing.expect(s.due(1100 + Schedule.settle_ms - 1) == null);
    var now: i64 = 1100 + Schedule.settle_ms;
    try testing.expectEqual(Pass.size, s.due(now).?);
    try testing.expect(s.notSettled(now));
    try testing.expect(s.due(now + Schedule.retry_ms - 1) == null);
    now += Schedule.retry_ms;
    try testing.expectEqual(Pass.size, s.due(now).?);
    s.ran(now);
    try testing.expect(s.due(now + Schedule.settle_ms - 1) == null);
    now += Schedule.settle_ms;
    try testing.expectEqual(Pass.place, s.due(now).?);
    s.ran(now);
    try testing.expect(s.due(now + 100_000) == null);

    s.request(0);
    try testing.expect(s.notSettled(Schedule.settle_ms + Schedule.give_up_ms - 1));
    try testing.expect(!s.notSettled(Schedule.settle_ms + Schedule.give_up_ms));
    try testing.expect(s.due(100_000) == null);

    s.request(0);
    s.cancel();
    try testing.expect(s.due(100_000) == null);
}

test "runWith: generic backend adapter fits settled monitors and reports NotSettled otherwise" {
    const Mock = struct {
        monitors_list: []const types.MonitorState,
        clients_list: []const types.ClientState,
        applied: usize = 0,
        last: ?Change = null,

        fn monitors(m: *@This(), _: std.mem.Allocator) error{OutOfMemory}![]types.MonitorState {
            return @constCast(m.monitors_list);
        }

        fn clients(m: *@This(), _: std.mem.Allocator) error{OutOfMemory}![]types.ClientState {
            return @constCast(m.clients_list);
        }

        fn apply(m: *@This(), _: std.mem.Allocator, ch: Change) error{OutOfMemory}!void {
            m.applied += 1;
            m.last = ch;
        }
    };

    var plan: multimon.SessionPlan = .{ .count = 1 };
    plan.outputs[0] = .{ .monitor = 0, .width = 800, .height = 600, .scale_k = 120, .x = 0, .y = 0, .origin_x = 0, .origin_y = 0 };
    plan.outputs[0].name_len = @intCast((try multimon.outputName(&plan.outputs[0].name_buf, 0)).len);

    var mem: Memory = .{};
    const unsettled_ms = [_]types.MonitorState{rdp(1, "RDP-1", 0, 1920, 1080, 1)};
    const settled_ms = [_]types.MonitorState{rdp(1, "RDP-1", 0, 800, 600, 1)};
    const cls = [_]types.ClientState{float(42, 1, .{ .x = 900, .y = 50, .w = 400, .h = 300 })};

    var m_unsettled: Mock = .{ .monitors_list = &unsettled_ms, .clients_list = &cls };
    try testing.expectError(error.NotSettled, runWith(&m_unsettled, testing.allocator, &plan, &mem, .size));
    try testing.expectEqual(@as(usize, 0), m_unsettled.applied);

    var m_settled: Mock = .{ .monitors_list = &settled_ms, .clients_list = &cls };
    try runWith(&m_settled, testing.allocator, &plan, &mem, .size);
    try testing.expectEqual(@as(usize, 1), m_settled.applied);
    try testing.expectEqualDeep(Rect{ .x = 400, .y = 50, .w = 400, .h = 300 }, m_settled.last.?.to);
}
