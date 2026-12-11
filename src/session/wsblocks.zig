//! Omarchy's per-monitor workspaces (default/hypr/monitor-workspaces.lua): each monitor, known by
//! its make, model and serial, owns a block of ten workspace ids (the first 1-10, the next 11-20),
//! and the bar labels a monitor's block 1-10. To Omarchy an RDP output is one more monitor with a
//! block of its own, and the desk going dark is an unplug: the desk's workspaces would join the RDP
//! output's block under new numbers, the desk's 1 2 3 4 showing as, say, 4 5 6 7, and go back when
//! the desk lights. So for the session each RDP output takes the block of the desk monitor it
//! stands in for, and that monitor the RDP output's: the workspaces keep their ids, the bar its
//! labels, SUPER + 3 its workspace. The blocks change hands only while every workspace is on the
//! monitor whose block it is in: taken once omastation has moved the desk's workspaces to the RDP
//! outputs, before the desk goes dark; given back once they are on the desk again, before the RDP
//! outputs go. Omarchy, reconciling at each monitor change, then has nothing to move itself.
//!
//! The blocks live in the module's Lua state, reached through `o.workspaces` and its upvalues, and
//! in its state file, which the bar reads and the module reloads from at every config reload.
//! Without Omarchy, or with a module that keeps them otherwise, the commands change nothing.

const std = @import("std");
const hypr = @import("hypr.zig");

/// A line of Omarchy's state file: "BLOCK\tCONNECTOR\tIDENTITY", the connector empty while the
/// monitor is unplugged.
pub const Row = struct {
    block: u32,
    connector: []const u8,
    identity: []const u8,
};

/// Under $XDG_STATE_HOME (else ~/.local/state), as Omarchy's paths.lua and the bar have it.
/// Omarchy 4.6.1 moved it from /omarchy/monitor-workspaces to /omarchy/monitors/workspaces.
pub const state_files = [_][]const u8{
    "/omarchy/monitors/workspaces",
    "/omarchy/monitor-workspaces",
};

/// Read as the module does (`^(%d+)\t([^\t]*)\t(.+)$`); lines that do not match are skipped.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t1 = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const digits = line[0..t1];
        if (digits.len == 0 or digits.len > 6) continue;
        const numeric = for (digits) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else true;
        if (!numeric) continue;
        const rest = line[t1 + 1 ..];
        const t2 = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
        const identity = rest[t2 + 1 ..];
        if (identity.len == 0) continue;
        try rows.append(arena, .{
            .block = std.fmt.parseInt(u32, digits, 10) catch unreachable,
            .connector = rest[0..t2],
            .identity = identity,
        });
    }
    return rows.toOwnedSlice(arena);
}

/// An RDP output and the desk monitor whose workspaces it shows.
pub const Pair = struct {
    rdp: []const u8,
    desk: []const u8,
    /// The desk monitor as Omarchy knows it, for one that is unplugged (`absentDesks`): `desk`
    /// is then not looked at.
    identity: ?[]const u8 = null,
};

/// Workspace ids per block (the module's SLOTS): block N holds N*10+1 to N*10+10.
const slots = 10;

/// A block for an identity; null removes the identity's block.
pub const Assign = struct {
    identity: []const u8,
    block: ?u32,
};

/// One RDP output's exchange with the desk monitor it stands in for.
pub const Swap = struct {
    rdp: []const u8,
    /// Entering: the RDP output the desk monitor's block, the desk monitor the RDP output's.
    take: [2]Assign,
    /// Leaving, once the workspaces are back on the desk: both as they were.
    give: [2]Assign,
};

pub const Direction = enum { take, give };

/// The monitor called `name` as Omarchy knows it: the identity its state file last saw on that
/// connector, else its description (else its name), as the module names a monitor first seen.
fn identityOf(rows: []const Row, monitors: []const hypr.MonitorState, name: []const u8) []const u8 {
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, rows[i].connector, name)) return rows[i].identity;
    }
    for (monitors) |m| {
        if (std.mem.eql(u8, m.name, name)) return if (m.description.len > 0) m.description else m.name;
    }
    return name;
}

