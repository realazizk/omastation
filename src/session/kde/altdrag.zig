const std = @import("std");
const c = @import("c");
const ini = @import("ini.zig");
const dbus = @import("dbus.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_altdrag);

pub const group_mouse_bindings = "MouseBindings";
pub const key_command_all_key = "CommandAllKey";
pub const kwin_service: [:0]const u8 = "org.kde.KWin";
pub const kwin_path: [:0]const u8 = "/KWin";
pub const kwin_iface: [:0]const u8 = "org.kde.KWin";
pub const default_backup_rel = "omastation/kde-alt-drag";
pub const reconfigure_timeout_ms: u32 = 2000;

const tag_absent_file = "ABSENT_FILE\n";
const tag_unset = "UNSET\n";
const tag_value_prefix = "VALUE=";

pub const Error = ini.Error || error{NoHome};

pub fn defaultKwinrcPath(gpa: Allocator) Error![:0]u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) return std.fmt.allocPrintSentinel(gpa, "{s}/kwinrc", .{s}, 0);
    }
    if (c.getenv("HOME")) |home| {
        const s = std.mem.span(home);
        if (s.len > 0) return std.fmt.allocPrintSentinel(gpa, "{s}/.config/kwinrc", .{s}, 0);
    }
    return error.NoHome;
}

pub fn defaultBackupPath(gpa: Allocator) Allocator.Error![:0]u8 {
    const rt = c.getenv("XDG_RUNTIME_DIR");
    const dir: []const u8 = if (rt != null and std.mem.span(rt).len > 0) std.mem.span(rt) else "/tmp";
    return std.fmt.allocPrintSentinel(gpa, "{s}/" ++ default_backup_rel, .{dir}, 0);
}

pub const AltDrag = struct {
    gpa: Allocator,
    kwinrc_path: [:0]u8,
    backup_path: [:0]u8,
    active: bool = false,
    dbus_service: [:0]const u8 = kwin_service,

    pub fn init(gpa: Allocator, kwinrc_path: []const u8, backup_path: []const u8) Allocator.Error!AltDrag {
        const kp = try gpa.dupeSentinel(u8, kwinrc_path, 0);
        errdefer gpa.free(kp);
        const bp = try gpa.dupeSentinel(u8, backup_path, 0);
        return .{ .gpa = gpa, .kwinrc_path = kp, .backup_path = bp };
    }

    pub fn initDefault(gpa: Allocator) Error!AltDrag {
        const kp = try defaultKwinrcPath(gpa);
        errdefer gpa.free(kp);
        const bp = try defaultBackupPath(gpa);
        return .{ .gpa = gpa, .kwinrc_path = kp, .backup_path = bp };
    }

    pub fn deinit(self: *AltDrag) void {
        self.gpa.free(self.kwinrc_path);
        self.gpa.free(self.backup_path);
    }

    pub fn enable(self: *AltDrag, bus: ?*dbus.Bus) Error!bool {
        if (self.active) return false;

        const existing = try ini.readFile(self.gpa, self.kwinrc_path);
        defer if (existing) |b| self.gpa.free(b);

        const content: []const u8 = existing orelse "";
        const current = ini.get(content, group_mouse_bindings, key_command_all_key);

        const stale_backup = ini.hasBackup(self.backup_path);

        if (!stale_backup) {
            if (current) |val| {
                if (!std.ascii.eqlIgnoreCase(val, "Meta")) {
                    return false;
                }
            }
            if (existing == null) {
                try ini.writeAtomic(self.backup_path, tag_absent_file);
            } else if (current) |val| {
                const record = try std.fmt.allocPrint(self.gpa, "{s}{s}\n", .{ tag_value_prefix, val });
                defer self.gpa.free(record);
                try ini.writeAtomic(self.backup_path, record);
            } else {
                try ini.writeAtomic(self.backup_path, tag_unset);
            }
        }

        const already_alt = if (current) |val| std.ascii.eqlIgnoreCase(val, "Alt") else false;
        if (!already_alt) {
            const updated = try ini.set(self.gpa, content, group_mouse_bindings, key_command_all_key, "Alt");
            defer self.gpa.free(updated);
            try ini.writeAtomic(self.kwinrc_path, updated);
        }

        self.active = true;
        reconfigureKWin(bus, self.dbus_service);
        return true;
    }

    pub fn disable(self: *AltDrag, bus: ?*dbus.Bus) void {
        if (!self.active) return;
        self.active = false;
        _ = restoreFromBackup(self.gpa, self.kwinrc_path, self.backup_path, bus, self.dbus_service);
    }

    pub fn leave(self: *AltDrag, bus: ?*dbus.Bus) void {
        self.disable(bus);
    }
};

