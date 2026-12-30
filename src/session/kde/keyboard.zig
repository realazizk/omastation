const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const ini = @import("ini.zig");
const eis = @import("eis.zig");
const keyboard = @import("../../input/keyboard.zig");
const layouts = @import("../../input/layouts.zig");
const translate = @import("../../input/translate.zig");
const fastpath = @import("../../proto/fastpath.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_kbd);

pub const kbd_service: [:0]const u8 = "org.kde.keyboard";
pub const kbd_path: [:0]const u8 = "/Layouts";
pub const kbd_iface: [:0]const u8 = "org.kde.KeyboardLayouts";

pub const kwin_service: [:0]const u8 = "org.kde.KWin";
pub const kwin_path: [:0]const u8 = "/KWin";
pub const kwin_iface: [:0]const u8 = "org.kde.KWin";

pub const default_dbus_timeout_ms: u32 = 2000;
pub const default_kbd_backup_rel = "omastation/kde-kbd-restore";
pub const default_repeat_backup_rel = "omastation/kde-repeat-restore";

const group_layout = "Layout";
const group_keyboard = "Keyboard";
const key_numlock = "NumLock";
const key_repeat = "KeyRepeat";

const tag_absent_file = "ABSENT_FILE\n";
const tag_unset = "UNSET\n";
const tag_value_prefix = "VALUE=";

pub const KEY_LEFTCTRL: u16 = 29;
pub const KEY_LEFTSHIFT: u16 = 42;
pub const KEY_RIGHTSHIFT: u16 = 54;
pub const KEY_LEFTALT: u16 = 56;
pub const KEY_RIGHTCTRL: u16 = 97;
pub const KEY_RIGHTALT: u16 = 100;
pub const KEY_U: u16 = 22;

pub const Error = ini.Error || dbus.Error || keyboard.Error || error{NoHome};

fn configPath(gpa: Allocator, filename: []const u8) (Allocator.Error || error{NoHome})![:0]u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ s, filename }, 0);
    }
    if (c.getenv("HOME")) |home| {
        const s = std.mem.span(home);
        if (s.len > 0) return std.fmt.allocPrintSentinel(gpa, "{s}/.config/{s}", .{ s, filename }, 0);
    }
    return error.NoHome;
}

fn runtimeBackupPath(gpa: Allocator, rel: []const u8) Allocator.Error![:0]u8 {
    const rt = c.getenv("XDG_RUNTIME_DIR");
    const dir: []const u8 = if (rt != null and std.mem.span(rt).len > 0) std.mem.span(rt) else "/tmp";
    return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, rel }, 0);
}

pub fn defaultKxkbrcPath(gpa: Allocator) (Allocator.Error || error{NoHome})![:0]u8 {
    return configPath(gpa, "kxkbrc");
}

pub fn defaultKcminputrcPath(gpa: Allocator) (Allocator.Error || error{NoHome})![:0]u8 {
    return configPath(gpa, "kcminputrc");
}

pub fn defaultKglobalshortcutsrcPath(gpa: Allocator) (Allocator.Error || error{NoHome})![:0]u8 {
    return configPath(gpa, "kglobalshortcutsrc");
}

pub fn defaultKbdBackupPath(gpa: Allocator) Allocator.Error![:0]u8 {
    return runtimeBackupPath(gpa, default_kbd_backup_rel);
}

pub fn defaultRepeatBackupPath(gpa: Allocator) Allocator.Error![:0]u8 {
    return runtimeBackupPath(gpa, default_repeat_backup_rel);
}

fn reconfigureKWin(bus: ?*dbus.Bus, service: [:0]const u8) void {
    const b = bus orelse return;
    b.callVoid(service, kwin_path, kwin_iface, "reconfigure", &.{}, default_dbus_timeout_ms) catch |err| {
        log.warn("org.kde.KWin /KWin reconfigure failed: {t}", .{err});
    };
}

pub const LayoutEntry = struct {
    short_name: []u8,
    variant: []u8,
    long_name: []u8,

    pub fn deinit(self: LayoutEntry, gpa: Allocator) void {
        gpa.free(self.short_name);
        gpa.free(self.variant);
        gpa.free(self.long_name);
    }
};

pub fn freeLayoutsList(gpa: Allocator, list: []LayoutEntry) void {
    for (list) |e| e.deinit(gpa);
    gpa.free(list);
}

pub fn parseLayoutsListMsg(gpa: Allocator, msg: *c.sd_bus_message) dbus.Error![]LayoutEntry {
    if (c.sd_bus_message_enter_container(msg, 'a', "(sss)") < 0) return error.UnexpectedReply;
    var out: std.ArrayList(LayoutEntry) = .empty;
    errdefer {
        for (out.items) |e| e.deinit(gpa);
        out.deinit(gpa);
    }
    while (true) {
        const rc = c.sd_bus_message_enter_container(msg, 'r', "sss");
        if (rc < 0) return error.UnexpectedReply;
        if (rc == 0) break;
        const short_s = try dbus.readBasicString(msg);
        const var_s = try dbus.readBasicString(msg);
        const long_s = try dbus.readBasicString(msg);
        _ = c.sd_bus_message_exit_container(msg);

        const short_dup = try gpa.dupe(u8, short_s);
        errdefer gpa.free(short_dup);
        const var_dup = try gpa.dupe(u8, var_s);
        errdefer gpa.free(var_dup);
        const long_dup = try gpa.dupe(u8, long_s);
        errdefer gpa.free(long_dup);

        try out.append(gpa, .{ .short_name = short_dup, .variant = var_dup, .long_name = long_dup });
    }
    _ = c.sd_bus_message_exit_container(msg);
    return out.toOwnedSlice(gpa);
}

pub fn getLayoutsList(bus: *dbus.Bus, gpa: Allocator, service: [:0]const u8) dbus.Error![]LayoutEntry {
    const reply = try bus.callRaw(service, kbd_path, kbd_iface, "getLayoutsList", &.{}, default_dbus_timeout_ms);
    defer _ = c.sd_bus_message_unref(reply);
    return parseLayoutsListMsg(gpa, reply);
}

pub fn getActiveLayoutIndex(bus: *dbus.Bus, service: [:0]const u8) dbus.Error!u32 {
    return bus.callUint32(service, kbd_path, kbd_iface, "getLayout", &.{}, default_dbus_timeout_ms);
}

pub fn setActiveLayoutIndex(bus: *dbus.Bus, service: [:0]const u8, index: u32) dbus.Error!bool {
    return bus.callBool(service, kbd_path, kbd_iface, "setLayout", &.{.{ .u32 = index }}, default_dbus_timeout_ms);
}

pub fn findLayoutIndex(entries: []const LayoutEntry, layout: []const u8, variant: []const u8) ?u32 {
    for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, std.mem.trim(u8, e.short_name, " "), layout) and
            std.mem.eql(u8, std.mem.trim(u8, e.variant, " "), variant))
        {
            return @intCast(i);
        }
    }
    return null;
}

pub fn sessionFromKxkbrc(content: []const u8) layouts.Session {
    return .{
        .model = ini.get(content, group_layout, "Model") orelse "",
        .layout = ini.get(content, group_layout, "LayoutList") orelse "",
        .variant = ini.get(content, group_layout, "VariantList") orelse "",
        .options = ini.get(content, group_layout, "Options") orelse "",
    };
}

pub fn findInKxkbrc(content: []const u8, layout: []const u8, variant: []const u8) ?u32 {
    const layout_list = ini.get(content, group_layout, "LayoutList") orelse return null;
    if (std.mem.trim(u8, layout_list, " ").len == 0) return null;
    const variant_list = ini.get(content, group_layout, "VariantList") orelse "";
    var ls = std.mem.splitScalar(u8, layout_list, ',');
    var vs = std.mem.splitScalar(u8, variant_list, ',');
    var idx: u32 = 0;
    while (ls.next()) |raw_l| : (idx += 1) {
        const l = std.mem.trim(u8, raw_l, " ");
        const v = std.mem.trim(u8, vs.next() orelse "", " ");
        if (std.mem.eql(u8, l, layout) and std.mem.eql(u8, v, variant)) return idx;
    }
    return null;
}

pub const AppendResult = struct {
    content: []u8,
    index: u32,
};

pub fn ensureLayoutInKxkbrc(gpa: Allocator, content: []const u8, layout: []const u8, variant: []const u8) Allocator.Error!AppendResult {
    if (findInKxkbrc(content, layout, variant)) |existing_idx| {
        const with_use = try ini.set(gpa, content, group_layout, "Use", "true");
        return .{ .content = with_use, .index = existing_idx };
    }

    const old_layouts = std.mem.trim(u8, ini.get(content, group_layout, "LayoutList") orelse "", " ");
    const old_variants = ini.get(content, group_layout, "VariantList") orelse "";

    var new_layouts: std.ArrayList(u8) = .empty;
    defer new_layouts.deinit(gpa);
    var new_variants: std.ArrayList(u8) = .empty;
    defer new_variants.deinit(gpa);

    var target_idx: u32 = 0;
    if (old_layouts.len == 0) {
        try new_layouts.appendSlice(gpa, layout);
        try new_variants.appendSlice(gpa, variant);
        target_idx = 0;
    } else {
        var ls = std.mem.splitScalar(u8, old_layouts, ',');
        var vs = std.mem.splitScalar(u8, old_variants, ',');
        while (ls.next()) |raw_l| {
            if (target_idx > 0) {
                try new_layouts.append(gpa, ',');
                try new_variants.append(gpa, ',');
            }
            try new_layouts.appendSlice(gpa, std.mem.trim(u8, raw_l, " "));
            try new_variants.appendSlice(gpa, std.mem.trim(u8, vs.next() orelse "", " "));
            target_idx += 1;
        }
        try new_layouts.append(gpa, ',');
        try new_layouts.appendSlice(gpa, layout);
        try new_variants.append(gpa, ',');
        try new_variants.appendSlice(gpa, variant);
    }

    const s1 = try ini.set(gpa, content, group_layout, "LayoutList", new_layouts.items);
    defer gpa.free(s1);
    const s2 = try ini.set(gpa, s1, group_layout, "VariantList", new_variants.items);
    defer gpa.free(s2);
    const s3 = try ini.set(gpa, s2, group_layout, "Use", "true");
    return .{ .content = s3, .index = target_idx };
}