/// The last line for an identity wins, as in the module's table.
fn blockOf(rows: []const Row, identity: []const u8) ?u32 {
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, rows[i].identity, identity)) return rows[i].block;
    }
    return null;
}

/// Empty when no pair has a desk monitor with a block of its own (no Omarchy, or nothing to swap).
pub fn plan(arena: std.mem.Allocator, rows: []const Row, monitors: []const hypr.MonitorState, pairs: []const Pair) ![]const Swap {
    var swaps: std.ArrayList(Swap) = .empty;
    for (pairs) |p| {
        // Copies: an RDP output not there yet is known by its name, which may live in a plan that changes.
        const desk = try arena.dupe(u8, p.identity orelse identityOf(rows, monitors, p.desk));
        // A monitor Omarchy never gave a block keeps the module's own way.
        const desk_block = blockOf(rows, desk) orelse continue;
        const rdp = try arena.dupe(u8, identityOf(rows, monitors, p.rdp));
        if (std.mem.eql(u8, desk, rdp) or swapped(swaps.items, desk) or swapped(swaps.items, rdp)) continue;
        const rdp_block = blockOf(rows, rdp);
        if (rdp_block == desk_block) continue;
        try swaps.append(arena, .{
            .rdp = try arena.dupe(u8, p.rdp),
            .take = .{ .{ .identity = rdp, .block = desk_block }, .{ .identity = desk, .block = rdp_block } },
            .give = .{ .{ .identity = desk, .block = desk_block }, .{ .identity = rdp, .block = rdp_block } },
        });
    }
    return swaps.toOwnedSlice(arena);
}

/// The monitors unplugged from a desk that their workspaces still wait for: workspaces with
/// windows, on no monitor (Hyprland leaves the last output's so) or on FALLBACK, in the block of
/// a physical monitor that is not connected. With no desk monitor lit, these are what the RDP
/// outputs stand in for: Hyprland brings such workspaces onto the first output that comes, and
/// Omarchy would renumber them into its block (11 12 13 coming back as 2 3 4). The monitor with
/// the most windows first, then the lower block.
pub fn absentDesks(arena: std.mem.Allocator, rows: []const Row, monitors: []const hypr.MonitorState, workspaces: []const hypr.WorkspaceState) ![]const []const u8 {
    const Owner = struct { identity: []const u8, block: u32, windows: u32 };
    var owners: std.ArrayList(Owner) = .empty;
    for (workspaces) |w| {
        if (w.isSpecial() or w.id < 1 or w.windows == 0) continue;
        if (!hypr.isFallback(w.monitor) and isMonitor(monitors, w.monitor)) continue;
        const b = @divFloor(w.id - 1, slots);
        if (b > std.math.maxInt(u32)) continue;
        const block: u32 = @intCast(b);
        const row = rowOfBlock(rows, block) orelse continue;
        if (blockOf(rows, row.identity) != block) continue;
        if (row.connector.len > 0 or hypr.isRdpOutput(row.identity) or hypr.isFallback(row.identity)) continue;
        for (owners.items) |*o| {
            if (o.block == block) {
                o.windows += w.windows;
                break;
            }
        } else try owners.append(arena, .{ .identity = row.identity, .block = block, .windows = w.windows });
    }
    std.mem.sort(Owner, owners.items, {}, struct {
        fn lessThan(_: void, a: Owner, b: Owner) bool {
            return a.windows > b.windows or (a.windows == b.windows and a.block < b.block);
        }
    }.lessThan);
    const out = try arena.alloc([]const u8, owners.items.len);
    for (owners.items, out) |o, *identity| identity.* = o.identity;
    return out;
}

fn isMonitor(monitors: []const hypr.MonitorState, name: []const u8) bool {
    for (monitors) |m| {
        if (std.mem.eql(u8, m.name, name)) return true;
    }
    return false;
}