pub fn removeStale(gpa: Allocator, kwinrc_path: [:0]const u8, backup_path: [:0]const u8, bus: ?*dbus.Bus) bool {
    return restoreFromBackup(gpa, kwinrc_path, backup_path, bus, kwin_service);
}

fn restoreFromBackup(
    gpa: Allocator,
    kwinrc_path: [:0]const u8,
    backup_path: [:0]const u8,
    bus: ?*dbus.Bus,
    service: [:0]const u8,
) bool {
    const raw = (ini.readFile(gpa, backup_path) catch |err| {
        log.warn("cannot read kde alt-drag backup {s}: {t}", .{ backup_path, err });
        return false;
    }) orelse return false;
    defer gpa.free(raw);

    const ok = applyRestore(gpa, kwinrc_path, raw) catch |err| {
        log.warn("failed to restore kwinrc {s} from backup: {t}", .{ kwinrc_path, err });
        return false;
    };
    if (!ok) {
        log.warn("ignoring unrecognized kde alt-drag backup format in {s}", .{backup_path});
        _ = c.unlink(backup_path.ptr);
        return false;
    }

    _ = c.unlink(backup_path.ptr);
    reconfigureKWin(bus, service);
    return true;
}

fn applyRestore(gpa: Allocator, kwinrc_path: [:0]const u8, backup_raw: []const u8) Error!bool {
    const current_file = try ini.readFile(gpa, kwinrc_path);
    defer if (current_file) |b| gpa.free(b);

    if (std.mem.eql(u8, backup_raw, tag_absent_file)) {
        if (current_file) |bytes| {
            const stripped = try ini.remove(gpa, bytes, group_mouse_bindings, key_command_all_key);
            defer gpa.free(stripped);
            if (isOnlyEmptyMouseBindings(stripped)) {
                _ = c.unlink(kwinrc_path.ptr);
            } else {
                try ini.writeAtomic(kwinrc_path, stripped);
            }
        }
        return true;
    }

    if (std.mem.eql(u8, backup_raw, tag_unset)) {
        if (current_file) |bytes| {
            const stripped = try ini.remove(gpa, bytes, group_mouse_bindings, key_command_all_key);
            defer gpa.free(stripped);
            try ini.writeAtomic(kwinrc_path, stripped);
        }
        return true;
    }

    if (std.mem.startsWith(u8, backup_raw, tag_value_prefix)) {
        const val = std.mem.trimEnd(u8, backup_raw[tag_value_prefix.len..], "\r\n");
        const content: []const u8 = current_file orelse "";
        const restored = try ini.set(gpa, content, group_mouse_bindings, key_command_all_key, val);
        defer gpa.free(restored);
        try ini.writeAtomic(kwinrc_path, restored);
        return true;
    }

    return false;
}

fn isOnlyEmptyMouseBindings(content: []const u8) bool {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        if (std.mem.eql(u8, t, "[" ++ group_mouse_bindings ++ "]")) continue;
        return false;
    }
    return true;
}

fn reconfigureKWin(bus: ?*dbus.Bus, service: [:0]const u8) void {
    const b = bus orelse return;
    b.callVoid(service, kwin_path, kwin_iface, "reconfigure", &.{}, reconfigure_timeout_ms) catch |err| {
        log.warn("org.kde.KWin /KWin reconfigure failed: {t}", .{err});
    };
}

const testing = std.testing;
var test_seq = std.atomic.Value(u32).init(1);

fn makeTempDir(buf: *[128]u8, tag: []const u8) ![:0]const u8 {
    const seq = test_seq.fetchAdd(1, .monotonic);
    const p = try std.fmt.bufPrintSentinel(buf, "/tmp/omastation-kaltdrag-{d}-{d}-{s}", .{ c.getpid(), seq, tag }, 0);
    if (c.mkdir(p.ptr, 0o700) != 0) return error.IoFailed;
    return p;
}

fn cleanTempDir(dir: [:0]const u8) void {
    const d = c.opendir(dir.ptr) orelse return;
    while (c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var pbuf: [256]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        _ = c.unlink(p.ptr);
    }
    _ = c.closedir(d);
    _ = c.rmdir(dir.ptr);
}

test "kde altdrag: absent kwinrc -> Alt -> restore removes created file" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "absent");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    var ad = try AltDrag.init(testing.allocator, kwinrc, backup);
    defer ad.deinit();

    try testing.expect(try ad.enable(null));
    try testing.expect(ad.active);
    try testing.expect(!try ad.enable(null));

    const during = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(during);
    try testing.expectEqualStrings("Alt", ini.get(during, "MouseBindings", "CommandAllKey").?);

    ad.leave(null);
    try testing.expect(!ad.active);
    try testing.expect(!ini.hasBackup(backup));
    try testing.expectEqual(@as(?[]u8, null), try ini.readFile(testing.allocator, kwinrc));
}