pub const ApplyOutcome = enum {
    unchanged,
    switched_existing,
    added_and_switched,
};

pub const LayoutManager = struct {
    gpa: Allocator,
    kxkbrc_path: [:0]u8,
    backup_path: [:0]u8,
    saved_index: ?u32 = null,
    active_index: ?u32 = null,
    modified_kxkbrc: bool = false,
    kbd_dbus_service: [:0]const u8 = kbd_service,
    kwin_dbus_service: [:0]const u8 = kwin_service,

    pub fn init(gpa: Allocator, kxkbrc_path: []const u8, backup_path: []const u8) Allocator.Error!LayoutManager {
        const kp = try gpa.dupeSentinel(u8, kxkbrc_path, 0);
        errdefer gpa.free(kp);
        const bp = try gpa.dupeSentinel(u8, backup_path, 0);
        return .{ .gpa = gpa, .kxkbrc_path = kp, .backup_path = bp };
    }

    pub fn initDefault(gpa: Allocator) Error!LayoutManager {
        const kp = try defaultKxkbrcPath(gpa);
        errdefer gpa.free(kp);
        const bp = try defaultKbdBackupPath(gpa);
        return .{ .gpa = gpa, .kxkbrc_path = kp, .backup_path = bp };
    }

    pub fn deinit(self: *LayoutManager) void {
        self.gpa.free(self.kxkbrc_path);
        self.gpa.free(self.backup_path);
    }

    pub fn applyClientLayout(self: *LayoutManager, bus: ?*dbus.Bus, klid: u32) Error!ApplyOutcome {
        if (klid == 0) return .unchanged;

        const existing = try ini.readFile(self.gpa, self.kxkbrc_path);
        defer if (existing) |b| self.gpa.free(b);
        const content: []const u8 = existing orelse "";

        const session = sessionFromKxkbrc(content);
        const choice = layouts.choose(klid, session);
        if (!choice.from_client) return .unchanged;

        if (bus) |b| {
            if (self.saved_index == null) {
                self.saved_index = getActiveLayoutIndex(b, self.kbd_dbus_service) catch null;
            }
            if (getLayoutsList(b, self.gpa, self.kbd_dbus_service)) |list| {
                defer freeLayoutsList(self.gpa, list);
                if (findLayoutIndex(list, choice.layout, choice.variant)) |idx| {
                    _ = setActiveLayoutIndex(b, self.kbd_dbus_service, idx) catch |err| {
                        log.warn("setLayout({d}) failed: {t}", .{ idx, err });
                    };
                    self.active_index = idx;
                    log.info("keyboard: KLID 0x{x:0>8} -> existing KWin layout index {d} ({s}({s}))", .{
                        klid, idx, choice.layout, choice.variant,
                    });
                    return .switched_existing;
                }
            } else |err| {
                log.debug("getLayoutsList failed ({t}); falling back to kxkbrc update", .{err});
            }
        }

        if (!ini.hasBackup(self.backup_path)) {
            try ini.saveBackup(self.gpa, self.backup_path, self.kxkbrc_path);
        }
        const appended = try ensureLayoutInKxkbrc(self.gpa, content, choice.layout, choice.variant);
        defer self.gpa.free(appended.content);
        try ini.writeAtomic(self.kxkbrc_path, appended.content);
        self.modified_kxkbrc = true;

        var target_idx: u32 = appended.index;
        if (bus) |b| {
            reconfigureKWin(b, self.kwin_dbus_service);
            if (getLayoutsList(b, self.gpa, self.kbd_dbus_service)) |list| {
                defer freeLayoutsList(self.gpa, list);
                if (findLayoutIndex(list, choice.layout, choice.variant)) |idx| {
                    target_idx = idx;
                }
            } else |_| {}
            _ = setActiveLayoutIndex(b, self.kbd_dbus_service, target_idx) catch |err| {
                log.warn("setLayout({d}) after reconfigure failed: {t}", .{ target_idx, err });
            };
        }
        self.active_index = target_idx;
        log.info("keyboard: KLID 0x{x:0>8} -> added {s}({s}) at index {d}", .{
            klid, choice.layout, choice.variant, target_idx,
        });
        return .added_and_switched;
    }

    pub fn restore(self: *LayoutManager, bus: ?*dbus.Bus) void {
        if (self.modified_kxkbrc or ini.hasBackup(self.backup_path)) {
            const restored = ini.restoreBackup(self.gpa, self.backup_path, self.kxkbrc_path) catch |err| blk: {
                log.warn("failed to restore kxkbrc {s}: {t}", .{ self.kxkbrc_path, err });
                break :blk false;
            };
            self.modified_kxkbrc = false;
            if (restored) reconfigureKWin(bus, self.kwin_dbus_service);
        }
        if (self.saved_index) |idx| {
            if (bus) |b| {
                _ = setActiveLayoutIndex(b, self.kbd_dbus_service, idx) catch |err| {
                    log.warn("failed to restore KWin layout index {d}: {t}", .{ idx, err });
                };
            }
            self.saved_index = null;
        }
        self.active_index = null;
    }
};

pub fn removeStale(gpa: Allocator, kxkbrc_path: [:0]const u8, backup_path: [:0]const u8, bus: ?*dbus.Bus) bool {
    const restored = ini.restoreBackup(gpa, backup_path, kxkbrc_path) catch |err| {
        log.warn("cannot restore stale kxkbrc backup {s}: {t}", .{ backup_path, err });
        return false;
    };
    if (restored) reconfigureKWin(bus, kwin_service);
    return restored;
}

pub fn numlockByDefaultFromContent(content: []const u8) bool {
    const val = ini.get(content, group_keyboard, key_numlock) orelse return false;
    return std.mem.eql(u8, val, "0");
}

pub const RepeatConfig = struct {
    gpa: Allocator,
    kcminputrc_path: [:0]u8,
    backup_path: [:0]u8,
    active: bool = false,
    kwin_dbus_service: [:0]const u8 = kwin_service,

    pub fn init(gpa: Allocator, kcminputrc_path: []const u8, backup_path: []const u8) Allocator.Error!RepeatConfig {
        const kp = try gpa.dupeSentinel(u8, kcminputrc_path, 0);
        errdefer gpa.free(kp);
        const bp = try gpa.dupeSentinel(u8, backup_path, 0);
        return .{ .gpa = gpa, .kcminputrc_path = kp, .backup_path = bp };
    }

    pub fn initDefault(gpa: Allocator) Error!RepeatConfig {
        const kp = try defaultKcminputrcPath(gpa);
        errdefer gpa.free(kp);
        const bp = try defaultRepeatBackupPath(gpa);
        return .{ .gpa = gpa, .kcminputrc_path = kp, .backup_path = bp };
    }

    pub fn deinit(self: *RepeatConfig) void {
        self.gpa.free(self.kcminputrc_path);
        self.gpa.free(self.backup_path);
    }

    pub fn numlockByDefault(self: *const RepeatConfig) bool {
        const raw = (ini.readFile(self.gpa, self.kcminputrc_path) catch return false) orelse return false;
        defer self.gpa.free(raw);
        return numlockByDefaultFromContent(raw);
    }

    pub fn suppressHostRepeat(self: *RepeatConfig, bus: ?*dbus.Bus) Error!bool {
        if (self.active) return false;

        const existing = try ini.readFile(self.gpa, self.kcminputrc_path);
        defer if (existing) |b| self.gpa.free(b);

        const content: []const u8 = existing orelse "";
        const current = ini.get(content, group_keyboard, key_repeat);
        const stale_backup = ini.hasBackup(self.backup_path);

        if (!stale_backup) {
            if (current) |val| {
                if (std.ascii.eqlIgnoreCase(val, "nothing")) {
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

        const already_nothing = if (current) |val| std.ascii.eqlIgnoreCase(val, "nothing") else false;
        if (!already_nothing) {
            const updated = try ini.set(self.gpa, content, group_keyboard, key_repeat, "nothing");
            defer self.gpa.free(updated);
            try ini.writeAtomic(self.kcminputrc_path, updated);
        }

        self.active = true;
        reconfigureKWin(bus, self.kwin_dbus_service);
        return true;
    }

    pub fn restoreHostRepeat(self: *RepeatConfig, bus: ?*dbus.Bus) void {
        if (!self.active and !ini.hasBackup(self.backup_path)) return;
        self.active = false;
        _ = restoreRepeatFromBackup(self.gpa, self.kcminputrc_path, self.backup_path, bus, self.kwin_dbus_service);
    }
};

pub fn removeStaleRepeat(gpa: Allocator, kcminputrc_path: [:0]const u8, backup_path: [:0]const u8, bus: ?*dbus.Bus) bool {
    return restoreRepeatFromBackup(gpa, kcminputrc_path, backup_path, bus, kwin_service);
}

fn restoreRepeatFromBackup(
    gpa: Allocator,
    kcminputrc_path: [:0]const u8,
    backup_path: [:0]const u8,
    bus: ?*dbus.Bus,
    service: [:0]const u8,
) bool {
    const raw = (ini.readFile(gpa, backup_path) catch |err| {
        log.warn("cannot read kde repeat backup {s}: {t}", .{ backup_path, err });
        return false;
    }) orelse return false;
    defer gpa.free(raw);

    const ok = applyRepeatRestore(gpa, kcminputrc_path, raw) catch |err| {
        log.warn("failed to restore kcminputrc {s}: {t}", .{ kcminputrc_path, err });
        return false;
    };
    if (!ok) {
        log.warn("ignoring unrecognized kde repeat backup format in {s}", .{backup_path});
        _ = c.unlink(backup_path.ptr);
        return false;
    }

    _ = c.unlink(backup_path.ptr);
    reconfigureKWin(bus, service);
    return true;
}

fn applyRepeatRestore(gpa: Allocator, kcminputrc_path: [:0]const u8, backup_raw: []const u8) ini.Error!bool {
    const current_file = try ini.readFile(gpa, kcminputrc_path);
    defer if (current_file) |b| gpa.free(b);

    if (std.mem.eql(u8, backup_raw, tag_absent_file)) {
        if (current_file) |bytes| {
            const stripped = try ini.remove(gpa, bytes, group_keyboard, key_repeat);
            defer gpa.free(stripped);
            if (isOnlyEmptyKeyboardGroup(stripped)) {
                _ = c.unlink(kcminputrc_path.ptr);
            } else {
                try ini.writeAtomic(kcminputrc_path, stripped);
            }
        }
        return true;
    }

    if (std.mem.eql(u8, backup_raw, tag_unset)) {
        if (current_file) |bytes| {
            const stripped = try ini.remove(gpa, bytes, group_keyboard, key_repeat);
            defer gpa.free(stripped);
            try ini.writeAtomic(kcminputrc_path, stripped);
        }
        return true;
    }

    if (std.mem.startsWith(u8, backup_raw, tag_value_prefix)) {
        const val = std.mem.trimEnd(u8, backup_raw[tag_value_prefix.len..], "\r\n");
        const content: []const u8 = current_file orelse "";
        const restored = try ini.set(gpa, content, group_keyboard, key_repeat, val);
        defer gpa.free(restored);
        try ini.writeAtomic(kcminputrc_path, restored);
        return true;
    }

    return false;
}

fn isOnlyEmptyKeyboardGroup(content: []const u8) bool {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        if (std.mem.eql(u8, t, "[" ++ group_keyboard ++ "]")) continue;
        return false;
    }
    return true;
}

pub const mod_shift: u8 = 1 << 0;
pub const mod_ctrl: u8 = 1 << 1;
pub const mod_alt: u8 = 1 << 2;
pub const mod_meta: u8 = 1 << 3;

pub fn modsFromBindMods(bind_mods: u32) u8 {
    var m: u8 = 0;
    if (bind_mods & (1 << 0) != 0) m |= mod_shift;
    if (bind_mods & (1 << 2) != 0) m |= mod_ctrl;
    if (bind_mods & (1 << 3) != 0) m |= mod_alt;
    if (bind_mods & (1 << 6) != 0) m |= mod_meta;
    return m;
}

pub const Shortcut = struct {
    mods: u8,
    keysym: u32,
};

pub const ShortcutFilter = struct {
    entries: []Shortcut = &.{},

    pub fn deinit(self: *ShortcutFilter, gpa: Allocator) void {
        if (self.entries.len > 0) gpa.free(self.entries);
        self.entries = &.{};
    }

    pub fn loadDefault(gpa: Allocator) Allocator.Error!ShortcutFilter {
        const path = defaultKglobalshortcutsrcPath(gpa) catch return .{};
        defer gpa.free(path);
        const content = (ini.readFile(gpa, path) catch return .{}) orelse return .{};
        defer gpa.free(content);
        return parse(gpa, content);
    }

    pub fn parse(gpa: Allocator, content: []const u8) Allocator.Error!ShortcutFilter {
        var list: std.ArrayList(Shortcut) = .empty;
        errdefer list.deinit(gpa);

        var cur_group: []const u8 = "";
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[' and line[line.len - 1] == ']') {
                cur_group = line[1 .. line.len - 1];
                continue;
            }
            if (std.mem.endsWith(u8, cur_group, "][FriendlyName") or std.mem.eql(u8, cur_group, "FriendlyName")) {
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0 or std.mem.eql(u8, key, "_k_friendly_name")) continue;
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (val.len == 0) continue;

            var field_buf: [512]u8 = undefined;
            const primary = extractPrimaryField(val, &field_buf) orelse continue;
            try appendShortcutList(gpa, &list, primary);
        }

        return .{ .entries = try list.toOwnedSlice(gpa) };
    }

    pub fn allowRepeat(self: *const ShortcutFilter, keysym: u32, mods_mask: u8) bool {
        if (keysym == c.XKB_KEY_NoSymbol) return true;
        const norm = normalizeKeysym(keysym);
        for (self.entries) |e| {
            if (e.mods == mods_mask and e.keysym == norm) return false;
        }
        return true;
    }
};