/// The line of the identity that owns `block` (the last, as in the module's table).
fn rowOfBlock(rows: []const Row, block: u32) ?Row {
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        if (rows[i].block == block) return rows[i];
    }
    return null;
}

fn swapped(swaps: []const Swap, identity: []const u8) bool {
    for (swaps) |s| for (s.take) |a| if (std.mem.eql(u8, a.identity, identity)) return true;
    return false;
}

/// Omarchy reconciles its workspaces at every monitor change, from inside Hyprland's event, while
/// omastation is still moving workspaces and blocks: it would renumber them half way (merged
/// records of an earlier session put back at the RDP output's creation, a workspace taken for a
/// stray because its monitor goes dark next) and move workspaces of an output not yet placed,
/// leaving their floating windows behind. So while the outputs change hands its reconciles are
/// held, and run in order once every workspace is on its monitor and every block with it. The
/// module's handlers call `o.workspaces.reconcile` through its table, which this wraps once per
/// Lua state; a config reload makes a new one. Released after 10 s if omastation never does.
pub const hold_command = "eval local M = o and o.workspaces " ++
    "if type(M) ~= \"table\" or type(M.reconcile) ~= \"function\" then return end " ++
    "if not omastation_reconcile then omastation_reconcile = M.reconcile " ++
    "M.reconcile = function(added, gone) if omastation_hold then " ++
    "omastation_held = omastation_held or {} table.insert(omastation_held, { added = added, gone = gone }) return end " ++
    "return omastation_reconcile(added, gone) end end " ++
    "omastation_release = function() if not omastation_hold then return end omastation_hold = false " ++
    "local q = omastation_held or {} omastation_held = nil " ++
    "for _, r in ipairs(q) do omastation_reconcile(r.added, r.gone) end end " ++
    "omastation_hold = true omastation_hold_id = (omastation_hold_id or 0) + 1 " ++
    "local id = omastation_hold_id " ++
    "hl.timer(function() if omastation_hold_id == id then omastation_release() end end, { type = \"oneshot\", timeout = 10000 })";

pub const release_command = "eval if omastation_release then omastation_release() end";

/// Finds the module's blocks table and its `assign` (which saves the state file the bar reads);
/// returns quietly without Omarchy, and fails when the module keeps them some other way.
const prelude = "eval local M = o and o.workspaces " ++
    "if type(M) ~= \"table\" or type(debug) ~= \"table\" then return end " ++
    "local function up(f, n) if type(f) ~= \"function\" then return nil end " ++
    "for i = 1, 255 do local k, v = debug.getupvalue(f, i) if k == nil then return nil end if k == n then return v end end end " ++
    "local assign = up(M.workspace_id, \"assign\") local connected = up(M.workspace_id, \"connected\") " ++
    "local blocks = up(assign, \"blocks\") " ++
    "if type(blocks) ~= \"table\" or type(connected) ~= \"function\" then " ++
    "error(\"omastation: Omarchy's per-monitor workspace blocks were not found\") end ";

/// One line, an IPC command (and a line of the restore file omastation-recover runs).
pub fn formatCommand(arena: std.mem.Allocator, swaps: []const Swap, dir: Direction) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prelude);
    for (swaps) |s| for (switch (dir) {
        .take => s.take,
        .give => s.give,
    }) |a| {
        const q = try arena.alloc(u8, a.identity.len * 4 + 2);
        try out.appendSlice(arena, "blocks[");
        try out.appendSlice(arena, try hypr.luaString(q, a.identity));
        try out.appendSlice(arena, "] = ");
        if (a.block) |b| try out.print(arena, "{d} ", .{b}) else try out.appendSlice(arena, "nil ");
    };
    try out.appendSlice(arena, "assign(connected())");
    return out.toOwnedSlice(arena);
}