test "kde altdrag: existing kwinrc with unset CommandAllKey -> Alt -> restore unsets key" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "unset");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    const orig = "[Windows]\nFocusPolicy=ClickToFocus\n\n[MouseBindings]\nCommandAll1=Move\n";
    try ini.writeAtomic(kwinrc, orig);

    var ad = try AltDrag.init(testing.allocator, kwinrc, backup);
    defer ad.deinit();

    try testing.expect(try ad.enable(null));
    const during = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(during);
    try testing.expectEqualStrings("Alt", ini.get(during, "MouseBindings", "CommandAllKey").?);
    try testing.expectEqualStrings("Move", ini.get(during, "MouseBindings", "CommandAll1").?);

    ad.leave(null);
    const after = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(after);
    try testing.expectEqual(@as(?[]const u8, null), ini.get(after, "MouseBindings", "CommandAllKey"));
    try testing.expectEqualStrings("Move", ini.get(after, "MouseBindings", "CommandAll1").?);
    try testing.expectEqualStrings("ClickToFocus", ini.get(after, "Windows", "FocusPolicy").?);
}

test "kde altdrag: explicit Meta -> Alt -> restore Meta (preserving unrelated edits made during session)" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "meta");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    try ini.writeAtomic(kwinrc, "[MouseBindings]\nCommandAllKey=Meta\nCommandAll1=Move\n");

    var ad = try AltDrag.init(testing.allocator, kwinrc, backup);
    defer ad.deinit();

    try testing.expect(try ad.enable(null));
    const during = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(during);
    const with_user_edit = try ini.set(testing.allocator, during, "Plugins", "blurEnabled", "false");
    defer testing.allocator.free(with_user_edit);
    try ini.writeAtomic(kwinrc, with_user_edit);

    ad.leave(null);
    const after = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("Meta", ini.get(after, "MouseBindings", "CommandAllKey").?);
    try testing.expectEqualStrings("false", ini.get(after, "Plugins", "blurEnabled").?);
}

test "kde altdrag: user already chose Alt -> untouched, no backup created" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "already-alt");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    const orig = "# user prefers Alt\n[MouseBindings]\nCommandAllKey=Alt\n";
    try ini.writeAtomic(kwinrc, orig);

    var ad = try AltDrag.init(testing.allocator, kwinrc, backup);
    defer ad.deinit();

    try testing.expect(!try ad.enable(null));
    try testing.expect(!ad.active);
    try testing.expect(!ini.hasBackup(backup));

    ad.leave(null);
    const after = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(orig, after);
}

test "kde altdrag: stale backup recovery restores kwinrc and cleans up backup" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "stale");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    try ini.writeAtomic(kwinrc, "[MouseBindings]\nCommandAllKey=Meta\n");

    {
        var crashed = try AltDrag.init(testing.allocator, kwinrc, backup);
        defer crashed.deinit();
        try testing.expect(try crashed.enable(null));
    }

    const crashed_rc = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(crashed_rc);
    try testing.expectEqualStrings("Alt", ini.get(crashed_rc, "MouseBindings", "CommandAllKey").?);
    try testing.expect(ini.hasBackup(backup));

    try testing.expect(removeStale(testing.allocator, kwinrc, backup, null));
    try testing.expect(!ini.hasBackup(backup));
    try testing.expect(!removeStale(testing.allocator, kwinrc, backup, null));

    const recovered = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(recovered);
    try testing.expectEqualStrings("Meta", ini.get(recovered, "MouseBindings", "CommandAllKey").?);
}

test "kde altdrag: re-enabling after a crash preserves the original pre-crash backup" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "adopt-stale");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kwinrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-alt-drag", .{dir}, 0);

    try ini.writeAtomic(kwinrc, "[MouseBindings]\nCommandAllKey=meta\n");

    {
        var crashed = try AltDrag.init(testing.allocator, kwinrc, backup);
        defer crashed.deinit();
        try testing.expect(try crashed.enable(null));
    }

    var next = try AltDrag.init(testing.allocator, kwinrc, backup);
    defer next.deinit();
    try testing.expect(try next.enable(null));
    try testing.expect(next.active);

    next.leave(null);
    const restored = (try ini.readFile(testing.allocator, kwinrc)).?;
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings("meta", ini.get(restored, "MouseBindings", "CommandAllKey").?);
}