fn extractPrimaryField(val: []const u8, buf: []u8) ?[]const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < val.len) : (i += 1) {
        const ch = val[i];
        if (ch == ',') break;
        if (ch == '\\' and i + 1 < val.len) {
            i += 1;
            const next = val[i];
            const decoded: u8 = switch (next) {
                't' => '\t',
                'n' => '\n',
                ',', '\\' => next,
                else => next,
            };
            if (out_len < buf.len) {
                buf[out_len] = decoded;
                out_len += 1;
            }
            continue;
        }
        if (out_len < buf.len) {
            buf[out_len] = ch;
            out_len += 1;
        }
    }
    const field = std.mem.trim(u8, buf[0..out_len], " \t");
    if (field.len == 0 or std.ascii.eqlIgnoreCase(field, "none")) return null;
    return field;
}

fn appendShortcutList(gpa: Allocator, list: *std.ArrayList(Shortcut), field: []const u8) Allocator.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= field.len) : (i += 1) {
        const is_end = i == field.len;
        const is_tab = !is_end and field[i] == '\t';
        const is_semi = !is_end and field[i] == ';' and !(i > start and field[i - 1] == '+');
        if (!is_end and !is_tab and !is_semi) continue;

        const item = std.mem.trim(u8, field[start..i], " \t");
        start = i + 1;
        if (item.len == 0 or std.ascii.eqlIgnoreCase(item, "none")) continue;
        if (parseShortcutString(item)) |sc| {
            const dup = for (list.items) |e| {
                if (e.mods == sc.mods and e.keysym == sc.keysym) break true;
            } else false;
            if (!dup) try list.append(gpa, sc);
        }
    }
}

pub fn parseShortcutString(raw: []const u8) ?Shortcut {
    var rest = std.mem.trim(u8, raw, " \t");
    if (rest.len == 0 or std.ascii.eqlIgnoreCase(rest, "none")) return null;

    var mods: u8 = 0;
    while (std.mem.indexOfScalar(u8, rest, '+')) |plus| {
        const tok = std.mem.trim(u8, rest[0..plus], " \t");
        if (parseModToken(tok)) |bit| {
            mods |= bit;
            rest = std.mem.trimStart(u8, rest[plus + 1 ..], " \t");
            continue;
        }
        break;
    }

    if (rest.len == 0) return null;
    if (parseModToken(rest) != null) return null;

    if (std.ascii.eqlIgnoreCase(rest, "Backtab")) {
        return .{ .mods = mods | mod_shift, .keysym = c.XKB_KEY_Tab };
    }

    const sym = qtKeyNameToKeysym(rest) orelse return null;
    return .{ .mods = mods, .keysym = normalizeKeysym(sym) };
}

fn parseModToken(tok: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(tok, "Shift")) return mod_shift;
    if (std.ascii.eqlIgnoreCase(tok, "Ctrl") or std.ascii.eqlIgnoreCase(tok, "Control")) return mod_ctrl;
    if (std.ascii.eqlIgnoreCase(tok, "Alt")) return mod_alt;
    if (std.ascii.eqlIgnoreCase(tok, "Meta") or std.ascii.eqlIgnoreCase(tok, "Super") or std.ascii.eqlIgnoreCase(tok, "Win")) return mod_meta;
    return null;
}

fn normalizeKeysym(sym: u32) u32 {
    if (sym == c.XKB_KEY_ISO_Left_Tab) return c.XKB_KEY_Tab;
    return c.xkb_keysym_to_lower(sym);
}

fn qtKeyNameToKeysym(name: []const u8) ?u32 {
    if (name.len == 1) {
        const ch = name[0];
        if (ch >= 0x20 and ch <= 0x7E) return ch;
        return null;
    }

    const aliases = [_]struct { qt: []const u8, sym: u32 }{
        .{ .qt = "Esc", .sym = c.XKB_KEY_Escape },
        .{ .qt = "Escape", .sym = c.XKB_KEY_Escape },
        .{ .qt = "Return", .sym = c.XKB_KEY_Return },
        .{ .qt = "Enter", .sym = c.XKB_KEY_Return },
        .{ .qt = "Tab", .sym = c.XKB_KEY_Tab },
        .{ .qt = "Backspace", .sym = c.XKB_KEY_BackSpace },
        .{ .qt = "Del", .sym = c.XKB_KEY_Delete },
        .{ .qt = "Delete", .sym = c.XKB_KEY_Delete },
        .{ .qt = "Ins", .sym = c.XKB_KEY_Insert },
        .{ .qt = "Insert", .sym = c.XKB_KEY_Insert },
        .{ .qt = "Space", .sym = c.XKB_KEY_space },
        .{ .qt = "PgUp", .sym = c.XKB_KEY_Page_Up },
        .{ .qt = "PageUp", .sym = c.XKB_KEY_Page_Up },
        .{ .qt = "Page Up", .sym = c.XKB_KEY_Page_Up },
        .{ .qt = "PgDown", .sym = c.XKB_KEY_Page_Down },
        .{ .qt = "PageDown", .sym = c.XKB_KEY_Page_Down },
        .{ .qt = "Page Down", .sym = c.XKB_KEY_Page_Down },
        .{ .qt = "Home", .sym = c.XKB_KEY_Home },
        .{ .qt = "End", .sym = c.XKB_KEY_End },
        .{ .qt = "Left", .sym = c.XKB_KEY_Left },
        .{ .qt = "Right", .sym = c.XKB_KEY_Right },
        .{ .qt = "Up", .sym = c.XKB_KEY_Up },
        .{ .qt = "Down", .sym = c.XKB_KEY_Down },
        .{ .qt = "Print", .sym = c.XKB_KEY_Print },
        .{ .qt = "PrtSc", .sym = c.XKB_KEY_Print },
        .{ .qt = "Pause", .sym = c.XKB_KEY_Pause },
        .{ .qt = "SysReq", .sym = c.XKB_KEY_Sys_Req },
        .{ .qt = "Menu", .sym = c.XKB_KEY_Menu },
        .{ .qt = "Volume Up", .sym = c.XKB_KEY_XF86AudioRaiseVolume },
        .{ .qt = "Volume Down", .sym = c.XKB_KEY_XF86AudioLowerVolume },
        .{ .qt = "Volume Mute", .sym = c.XKB_KEY_XF86AudioMute },
        .{ .qt = "Media Play", .sym = c.XKB_KEY_XF86AudioPlay },
        .{ .qt = "Media Pause", .sym = c.XKB_KEY_XF86AudioPause },
        .{ .qt = "Media Stop", .sym = c.XKB_KEY_XF86AudioStop },
        .{ .qt = "Media Next", .sym = c.XKB_KEY_XF86AudioNext },
        .{ .qt = "Media Previous", .sym = c.XKB_KEY_XF86AudioPrev },
        .{ .qt = "Monitor Brightness Up", .sym = c.XKB_KEY_XF86MonBrightnessUp },
        .{ .qt = "Monitor Brightness Down", .sym = c.XKB_KEY_XF86MonBrightnessDown },
    };
    for (aliases) |a| {
        if (std.ascii.eqlIgnoreCase(name, a.qt)) return a.sym;
    }

    var buf: [64]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const sym = c.xkb_keysym_from_name(@ptrCast(&buf), c.XKB_KEYSYM_CASE_INSENSITIVE);
    return if (sym == c.XKB_KEY_NoSymbol) null else sym;
}