test "hold and release are one line each" {
    try std.testing.expect(std.mem.indexOfScalar(u8, hold_command, '\n') == null);
    try std.testing.expect(std.mem.startsWith(u8, hold_command, "eval "));
    try std.testing.expect(std.mem.indexOf(u8, hold_command, "M.reconcile = function(added, gone)") != null);
    try std.testing.expectEqualStrings("eval if omastation_release then omastation_release() end", release_command);
}

test "the state file is read as the module reads it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parse(arena.allocator(), "0\tRDP-1\tRDP-1\n" ++
        "1\t\tMicrostep MAG 274U E16M CF0H105600840\n" ++
        "2\t\tFALLBACK\n" ++
        "x\tDP-2\tbad block\n" ++
        "3\tDP-3\n" ++
        "4\tDP-4\t\n" ++
        "\n" ++
        "5\tHDMI-A-1\tTwo\tTabs\n");
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqual(@as(u32, 1), rows[1].block);
    try std.testing.expectEqualStrings("", rows[1].connector);
    try std.testing.expectEqualStrings("Microstep MAG 274U E16M CF0H105600840", rows[1].identity);
    try std.testing.expectEqualStrings("HDMI-A-1", rows[3].connector);
    try std.testing.expectEqualStrings("Two\tTabs", rows[3].identity);
}

fn testMonitor(name: []const u8, description: []const u8) hypr.MonitorState {
    return .{ .name = name, .description = description, .width = 3840, .height = 2160, .refresh = 60, .x = 0, .y = 0, .scale = 1.6, .transform = 0, .disabled = false, .workspace = "11" };
}

test "the RDP output takes the desk's block and gives it back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msi = "Microstep MAG 274U E16M CF0H105600840";
    const rows = try parse(a, "0\t\tRDP-1\n1\tDP-1\t" ++ msi ++ "\n2\t\tFALLBACK\n");
    const mons = [_]hypr.MonitorState{testMonitor("DP-1", msi)};
    const swaps = try plan(a, rows, &mons, &.{.{ .rdp = "RDP-1", .desk = "DP-1" }});
    try std.testing.expectEqual(@as(usize, 1), swaps.len);
    const s = swaps[0];
    try std.testing.expectEqualStrings("RDP-1", s.rdp);
    try std.testing.expectEqualStrings("RDP-1", s.take[0].identity);
    try std.testing.expectEqual(@as(?u32, 1), s.take[0].block);
    try std.testing.expectEqualStrings(msi, s.take[1].identity);
    try std.testing.expectEqual(@as(?u32, 0), s.take[1].block);
    try std.testing.expectEqualStrings(msi, s.give[0].identity);
    try std.testing.expectEqual(@as(?u32, 1), s.give[0].block);
    try std.testing.expectEqualStrings("RDP-1", s.give[1].identity);
    try std.testing.expectEqual(@as(?u32, 0), s.give[1].block);
    const cmd = try formatCommand(a, swaps, .take);
    try std.testing.expect(std.mem.startsWith(u8, cmd, "eval local M = o and o.workspaces "));
    try std.testing.expect(std.mem.endsWith(u8, cmd, "blocks[\"RDP-1\"] = 1 blocks[\"" ++ msi ++ "\"] = 0 assign(connected())"));
    try std.testing.expect(std.mem.indexOfScalar(u8, cmd, '\n') == null);
}

test "an RDP output Omarchy never saw: the desk's block, and none again after" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Unplugged in the file, known by its description.
    const rows = try parse(a, "0\t\tRed Hat Inc. QEMU Monitor\n");
    const mons = [_]hypr.MonitorState{testMonitor("Virtual-1", "Red Hat Inc. QEMU Monitor")};
    const swaps = try plan(a, rows, &mons, &.{.{ .rdp = "RDP-1", .desk = "Virtual-1" }});
    try std.testing.expectEqual(@as(usize, 1), swaps.len);
    try std.testing.expectEqual(@as(?u32, 0), swaps[0].take[0].block);
    try std.testing.expectEqual(@as(?u32, null), swaps[0].take[1].block);
    try std.testing.expectEqual(@as(?u32, null), swaps[0].give[1].block);
    const cmd = try formatCommand(a, swaps, .give);
    try std.testing.expect(std.mem.endsWith(u8, cmd, "blocks[\"Red Hat Inc. QEMU Monitor\"] = 0 blocks[\"RDP-1\"] = nil assign(connected())"));
}