pub const KeyCombo = struct {
    evdev: u16,
    shift: bool = false,
    altgr: bool = false,
};

pub fn applyKeystateEvent(locks: *keyboard.Locks, key: u32, state: u32) void {
    const locked = state == 2;
    switch (key) {
        0 => locks.caps = locked,
        1 => locks.num = locked,
        2 => locks.scroll = locked,
        else => {},
    }
}

pub fn computeLockToggles(wanted: keyboard.Locks, current: keyboard.Locks, buf: *[3]u16) []const u16 {
    var n: usize = 0;
    if (wanted.caps != current.caps) {
        buf[n] = keyboard.KEY_CAPSLOCK;
        n += 1;
    }
    if (wanted.num != current.num) {
        buf[n] = keyboard.KEY_NUMLOCK;
        n += 1;
    }
    if (wanted.scroll != current.scroll) {
        buf[n] = keyboard.KEY_SCROLLLOCK;
        n += 1;
    }
    return buf[0..n];
}

pub fn keymapFromFd(gpa: Allocator, fd: c_int, size: usize) keyboard.Error!keyboard.Keymap {
    if (fd < 0 or size == 0 or size > 4 * 1024 * 1024) return error.XkbKeymap;
    const buf = try gpa.allocSentinel(u8, size, 0);
    defer gpa.free(buf);
    var off: usize = 0;
    while (off < size) {
        const n = c.pread(fd, buf.ptr + off, size - off, @intCast(off));
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            return error.XkbKeymap;
        }
        if (n == 0) break;
        off += @intCast(n);
    }
    buf[off] = 0;
    const text = std.mem.sliceTo(buf[0..off :0], 0);
    return keyboard.Keymap.fromString(text);
}

pub const KeyInjector = struct {
    keymap: keyboard.Keymap,
    state: keyboard.State,
    decoder: translate.KeyDecoder = .{},
    utf16: keyboard.Utf16Decoder = .{},
    eis_keymap_serial: u32 = 0,
    shift_mask: u32 = 0,
    altgr_mask: u32 = 0,
    has_altgr: bool = false,

    pub fn initFromNames(names: keyboard.Names) keyboard.Error!KeyInjector {
        var km = try keyboard.Keymap.fromNames(names);
        errdefer km.deinit();
        return initFromKeymap(km, 0);
    }

    pub fn initFromFd(gpa: Allocator, fd: c_int, size: usize, serial: u32) keyboard.Error!KeyInjector {
        var km = try keymapFromFd(gpa, fd, size);
        errdefer km.deinit();
        return initFromKeymap(km, serial);
    }

    pub fn initFromEisOrNames(gpa: Allocator, eis_client: *const eis.Client, fallback_names: keyboard.Names) keyboard.Error!KeyInjector {
        if (eis_client.keymap_fd >= 0 and eis_client.keymap_size > 0) {
            if (initFromFd(gpa, eis_client.keymap_fd, eis_client.keymap_size, eis_client.keymap_serial)) |inj| {
                return inj;
            } else |err| {
                log.warn("failed to compile EIS keymap fd ({t}); falling back to RMLVO", .{err});
            }
        }
        return initFromNames(fallback_names);
    }

    fn initFromKeymap(km: keyboard.Keymap, serial: u32) keyboard.Error!KeyInjector {
        var self = KeyInjector{
            .keymap = km,
            .state = undefined,
            .eis_keymap_serial = serial,
        };
        self.state = try keyboard.State.init(&self.keymap);
        self.refreshModMasks();
        return self;
    }

    pub fn deinit(self: *KeyInjector) void {
        self.state.deinit();
        self.keymap.deinit();
    }

    pub fn syncKeymap(self: *KeyInjector, gpa: Allocator, eis_client: *const eis.Client) void {
        if (eis_client.keymap_fd < 0 or eis_client.keymap_size == 0) return;
        if (eis_client.keymap_serial == self.eis_keymap_serial) return;
        const km = keymapFromFd(gpa, eis_client.keymap_fd, eis_client.keymap_size) catch |err| {
            log.warn("failed to reload EIS keymap ({t})", .{err});
            return;
        };
        var new_state = keyboard.State.init(&km) catch {
            var tmp = km;
            tmp.deinit();
            return;
        };
        const old_down = self.state.down;
        self.state.deinit();
        self.keymap.deinit();
        self.keymap = km;
        new_state.keymap = &self.keymap;
        self.state = new_state;
        self.state.down = old_down;
        self.eis_keymap_serial = eis_client.keymap_serial;
        self.refreshModMasks();
    }

    pub fn syncModifiersFromEis(self: *KeyInjector, mods: eis.Modifiers) void {
        _ = c.xkb_state_update_mask(
            self.state.state,
            mods.depressed,
            mods.latched,
            mods.locked,
            0,
            0,
            mods.group,
        );
        self.refreshModMasks();
    }

    fn refreshModMasks(self: *KeyInjector) void {
        self.state.keymap = &self.keymap;
        self.shift_mask = probeModifierMask(self.keymap.keymap, KEY_LEFTSHIFT);
        const group = c.xkb_state_serialize_layout(self.state.state, c.XKB_STATE_LAYOUT_EFFECTIVE);
        var syms: [*c]const c.xkb_keysym_t = undefined;
        const n = c.xkb_keymap_key_get_syms_by_level(self.keymap.keymap, KEY_RIGHTALT + 8, group, 0, &syms);
        if (n == 1 and syms[0] == c.XKB_KEY_ISO_Level3_Shift) {
            self.altgr_mask = probeModifierMask(self.keymap.keymap, KEY_RIGHTALT);
            self.has_altgr = self.altgr_mask != 0;
        } else {
            self.altgr_mask = 0;
            self.has_altgr = false;
        }
    }

    pub fn onScancode(
        self: *KeyInjector,
        eis_client: anytype,
        code: u8,
        flags: u8,
        shortcut_filter: ?*const ShortcutFilter,
    ) bool {
        self.state.keymap = &self.keymap;
        const ev = self.decoder.decode(code, flags) orelse return false;
        const change = self.state.key(ev.evdev, ev.pressed) orelse return false;
        if (change.repeat) {
            if (shortcut_filter) |sf| {
                const mods = modsFromBindMods(self.state.bindMods());
                const l1 = self.keymap.levelOneSym(ev.evdev);
                const eff = self.state.keysym(ev.evdev);
                if (!sf.allowRepeat(l1, mods) or (eff != l1 and !sf.allowRepeat(eff, mods))) {
                    return false;
                }
            }
            eis_client.key(ev.evdev, false);
            eis_client.key(ev.evdev, true);
            return true;
        }
        eis_client.key(ev.evdev, ev.pressed);
        return true;
    }

    pub fn onUnicode(self: *KeyInjector, eis_client: anytype, code_unit: u16, release: bool) bool {
        if (release) return false;
        const cp = self.utf16.feed(code_unit) orelse return false;
        self.typeCodepoint(eis_client, cp);
        return true;
    }

    pub fn tapKey(self: *KeyInjector, eis_client: anytype, evdev: u16) void {
        _ = self;
        eis_client.key(evdev, true);
        eis_client.key(evdev, false);
    }

    pub fn findKeyForCodepoint(self: *const KeyInjector, cp: u21) ?KeyCombo {
        const sym = c.xkb_utf32_to_keysym(cp);
        if (sym == c.XKB_KEY_NoSymbol) return null;
        return self.findKeyForKeysym(sym);
    }

    pub fn findKeyForKeysym(self: *const KeyInjector, target_sym: u32) ?KeyCombo {
        if (target_sym == c.XKB_KEY_NoSymbol) return null;
        const km = self.keymap.keymap;
        const group = c.xkb_state_serialize_layout(self.state.state, c.XKB_STATE_LAYOUT_EFFECTIVE);
        const lo = c.xkb_keymap_min_keycode(km);
        const hi = c.xkb_keymap_max_keycode(km);

        for ([_]bool{ false, true }) |allow_keypad| {
            var kc: c.xkb_keycode_t = lo;
            while (kc <= hi) : (kc += 1) {
                if (kc < 8) continue;
                const evdev: u32 = kc - 8;
                if (evdev >= keyboard.max_keys) break;
                const is_kp = isKeypadEvdev(@intCast(evdev));
                if (is_kp != allow_keypad) continue;

                const nlevels = c.xkb_keymap_num_levels_for_key(km, kc, group);
                const max_lv: u32 = @min(nlevels, 4);
                var lv: u32 = 0;
                while (lv < max_lv) : (lv += 1) {
                    var syms: [*c]const c.xkb_keysym_t = undefined;
                    const nsyms = c.xkb_keymap_key_get_syms_by_level(km, kc, group, lv, &syms);
                    if (nsyms != 1 or syms[0] != target_sym) continue;

                    var masks: [16]c.xkb_mod_mask_t = undefined;
                    const nmasks = c.xkb_keymap_key_get_mods_for_level(km, kc, group, lv, &masks, masks.len);
                    for (masks[0..nmasks]) |m| {
                        if (m == 0) return .{ .evdev = @intCast(evdev), .shift = false, .altgr = false };
                        if (self.shift_mask != 0 and m == self.shift_mask) {
                            return .{ .evdev = @intCast(evdev), .shift = true, .altgr = false };
                        }
                        if (self.has_altgr and m == self.altgr_mask) {
                            return .{ .evdev = @intCast(evdev), .shift = false, .altgr = true };
                        }
                        if (self.has_altgr and self.shift_mask != 0 and m == (self.shift_mask | self.altgr_mask)) {
                            return .{ .evdev = @intCast(evdev), .shift = true, .altgr = true };
                        }
                    }
                }
                if (kc == std.math.maxInt(c.xkb_keycode_t)) break;
            }
        }
        return null;
    }

    pub fn typeCodepoint(self: *KeyInjector, eis_client: anytype, cp: u21) void {
        self.state.keymap = &self.keymap;
        if (self.findKeyForCodepoint(cp)) |raw_combo| {
            var combo = raw_combo;
            const sym = c.xkb_utf32_to_keysym(cp);
            if (self.state.locks().caps and c.xkb_keysym_to_lower(sym) != c.xkb_keysym_to_upper(sym)) {
                combo.shift = !combo.shift;
            }
            self.injectCombo(eis_client, combo);
            return;
        }
        const EisT = switch (@typeInfo(@TypeOf(eis_client))) {
            .pointer => |p| p.child,
            else => @TypeOf(eis_client),
        };
        if (@hasDecl(EisT, "hasText") and eis_client.hasText()) {
            const sym = c.xkb_utf32_to_keysym(cp);
            if (sym != c.XKB_KEY_NoSymbol and @hasDecl(EisT, "textKeysym")) {
                if (eis_client.textKeysym(sym, true) and eis_client.textKeysym(sym, false)) return;
            }
            if (@hasDecl(EisT, "textUtf8")) {
                var utf8_buf: [4]u8 = undefined;
                if (std.unicode.utf8Encode(cp, &utf8_buf)) |n| {
                    if (eis_client.textUtf8(utf8_buf[0..n])) return;
                } else |_| {}
            }
        }
        self.injectCtrlShiftU(eis_client, cp);
    }

    fn injectCombo(self: *KeyInjector, eis_client: anytype, combo: KeyCombo) void {
        const lshift_was = self.state.down.isSet(KEY_LEFTSHIFT);
        const rshift_was = self.state.down.isSet(KEY_RIGHTSHIFT);
        const shift_was = lshift_was or rshift_was;
        const altgr_was = self.state.down.isSet(KEY_RIGHTALT);

        if (combo.shift and !shift_was) {
            eis_client.key(KEY_LEFTSHIFT, true);
        } else if (!combo.shift and shift_was) {
            if (lshift_was) eis_client.key(KEY_LEFTSHIFT, false);
            if (rshift_was) eis_client.key(KEY_RIGHTSHIFT, false);
        }

        if (combo.altgr and !altgr_was) {
            eis_client.key(KEY_RIGHTALT, true);
        } else if (!combo.altgr and altgr_was) {
            eis_client.key(KEY_RIGHTALT, false);
        }

        eis_client.key(combo.evdev, true);
        eis_client.key(combo.evdev, false);

        if (combo.altgr and !altgr_was) {
            eis_client.key(KEY_RIGHTALT, false);
        } else if (!combo.altgr and altgr_was) {
            eis_client.key(KEY_RIGHTALT, true);
        }

        if (combo.shift and !shift_was) {
            eis_client.key(KEY_LEFTSHIFT, false);
        } else if (!combo.shift and shift_was) {
            if (lshift_was) eis_client.key(KEY_LEFTSHIFT, true);
            if (rshift_was) eis_client.key(KEY_RIGHTSHIFT, true);
        }
    }

    fn injectCtrlShiftU(self: *KeyInjector, eis_client: anytype, cp: u21) void {
        const lctrl_was = self.state.down.isSet(KEY_LEFTCTRL);
        const rctrl_was = self.state.down.isSet(KEY_RIGHTCTRL);
        const lshift_was = self.state.down.isSet(KEY_LEFTSHIFT);
        const rshift_was = self.state.down.isSet(KEY_RIGHTSHIFT);

        const u_evdev: u16 = if (self.findKeyForCodepoint('u')) |k| k.evdev else KEY_U;

        if (!lctrl_was and !rctrl_was) eis_client.key(KEY_LEFTCTRL, true);
        if (!lshift_was and !rshift_was) eis_client.key(KEY_LEFTSHIFT, true);
        eis_client.key(u_evdev, true);
        eis_client.key(u_evdev, false);
        if (!lshift_was and !rshift_was) eis_client.key(KEY_LEFTSHIFT, false);
        if (!lctrl_was and !rctrl_was) eis_client.key(KEY_LEFTCTRL, false);

        if (lctrl_was) eis_client.key(KEY_LEFTCTRL, false);
        if (rctrl_was) eis_client.key(KEY_RIGHTCTRL, false);

        var hex_buf: [8]u8 = undefined;
        const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{cp}) catch return;
        for (hex) |ch| {
            if (self.findKeyForCodepoint(ch)) |combo| {
                self.injectCombo(eis_client, combo);
            } else if (fallbackHexEvdev(ch)) |ev| {
                eis_client.key(ev, true);
                eis_client.key(ev, false);
            }
        }

        if (lshift_was) eis_client.key(KEY_LEFTSHIFT, false);
        if (rshift_was) eis_client.key(KEY_RIGHTSHIFT, false);
        eis_client.key(keyboard.KEY_ENTER, true);
        eis_client.key(keyboard.KEY_ENTER, false);
        if (lshift_was) eis_client.key(KEY_LEFTSHIFT, true);
        if (rshift_was) eis_client.key(KEY_RIGHTSHIFT, true);

        if (lctrl_was) eis_client.key(KEY_LEFTCTRL, true);
        if (rctrl_was) eis_client.key(KEY_RIGHTCTRL, true);
    }

    pub fn syncLocks(
        self: *KeyInjector,
        eis_client: anytype,
        wanted_locks: keyboard.Locks,
        current_locks: ?keyboard.Locks,
    ) void {
        self.state.keymap = &self.keymap;
        const cur = current_locks orelse self.state.locks();
        var buf: [3]u16 = undefined;
        const toggles = computeLockToggles(wanted_locks, cur, &buf);
        for (toggles) |ev| {
            eis_client.key(ev, true);
            eis_client.key(ev, false);
            _ = self.state.key(ev, true);
            _ = self.state.key(ev, false);
        }
    }

    pub fn onSync(self: *KeyInjector, eis_client: anytype, toggles: u8, current_locks: ?keyboard.Locks) void {
        self.releaseAll(eis_client);
        self.syncLocks(eis_client, .{
            .caps = toggles & fastpath.sync_caps_lock != 0,
            .num = toggles & fastpath.sync_num_lock != 0,
            .scroll = toggles & fastpath.sync_scroll_lock != 0,
        }, current_locks);
    }

    pub fn releaseAll(self: *KeyInjector, eis_client: anytype) void {
        self.state.keymap = &self.keymap;
        const s = self.state.releaseAll() catch return;
        var it = s.released.iterator(.{});
        while (it.next()) |k| {
            eis_client.key(@intCast(k), false);
        }
    }

    pub fn locks(self: *const KeyInjector) keyboard.Locks {
        return self.state.locks();
    }

    pub fn lockSupport(self: *const KeyInjector) keyboard.Locks {
        return self.state.lockSupport();
    }

    pub fn pressedCount(self: *const KeyInjector) usize {
        return self.state.down.count();
    }
};

fn probeModifierMask(km: *c.struct_xkb_keymap, evdev: u16) u32 {
    const st = c.xkb_state_new(km) orelse return 0;
    defer c.xkb_state_unref(st);
    _ = c.xkb_state_update_key(st, evdev + 8, c.XKB_KEY_DOWN);
    return c.xkb_state_serialize_mods(st, c.XKB_STATE_MODS_DEPRESSED);
}

fn isKeypadEvdev(evdev: u16) bool {
    return (evdev >= 71 and evdev <= 83) or evdev == 55 or evdev == 96 or evdev == 98 or evdev == 117 or evdev == 121;
}

fn fallbackHexEvdev(ch: u8) ?u16 {
    return switch (ch) {
        '1'...'9' => 2 + @as(u16, ch - '1'),
        '0' => 11,
        'a' => 30,
        'b' => 48,
        'c' => 46,
        'd' => 32,
        'e' => 18,
        'f' => 33,
        else => null,
    };
}

const testing = std.testing;
var test_seq = std.atomic.Value(u32).init(1);

fn makeTempDir(buf: *[128]u8, tag: []const u8) ![:0]const u8 {
    const seq = test_seq.fetchAdd(1, .monotonic);
    const p = try std.fmt.bufPrintSentinel(buf, "/tmp/omastation-kkbd-{d}-{d}-{s}", .{ c.getpid(), seq, tag }, 0);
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

const KeyStroke = struct { evdev: u32, pressed: bool };

const RecordingEis = struct {
    events: [128]KeyStroke = undefined,
    len: usize = 0,

    pub fn key(self: *RecordingEis, evdev: u32, pressed: bool) void {
        if (self.len < self.events.len) {
            self.events[self.len] = .{ .evdev = evdev, .pressed = pressed };
            self.len += 1;
        }
    }

    pub fn slice(self: *const RecordingEis) []const KeyStroke {
        return self.events[0..self.len];
    }

    pub fn clear(self: *RecordingEis) void {
        self.len = 0;
    }
};

test "kde keyboard: kxkbrc layout matching finds exact layout and variant" {
    const content =
        \\[Layout]
        \\LayoutList=us,de,fr
        \\VariantList=,nodeadkeys,oss
        \\Options=ctrl:nocaps
        \\Model=pc105
        \\Use=true
        \\
    ;
    const sess = sessionFromKxkbrc(content);
    try testing.expectEqualStrings("us,de,fr", sess.layout);
    try testing.expectEqualStrings(",nodeadkeys,oss", sess.variant);
    try testing.expectEqualStrings("ctrl:nocaps", sess.options);
    try testing.expectEqualStrings("pc105", sess.model);

    try testing.expectEqual(@as(?u32, 0), findInKxkbrc(content, "us", ""));
    try testing.expectEqual(@as(?u32, 1), findInKxkbrc(content, "de", "nodeadkeys"));
    try testing.expectEqual(@as(?u32, 2), findInKxkbrc(content, "fr", "oss"));
    try testing.expectEqual(@as(?u32, null), findInKxkbrc(content, "de", ""));
    try testing.expectEqual(@as(?u32, null), findInKxkbrc(content, "es", ""));
}

test "kde keyboard: kxkbrc append aligns VariantList and sets Use=true" {
    const orig =
        \\# User keyboard settings
        \\[Layout]
        \\LayoutList=us,gb
        \\VariantList=
        \\Options=ctrl:nocaps
        \\Use=false
        \\
    ;
    const res = try ensureLayoutInKxkbrc(testing.allocator, orig, "fr", "oss");
    defer testing.allocator.free(res.content);

    try testing.expectEqual(@as(u32, 2), res.index);
    try testing.expectEqualStrings("us,gb,fr", ini.get(res.content, "Layout", "LayoutList").?);
    try testing.expectEqualStrings(",,oss", ini.get(res.content, "Layout", "VariantList").?);
    try testing.expectEqualStrings("true", ini.get(res.content, "Layout", "Use").?);
    try testing.expectEqualStrings("ctrl:nocaps", ini.get(res.content, "Layout", "Options").?);
    try testing.expect(std.mem.indexOf(u8, res.content, "# User keyboard settings") != null);
}

test "kde keyboard: LayoutManager adds layout, backs up, restores losslessly, and recovers stale backup" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "kxkbrc");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kxkbrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kxkbrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-kbd-restore", .{dir}, 0);

    const orig = "# original\n[Layout]\nLayoutList=us\nVariantList=\nUse=true\n";
    try ini.writeAtomic(kxkbrc, orig);

    var mgr = try LayoutManager.init(testing.allocator, kxkbrc, backup);
    defer mgr.deinit();
    try testing.expectEqual(ApplyOutcome.unchanged, try mgr.applyClientLayout(null, 0));
    try testing.expectEqual(ApplyOutcome.added_and_switched, try mgr.applyClientLayout(null, 0x00000407));
    try testing.expect(ini.hasBackup(backup));

    const during = (try ini.readFile(testing.allocator, kxkbrc)).?;
    defer testing.allocator.free(during);
    try testing.expectEqualStrings("us,de", ini.get(during, "Layout", "LayoutList").?);
    try testing.expectEqualStrings(",", ini.get(during, "Layout", "VariantList").?);

    mgr.restore(null);
    try testing.expect(!ini.hasBackup(backup));
    const after = (try ini.readFile(testing.allocator, kxkbrc)).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(orig, after);

    {
        var crashed = try LayoutManager.init(testing.allocator, kxkbrc, backup);
        defer crashed.deinit();
        try testing.expectEqual(ApplyOutcome.added_and_switched, try crashed.applyClientLayout(null, 0x0000040C));
    }
    try testing.expect(ini.hasBackup(backup));
    try testing.expect(removeStale(testing.allocator, kxkbrc, backup, null));
    try testing.expect(!removeStale(testing.allocator, kxkbrc, backup, null));
    const recovered = (try ini.readFile(testing.allocator, kxkbrc)).?;
    defer testing.allocator.free(recovered);
    try testing.expectEqualStrings(orig, recovered);
}