test "the swaps keep their own copies of the names they were given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "4\t\tDESK-2\n5\t\tRDP-2\n");
    const mons = [_]hypr.MonitorState{testMonitor("DESK-2", "")};
    var name = "RDP-2".*;
    const swaps = try plan(a, rows, &mons, &.{.{ .rdp = &name, .desk = "DESK-2" }});
    // A relayout reuses the plan the name was in.
    name = "odeEx".*;
    try std.testing.expectEqualStrings("RDP-2", swaps[0].rdp);
    try std.testing.expectEqualStrings("RDP-2", swaps[0].take[0].identity);
    try std.testing.expectEqualStrings("RDP-2", swaps[0].give[1].identity);
    try std.testing.expect(std.mem.endsWith(u8, try formatCommand(a, swaps, .give), "blocks[\"DESK-2\"] = 4 blocks[\"RDP-2\"] = 5 assign(connected())"));
}

test "nothing to swap without Omarchy's blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mons = [_]hypr.MonitorState{testMonitor("DP-1", "Some Monitor")};
    try std.testing.expectEqual(@as(usize, 0), (try plan(a, &.{}, &mons, &.{.{ .rdp = "RDP-1", .desk = "DP-1" }})).len);
    // A stale RDP output standing in for itself.
    const rows = try parse(a, "0\tRDP-1\tRDP-1\n");
    try std.testing.expectEqual(@as(usize, 0), (try plan(a, rows, &mons, &.{.{ .rdp = "RDP-1", .desk = "RDP-1" }})).len);
}

test "two desk monitors on two RDP outputs, identities escaped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "0\tDP-1\tLeft \"Q\" \\ 1\n1\tHDMI-A-1\tRight\n2\t\tRDP-1\n3\t\tRDP-2\n");
    const mons = [_]hypr.MonitorState{ testMonitor("DP-1", "ignored: the file names it"), testMonitor("HDMI-A-1", "Right") };
    const swaps = try plan(a, rows, &mons, &.{ .{ .rdp = "RDP-1", .desk = "DP-1" }, .{ .rdp = "RDP-2", .desk = "HDMI-A-1" } });
    try std.testing.expectEqual(@as(usize, 2), swaps.len);
    try std.testing.expectEqualStrings("RDP-2", swaps[1].take[0].identity);
    try std.testing.expectEqual(@as(?u32, 1), swaps[1].take[0].block);
    try std.testing.expectEqualStrings("Right", swaps[1].take[1].identity);
    try std.testing.expectEqual(@as(?u32, 3), swaps[1].take[1].block);
    const cmd = try formatCommand(a, swaps, .take);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "blocks[\"Left \\\"Q\\\" \\\\ 1\"] = 2 ") != null);
    // Only the second output's, for a relayout that drops it.
    const one = try formatCommand(a, swaps[1..], .give);
    try std.testing.expect(std.mem.endsWith(u8, one, "blocks[\"Right\"] = 1 blocks[\"RDP-2\"] = 3 assign(connected())"));
    // The same desk monitor twice is swapped once.
    const twice = try plan(a, rows, &mons, &.{ .{ .rdp = "RDP-1", .desk = "DP-1" }, .{ .rdp = "RDP-2", .desk = "DP-1" } });
    try std.testing.expectEqual(@as(usize, 1), twice.len);
}

fn testWorkspace(id: i64, monitor: []const u8, windows: u32) hypr.WorkspaceState {
    return .{ .id = id, .name = "", .monitor = monitor, .windows = windows };
}