test "kde keyboard: LayoutManager restores absent kxkbrc by deleting created file" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "kxkbrc-absent");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kxkbrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kxkbrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-kbd-restore", .{dir}, 0);

    var mgr = try LayoutManager.init(testing.allocator, kxkbrc, backup);
    defer mgr.deinit();
    try testing.expectEqual(ApplyOutcome.added_and_switched, try mgr.applyClientLayout(null, 0x00020409));
    const during = (try ini.readFile(testing.allocator, kxkbrc)).?;
    defer testing.allocator.free(during);
    try testing.expectEqualStrings("us", ini.get(during, "Layout", "LayoutList").?);
    try testing.expectEqualStrings("intl", ini.get(during, "Layout", "VariantList").?);

    mgr.restore(null);
    try testing.expectEqual(@as(?[]u8, null), try ini.readFile(testing.allocator, kxkbrc));
}

test "kde keyboard: findLayoutIndex matches KWin getLayoutsList entries" {
    const gpa = testing.allocator;
    const entries = try gpa.alloc(LayoutEntry, 3);
    entries[0] = .{ .short_name = try gpa.dupe(u8, "us"), .variant = try gpa.dupe(u8, ""), .long_name = try gpa.dupe(u8, "English (US)") };
    entries[1] = .{ .short_name = try gpa.dupe(u8, "de"), .variant = try gpa.dupe(u8, ""), .long_name = try gpa.dupe(u8, "German") };
    entries[2] = .{ .short_name = try gpa.dupe(u8, "us"), .variant = try gpa.dupe(u8, "dvorak"), .long_name = try gpa.dupe(u8, "English (Dvorak)") };
    defer freeLayoutsList(gpa, entries);

    try testing.expectEqual(@as(?u32, 0), findLayoutIndex(entries, "us", ""));
    try testing.expectEqual(@as(?u32, 1), findLayoutIndex(entries, "de", ""));
    try testing.expectEqual(@as(?u32, 2), findLayoutIndex(entries, "us", "dvorak"));
    try testing.expectEqual(@as(?u32, null), findLayoutIndex(entries, "fr", ""));
}

test "kde keyboard: kcminputrc NumLock parsing (0, 1, 2, missing)" {
    try testing.expect(numlockByDefaultFromContent("[Keyboard]\nNumLock=0\n"));
    try testing.expect(!numlockByDefaultFromContent("[Keyboard]\nNumLock=1\n"));
    try testing.expect(!numlockByDefaultFromContent("[Keyboard]\nNumLock=2\n"));
    try testing.expect(!numlockByDefaultFromContent("[Keyboard]\nKeyRepeat=repeat\n"));
    try testing.expect(!numlockByDefaultFromContent(""));
}

test "kde keyboard: RepeatConfig suppresses and restores KeyRepeat across repeat, accent, unset, absent, and stale" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "repeat");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const rc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kcminputrc", .{dir}, 0);
    const bak = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-repeat-restore", .{dir}, 0);

    {
        var rep = try RepeatConfig.init(testing.allocator, rc, bak);
        defer rep.deinit();
        try testing.expect(!rep.numlockByDefault());
        try testing.expect(try rep.suppressHostRepeat(null));
        const mid = (try ini.readFile(testing.allocator, rc)).?;
        defer testing.allocator.free(mid);
        try testing.expectEqualStrings("nothing", ini.get(mid, "Keyboard", "KeyRepeat").?);
        rep.restoreHostRepeat(null);
        try testing.expectEqual(@as(?[]u8, null), try ini.readFile(testing.allocator, rc));
    }

    try ini.writeAtomic(rc, "[Keyboard]\nNumLock=0\n");
    {
        var rep = try RepeatConfig.init(testing.allocator, rc, bak);
        defer rep.deinit();
        try testing.expect(rep.numlockByDefault());
        try testing.expect(try rep.suppressHostRepeat(null));
        rep.restoreHostRepeat(null);
        const after = (try ini.readFile(testing.allocator, rc)).?;
        defer testing.allocator.free(after);
        try testing.expectEqual(@as(?[]const u8, null), ini.get(after, "Keyboard", "KeyRepeat"));
        try testing.expectEqualStrings("0", ini.get(after, "Keyboard", "NumLock").?);
    }

    try ini.writeAtomic(rc, "[Keyboard]\nKeyRepeat=accent\nRepeatRate=30\n");
    {
        var crashed = try RepeatConfig.init(testing.allocator, rc, bak);
        defer crashed.deinit();
        try testing.expect(try crashed.suppressHostRepeat(null));
    }
    try testing.expect(removeStaleRepeat(testing.allocator, rc, bak, null));
    try testing.expect(!removeStaleRepeat(testing.allocator, rc, bak, null));
    const recovered = (try ini.readFile(testing.allocator, rc)).?;
    defer testing.allocator.free(recovered);
    try testing.expectEqualStrings("accent", ini.get(recovered, "Keyboard", "KeyRepeat").?);
    try testing.expectEqualStrings("30", ini.get(recovered, "Keyboard", "RepeatRate").?);

    try ini.writeAtomic(rc, "[Keyboard]\nKeyRepeat=nothing\n");
    {
        var rep = try RepeatConfig.init(testing.allocator, rc, bak);
        defer rep.deinit();
        try testing.expect(!try rep.suppressHostRepeat(null));
        try testing.expect(!ini.hasBackup(bak));
    }
}

test "kde keyboard: kglobalshortcutsrc parsing (modifiers, multi-entry, escapes, none, FriendlyName)" {
    const src =
        \\[kwin]
        \\_k_friendly_name=KWin
        \\Close Window=Alt+F4,Alt+F4,Close Window
        \\Walk Through Windows=Alt+Tab\tMeta+Tab,Alt+Tab,Walk Through Windows
        \\Walk Through Windows (Reverse)=Alt+Shift+Backtab,Alt+Shift+Backtab,Walk Through Windows (Reverse)
        \\Switch Desktops=Meta+1; Meta+2,none,Switch Desktops
        \\Kill Session=Ctrl+Alt+Delete,Ctrl+Alt+Del,Kill Session
        \\Screenshot=Meta+Shift+S,Meta+Shift+S,Screenshot
        \\Take Full=Print,Print,Print Screen
        \\Comma Bind=Meta+\,,Meta+\,,Bind Comma
        \\Plus Bind=Meta++,Meta++,Bind Plus
        \\Disabled Bind=none,Meta+Q,Disabled
        \\Bare Mod=Meta,Meta,Launcher
        \\
        \\[kwin][FriendlyName]
        \\Close Window=Meta+Z,Meta+Z,Ignored Metadata
        \\
        \\[services][org.kde.konsole.desktop]
        \\_launch=Ctrl+Alt+T
        \\
    ;
    var sf = try ShortcutFilter.parse(testing.allocator, src);
    defer sf.deinit(testing.allocator);

    try testing.expect(!sf.allowRepeat(c.XKB_KEY_F4, mod_alt));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Tab, mod_alt));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Tab, mod_meta));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_ISO_Left_Tab, mod_alt | mod_shift));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Tab, mod_alt | mod_shift));
    try testing.expect(!sf.allowRepeat('1', mod_meta));
    try testing.expect(!sf.allowRepeat('2', mod_meta));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Delete, mod_ctrl | mod_alt));
    try testing.expect(!sf.allowRepeat('s', mod_meta | mod_shift));
    try testing.expect(!sf.allowRepeat('S', mod_meta | mod_shift));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Print, 0));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_comma, mod_meta));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_plus, mod_meta));
    try testing.expect(!sf.allowRepeat('t', mod_ctrl | mod_alt));

    try testing.expect(sf.allowRepeat('a', 0));
    try testing.expect(sf.allowRepeat('s', mod_shift));
    try testing.expect(sf.allowRepeat(c.XKB_KEY_BackSpace, 0));
    try testing.expect(sf.allowRepeat(c.XKB_KEY_Left, 0));
    try testing.expect(sf.allowRepeat('q', mod_meta));
    try testing.expect(sf.allowRepeat('z', mod_meta));
}