test "the desk's monitor unplugged: RDP-1 stands in for it, its workspaces keep their numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msi = "Microstep MAG 274U E16M CF0H105600840";
    const rows = try parse(a, "0\t\tRDP-1\n1\t\t" ++ msi ++ "\n2\tFALLBACK\tFALLBACK\n");
    const mons = [_]hypr.MonitorState{testMonitor("FALLBACK", "")};
    // 11 and 12 on no monitor ("?"), 13 on FALLBACK; FALLBACK's own 21 and an empty 14 do not count.
    const ws = [_]hypr.WorkspaceState{ testWorkspace(11, "?", 2), testWorkspace(12, "?", 1), testWorkspace(13, "FALLBACK", 1), testWorkspace(14, "?", 0), testWorkspace(21, "FALLBACK", 1) };
    const absent = try absentDesks(a, rows, &mons, &ws);
    try std.testing.expectEqual(@as(usize, 1), absent.len);
    try std.testing.expectEqualStrings(msi, absent[0]);
    const swaps = try plan(a, rows, &mons, &.{.{ .rdp = "RDP-1", .desk = "", .identity = absent[0] }});
    try std.testing.expectEqual(@as(usize, 1), swaps.len);
    try std.testing.expect(std.mem.endsWith(u8, try formatCommand(a, swaps, .take), "blocks[\"RDP-1\"] = 1 blocks[\"" ++ msi ++ "\"] = 0 assign(connected())"));
    try std.testing.expect(std.mem.endsWith(u8, try formatCommand(a, swaps, .give), "blocks[\"" ++ msi ++ "\"] = 1 blocks[\"RDP-1\"] = 0 assign(connected())"));
}

test "nothing to stand in for: RDP-1's own, a connected monitor's, special and stray workspaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "0\t\tRDP-1\n1\tDP-1\tLit\n2\tFALLBACK\tFALLBACK\n3\t\tStale\n3\t\tNow\n");
    const mons = [_]hypr.MonitorState{ testMonitor("FALLBACK", ""), testMonitor("DP-1", "Lit") };
    const ws = [_]hypr.WorkspaceState{
        // A headless session's own, waiting for RDP-1 to come back.
        testWorkspace(2, "?", 3),
        // A connected monitor's block, even off its monitor.
        testWorkspace(11, "?", 1),
        // On a monitor that is there.
        testWorkspace(31, "DP-1", 1),
        // A block no line names, a special one, a huge id.
        testWorkspace(51, "?", 1),
        .{ .id = -98, .name = "special:magic", .monitor = "?", .windows = 1 },
        testWorkspace(std.math.maxInt(i64), "?", 1),
    };
    try std.testing.expectEqual(@as(usize, 0), (try absentDesks(a, rows, &mons, &ws)).len);
    // A block named twice: its last line, as the module reads the file.
    const now = [_]hypr.WorkspaceState{testWorkspace(32, "?", 1)};
    const absent = try absentDesks(a, rows, &mons, &now);
    try std.testing.expectEqual(@as(usize, 1), absent.len);
    try std.testing.expectEqualStrings("Now", absent[0]);
}

test "two monitors unplugged: the one with the most windows first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "0\t\tLeft\n1\t\tRight\n2\t\tRDP-1\n3\t\tFALLBACK\n");
    const mons = [_]hypr.MonitorState{testMonitor("FALLBACK", "")};
    const ws = [_]hypr.WorkspaceState{ testWorkspace(1, "?", 1), testWorkspace(11, "?", 2), testWorkspace(12, "?", 1), testWorkspace(2, "FALLBACK", 2) };
    const absent = try absentDesks(a, rows, &mons, &ws);
    try std.testing.expectEqual(@as(usize, 2), absent.len);
    // Left 3 windows, Right 3: the lower block first.
    try std.testing.expectEqualStrings("Left", absent[0]);
    try std.testing.expectEqualStrings("Right", absent[1]);
    const more = [_]hypr.WorkspaceState{ testWorkspace(1, "?", 1), testWorkspace(11, "?", 2) };
    try std.testing.expectEqualStrings("Right", (try absentDesks(a, rows, &mons, &more))[0]);
}