test "kde keyboard: KeyInjector scancode translation, repeat filtering, and releaseAll" {
    var sf = try ShortcutFilter.parse(testing.allocator, "[kwin]\nClose=Alt+F4,Alt+F4,Close\n");
    defer sf.deinit(testing.allocator);

    var inj = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer inj.deinit();
    var rec: RecordingEis = .{};

    try testing.expect(inj.onScancode(&rec, 0x1E, 0, &sf));
    try testing.expectEqual(@as(usize, 1), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = true }, rec.events[0]);

    try testing.expect(inj.onScancode(&rec, 0x1E, 0, &sf));
    try testing.expectEqual(@as(usize, 3), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = false }, rec.events[1]);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = true }, rec.events[2]);

    try testing.expect(inj.onScancode(&rec, 0x1E, fastpath.kbd_release, &sf));
    try testing.expectEqual(@as(usize, 0), inj.pressedCount());

    rec.clear();
    try testing.expect(inj.onScancode(&rec, 0x38, 0, &sf));
    try testing.expect(inj.onScancode(&rec, 0x3E, 0, &sf));
    try testing.expectEqual(@as(usize, 2), rec.len);
    try testing.expect(!inj.onScancode(&rec, 0x3E, 0, &sf));
    try testing.expectEqual(@as(usize, 2), rec.len);

    rec.clear();
    inj.releaseAll(&rec);
    try testing.expectEqual(@as(usize, 2), rec.len);
    try testing.expect(!rec.events[0].pressed and !rec.events[1].pressed);
    try testing.expectEqual(@as(usize, 0), inj.pressedCount());
}

test "kde keyboard: active-keymap codepoint lookup (ASCII, shifted, punctuation, AltGr on DE/US-intl)" {
    var us = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer us.deinit();

    const ca = us.findKeyForCodepoint('a').?;
    try testing.expectEqual(@as(u16, 30), ca.evdev);
    try testing.expect(!ca.shift and !ca.altgr);

    const cA = us.findKeyForCodepoint('A').?;
    try testing.expectEqual(@as(u16, 30), cA.evdev);
    try testing.expect(cA.shift and !cA.altgr);

    const cBang = us.findKeyForCodepoint('!').?;
    try testing.expectEqual(@as(u16, 2), cBang.evdev);
    try testing.expect(cBang.shift and !cBang.altgr);

    const cAt = us.findKeyForCodepoint('@').?;
    try testing.expectEqual(@as(u16, 3), cAt.evdev);
    try testing.expect(cAt.shift and !cAt.altgr);

    try testing.expectEqual(@as(?KeyCombo, null), us.findKeyForCodepoint(0x20AC));

    var de = try KeyInjector.initFromNames(.{ .layout = "de" });
    defer de.deinit();
    const euro = de.findKeyForCodepoint(0x20AC).?;
    try testing.expectEqual(@as(u16, 18), euro.evdev);
    try testing.expect(!euro.shift and euro.altgr);

    var us_intl = try KeyInjector.initFromNames(.{ .layout = "us", .variant = "intl" });
    defer us_intl.deinit();
    const e_acute = us_intl.findKeyForCodepoint(0x00E9).?;
    try testing.expect(e_acute.altgr and !e_acute.shift);
    const E_acute = us_intl.findKeyForCodepoint(0x00C9).?;
    try testing.expect(E_acute.altgr and E_acute.shift);
}

test "kde keyboard: typeCodepoint fast path adjusts and restores Shift/AltGr cleanly" {
    var de = try KeyInjector.initFromNames(.{ .layout = "de" });
    defer de.deinit();
    var rec: RecordingEis = .{};

    de.typeCodepoint(&rec, 0x20AC);
    try testing.expectEqual(@as(usize, 4), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_RIGHTALT, .pressed = true }, rec.events[0]);
    try testing.expectEqual(KeyStroke{ .evdev = 18, .pressed = true }, rec.events[1]);
    try testing.expectEqual(KeyStroke{ .evdev = 18, .pressed = false }, rec.events[2]);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_RIGHTALT, .pressed = false }, rec.events[3]);

    rec.clear();
    de.typeCodepoint(&rec, 'A');
    try testing.expectEqual(@as(usize, 4), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTSHIFT, .pressed = true }, rec.events[0]);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = true }, rec.events[1]);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = false }, rec.events[2]);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTSHIFT, .pressed = false }, rec.events[3]);
}

test "kde keyboard: onUnicode decodes UTF-16 surrogate pair (U+1F600) and injects Ctrl+Shift+U hex sequence" {
    var us = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer us.deinit();
    var rec: RecordingEis = .{};

    try testing.expect(!us.onUnicode(&rec, 'a', true));
    try testing.expectEqual(@as(usize, 0), rec.len);

    try testing.expect(!us.onUnicode(&rec, 0xD83D, false));
    try testing.expectEqual(@as(usize, 0), rec.len);
    try testing.expect(us.onUnicode(&rec, 0xDE00, false));

    const expected = [_]KeyStroke{
        .{ .evdev = KEY_LEFTCTRL, .pressed = true },
        .{ .evdev = KEY_LEFTSHIFT, .pressed = true },
        .{ .evdev = KEY_U, .pressed = true },
        .{ .evdev = KEY_U, .pressed = false },
        .{ .evdev = KEY_LEFTSHIFT, .pressed = false },
        .{ .evdev = KEY_LEFTCTRL, .pressed = false },
        .{ .evdev = 2, .pressed = true },
        .{ .evdev = 2, .pressed = false },
        .{ .evdev = 33, .pressed = true },
        .{ .evdev = 33, .pressed = false },
        .{ .evdev = 7, .pressed = true },
        .{ .evdev = 7, .pressed = false },
        .{ .evdev = 11, .pressed = true },
        .{ .evdev = 11, .pressed = false },
        .{ .evdev = 11, .pressed = true },
        .{ .evdev = 11, .pressed = false },
        .{ .evdev = keyboard.KEY_ENTER, .pressed = true },
        .{ .evdev = keyboard.KEY_ENTER, .pressed = false },
    };
    try testing.expectEqualSlices(KeyStroke, &expected, rec.slice());
}

test "kde keyboard: lock sync delta toggles only mismatched lock keys and keystate events update locks" {
    var buf: [3]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{}, computeLockToggles(.{ .caps = true, .num = false, .scroll = true }, .{ .caps = true, .num = false, .scroll = true }, &buf));
    try testing.expectEqualSlices(u16, &.{ keyboard.KEY_CAPSLOCK, keyboard.KEY_SCROLLLOCK }, computeLockToggles(.{ .caps = true, .num = true, .scroll = false }, .{ .caps = false, .num = true, .scroll = true }, &buf));

    var locks: keyboard.Locks = .{};
    applyKeystateEvent(&locks, 0, 2);
    applyKeystateEvent(&locks, 1, 2);
    applyKeystateEvent(&locks, 2, 0);
    try testing.expect(locks.caps and locks.num and !locks.scroll);

    var inj = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer inj.deinit();
    var rec: RecordingEis = .{};
    _ = inj.onScancode(&rec, 0x1E, 0, null);
    rec.clear();
    inj.onSync(&rec, fastpath.sync_num_lock, .{ .caps = true, .num = false, .scroll = false });
    try testing.expectEqual(@as(usize, 5), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = false }, rec.events[0]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_CAPSLOCK, .pressed = true }, rec.events[1]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_CAPSLOCK, .pressed = false }, rec.events[2]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_NUMLOCK, .pressed = true }, rec.events[3]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_NUMLOCK, .pressed = false }, rec.events[4]);
}

test "kde keyboard: keymapFromFd compiles XKB keymap from memfd/pipe file" {
    var src = try keyboard.Keymap.fromNames(.{ .layout = "fr" });
    defer src.deinit();

    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "kmfd");
    defer cleanTempDir(dir);
    var fbuf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&fbuf, "{s}/keymap.xkb", .{dir}, 0);
    const with_nul = src.text[0 .. src.text.len + 1];
    try ini.writeAtomic(path, with_nul);

    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);

    var inj = try KeyInjector.initFromFd(testing.allocator, fd, with_nul.len, 7);
    defer inj.deinit();
    try testing.expectEqual(@as(u32, 7), inj.eis_keymap_serial);
    const ca = inj.findKeyForCodepoint('a').?;
    try testing.expectEqual(@as(u16, 16), ca.evdev);
    try testing.expect(!ca.shift and !ca.altgr);
}

test "kde keyboard: CapsLock inversion types exact case during typeCodepoint" {
    var us = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer us.deinit();
    var rec: RecordingEis = .{};

    _ = us.state.key(keyboard.KEY_CAPSLOCK, true);
    _ = us.state.key(keyboard.KEY_CAPSLOCK, false);
    try testing.expect(us.locks().caps);

    us.typeCodepoint(&rec, 'a');
    try testing.expectEqual(@as(usize, 4), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTSHIFT, .pressed = true }, rec.events[0]);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = true }, rec.events[1]);

    rec.clear();
    us.typeCodepoint(&rec, 'A');
    try testing.expectEqual(@as(usize, 2), rec.len);
    try testing.expectEqual(KeyStroke{ .evdev = 30, .pressed = true }, rec.events[0]);
}

test "kde keyboard: AZERTY Ctrl+Shift+U hex input uses layout-aware keys for 'a' and digits" {
    var fr = try KeyInjector.initFromNames(.{ .layout = "fr" });
    defer fr.deinit();
    var rec: RecordingEis = .{};

    fr.typeCodepoint(&rec, 0x2603);
    try testing.expect(rec.len >= 12);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTCTRL, .pressed = true }, rec.events[0]);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTSHIFT, .pressed = true }, rec.events[1]);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_U, .pressed = true }, rec.events[2]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_ENTER, .pressed = true }, rec.events[rec.len - 2]);
    try testing.expectEqual(KeyStroke{ .evdev = keyboard.KEY_ENTER, .pressed = false }, rec.events[rec.len - 1]);
    try testing.expectEqual(KeyStroke{ .evdev = KEY_LEFTSHIFT, .pressed = true }, rec.events[6]);
    try testing.expectEqual(KeyStroke{ .evdev = 3, .pressed = true }, rec.events[7]);
}

test "kde keyboard: live private dbus-daemon test of LayoutManager switching existing layout (zero kxkbrc writes)" {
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

    const MockKbd = struct {
        addr: []const u8,
        ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        dest_buf: [64]u8 = undefined,
        dest_len: usize = 0,
        current_idx: u32 = 0,
        set_calls: u32 = 0,

        fn handle(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(userdata.?));
            const m = msg orelse return 0;
            if (c.sd_bus_message_is_method_call(m, kbd_iface, "getLayout") > 0) {
                dbus.replyArgs(m, &.{.{ .u32 = st.current_idx }}) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, kbd_iface, "setLayout") > 0) {
                st.current_idx = dbus.readBasicUint32(m) catch return -c.EINVAL;
                st.set_calls += 1;
                dbus.replyArgs(m, &.{.{ .bool = true }}) catch return -c.EIO;
                return 1;
            }
            if (c.sd_bus_message_is_method_call(m, kbd_iface, "getLayoutsList") > 0) {
                var reply: ?*c.sd_bus_message = null;
                if (c.sd_bus_message_new_method_return(m, &reply) < 0 or reply == null) return -c.ENOMEM;
                defer _ = c.sd_bus_message_unref(reply);
                _ = c.sd_bus_message_open_container(reply, 'a', "(sss)");
                const items = [_][3][:0]const u8{
                    .{ "us", "", "English (US)" },
                    .{ "fr", "", "French" },
                };
                for (items) |it| {
                    _ = c.sd_bus_message_open_container(reply, 'r', "sss");
                    _ = c.sd_bus_message_append_basic(reply, 's', it[0].ptr);
                    _ = c.sd_bus_message_append_basic(reply, 's', it[1].ptr);
                    _ = c.sd_bus_message_append_basic(reply, 's', it[2].ptr);
                    _ = c.sd_bus_message_close_container(reply);
                }
                _ = c.sd_bus_message_close_container(reply);
                _ = c.sd_bus_message_send(reply);
                return 1;
            }
            return 0;
        }

        fn run(st: *@This()) void {
            var srv = dbus.Bus.openAddress(st.addr) catch return;
            defer srv.deinit();
            const u = srv.uniqueName() catch return;
            st.dest_len = @min(u.len, st.dest_buf.len);
            @memcpy(st.dest_buf[0..st.dest_len], u[0..st.dest_len]);
            var slot = srv.addObject(kbd_path, handle, st) catch return;
            defer slot.deinit();
            st.ready.store(true, .release);
            while (!st.stop.load(.acquire)) {
                var pf = c.struct_pollfd{ .fd = srv.fd(), .events = srv.events(), .revents = 0 };
                _ = c.poll(&pf, 1, 20);
                _ = srv.process() catch break;
            }
        }
    };

    var mock: MockKbd = .{ .addr = addr };
    const thread = try std.Thread.spawn(.{}, MockKbd.run, .{&mock});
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

    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "dbus-kbd");
    defer cleanTempDir(dir);
    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kxkbrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kxkbrc", .{dir}, 0);
    const bak = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-kbd-restore", .{dir}, 0);

    var mgr = try LayoutManager.init(testing.allocator, kxkbrc, bak);
    defer mgr.deinit();
    mgr.kbd_dbus_service = dest;
    mgr.kwin_dbus_service = dest;

    try testing.expectEqual(ApplyOutcome.switched_existing, try mgr.applyClientLayout(&client, 0x0000040C));
    try testing.expectEqual(@as(u32, 1), mock.current_idx);
    try testing.expectEqual(@as(?u32, 0), mgr.saved_index);
    try testing.expect(!ini.hasBackup(bak));
    try testing.expectEqual(@as(?[]u8, null), try ini.readFile(testing.allocator, kxkbrc));

    mgr.restore(&client);
    try testing.expectEqual(@as(u32, 0), mock.current_idx);
    try testing.expectEqual(@as(u32, 2), mock.set_calls);
}

test "kde keyboard: LayoutManager preserves session variant and options when client matches session layout" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "kxkbrc-variant");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const kxkbrc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kxkbrc", .{dir}, 0);
    const bak = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-kbd-restore", .{dir}, 0);

    try ini.writeAtomic(kxkbrc, "[Layout]\nLayoutList=fr,us\nVariantList=oss,\nOptions=ctrl:nocaps\nUse=false\n");
    var mgr = try LayoutManager.init(testing.allocator, kxkbrc, bak);
    defer mgr.deinit();

    try testing.expectEqual(ApplyOutcome.added_and_switched, try mgr.applyClientLayout(null, 0x0000040C));
    try testing.expectEqual(@as(?u32, 0), mgr.active_index);
    const updated = (try ini.readFile(testing.allocator, kxkbrc)).?;
    defer testing.allocator.free(updated);
    try testing.expectEqualStrings("fr,us", ini.get(updated, "Layout", "LayoutList").?);
    try testing.expectEqualStrings("oss,", ini.get(updated, "Layout", "VariantList").?);
    try testing.expectEqualStrings("ctrl:nocaps", ini.get(updated, "Layout", "Options").?);
    try testing.expectEqualStrings("true", ini.get(updated, "Layout", "Use").?);
    mgr.restore(null);
}

test "kde keyboard: RepeatConfig re-suppressing after crash preserves pre-crash original KeyRepeat value" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "repeat-stale-adopt");
    defer cleanTempDir(dir);

    var kbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const rc = try std.fmt.bufPrintSentinel(&kbuf, "{s}/kcminputrc", .{dir}, 0);
    const bak = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kde-repeat-restore", .{dir}, 0);

    try ini.writeAtomic(rc, "[Keyboard]\nKeyRepeat=repeat\n");
    {
        var crashed = try RepeatConfig.init(testing.allocator, rc, bak);
        defer crashed.deinit();
        try testing.expect(try crashed.suppressHostRepeat(null));
    }
    var next = try RepeatConfig.init(testing.allocator, rc, bak);
    defer next.deinit();
    try testing.expect(try next.suppressHostRepeat(null));
    next.restoreHostRepeat(null);
    const after = (try ini.readFile(testing.allocator, rc)).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("repeat", ini.get(after, "Keyboard", "KeyRepeat").?);
}

test "kde keyboard: ShortcutFilter parses Qt aliases (Esc, PgUp, Volume Up, Meta+;) and modsFromBindMods" {
    const src =
        \\# KDE global shortcuts
        \\[kmix]
        \\increase_volume=Volume Up,Volume Up,Increase Volume
        \\[kwin]
        \\Kill=Meta+Ctrl+Esc,Meta+Ctrl+Esc,Kill
        \\Page=Alt+PgUp,Alt+PgUp,Page Up
        \\Semi=Meta+;,Meta+;,Bind Semicolon
        \\
    ;
    var sf = try ShortcutFilter.parse(testing.allocator, src);
    defer sf.deinit(testing.allocator);

    try testing.expect(!sf.allowRepeat(c.XKB_KEY_XF86AudioRaiseVolume, 0));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Escape, mod_meta | mod_ctrl));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_Page_Up, mod_alt));
    try testing.expect(!sf.allowRepeat(c.XKB_KEY_semicolon, mod_meta));
    try testing.expect(sf.allowRepeat(c.XKB_KEY_semicolon, 0));

    try testing.expectEqual(mod_shift | mod_ctrl | mod_alt | mod_meta, modsFromBindMods((1 << 0) | (1 << 2) | (1 << 3) | (1 << 6)));
    try testing.expectEqual(@as(u8, 0), modsFromBindMods((1 << 1) | (1 << 4)));
}

test "kde keyboard: KeyInjector drops modifier/lock repeats and stray key releases" {
    var inj = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer inj.deinit();
    var rec: RecordingEis = .{};

    try testing.expect(!inj.onScancode(&rec, 0x1D, fastpath.kbd_release, null));
    try testing.expectEqual(@as(usize, 0), rec.len);

    try testing.expect(inj.onScancode(&rec, 0x2A, 0, null));
    try testing.expect(!inj.onScancode(&rec, 0x2A, 0, null));
    try testing.expectEqual(@as(usize, 1), rec.len);
    try testing.expect(inj.onScancode(&rec, 0x2A, fastpath.kbd_release, null));
    try testing.expectEqual(@as(usize, 0), inj.pressedCount());
}

test "kde keyboard: typeCodepoint temporarily releases held Shift for lowercase and restores Shift" {
    var us = try KeyInjector.initFromNames(.{ .layout = "us" });
    defer us.deinit();
    var rec: RecordingEis = .{};

    try testing.expect(us.onScancode(&rec, 0x2A, 0, null));
    rec.clear();

    us.typeCodepoint(&rec, 'a');
    const expected = [_]KeyStroke{
        .{ .evdev = KEY_LEFTSHIFT, .pressed = false },
        .{ .evdev = 30, .pressed = true },
        .{ .evdev = 30, .pressed = false },
        .{ .evdev = KEY_LEFTSHIFT, .pressed = true },
    };
    try testing.expectEqualSlices(KeyStroke, &expected, rec.slice());
}

test "kde keyboard: syncModifiersFromEis updates layout group for multi-layout keymaps" {
    var inj = try KeyInjector.initFromNames(.{ .layout = "us,de" });
    defer inj.deinit();

    try testing.expectEqual(@as(u16, 44), inj.findKeyForCodepoint('z').?.evdev);

    inj.syncModifiersFromEis(.{ .group = 1 });
    try testing.expectEqual(@as(u16, 21), inj.findKeyForCodepoint('z').?.evdev);
    try testing.expectEqual(@as(u16, 44), inj.findKeyForCodepoint('y').?.evdev);
}

test "kde keyboard: KeyInjector remains valid after moving into a heap struct" {
    const Holder = struct { inj: KeyInjector };
    const h = try testing.allocator.create(Holder);
    defer {
        h.inj.deinit();
        testing.allocator.destroy(h);
    }
    h.* = .{ .inj = try KeyInjector.initFromNames(.{ .layout = "us" }) };
    var rec: RecordingEis = .{};
    try testing.expect(h.inj.onScancode(&rec, 0x1E, 0, null));
    try testing.expectEqual(@as(usize, 1), h.inj.pressedCount());
    h.inj.typeCodepoint(&rec, 'B');
    h.inj.releaseAll(&rec);
    try testing.expectEqual(@as(usize, 0), h.inj.pressedCount());
}
