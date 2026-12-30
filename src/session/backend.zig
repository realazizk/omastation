const std = @import("std");
const types = @import("types.zig");
const hypr = @import("hypr.zig");
const kwin_bridge = @import("kde/kwin_bridge.zig");

pub const Kind = types.BackendKind;

pub const DetectError = error{
    NoCompositor,
    NoHyprland,
    NoKde,
};

pub const KdeConfig = struct {
    wayland_display: ?[]const u8 = null,
    dbus_address: ?[]const u8 = null,
    runtime_dir: ?[]const u8 = null,
};

pub const DesktopBackend = union(enum) {
    hypr: hypr.Ipc,
    kde: KdeConfig,

    pub fn kind(b: DesktopBackend) Kind {
        return switch (b) {
            .hypr => .hyprland,
            .kde => .kde,
        };
    }

    pub fn windowSource(b: DesktopBackend) ?WindowSource {
        return switch (b) {
            .hypr => |ipc| .{ .hypr = ipc },
            .kde => null,
        };
    }
};

pub const WindowSource = union(enum) {
    hypr: hypr.Ipc,
    kde: *kwin_bridge.Bridge,
};

fn nonEmpty(env: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len > 0) v else null;
}

fn kdeConfigFromEnv(env: *const std.process.Environ.Map) KdeConfig {
    return .{
        .wayland_display = nonEmpty(env, "WAYLAND_DISPLAY"),
        .dbus_address = nonEmpty(env, "DBUS_SESSION_BUS_ADDRESS"),
        .runtime_dir = nonEmpty(env, "XDG_RUNTIME_DIR"),
    };
}

pub fn isKdeEnv(env: *const std.process.Environ.Map) bool {
    if (nonEmpty(env, "KDE_FULL_SESSION")) |v| {
        if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1")) return true;
    }
    if (nonEmpty(env, "XDG_CURRENT_DESKTOP")) |desktops| {
        var it = std.mem.tokenizeScalar(u8, desktops, ':');
        while (it.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(tok, "KDE")) return true;
        }
    }
    if (nonEmpty(env, "XDG_SESSION_DESKTOP")) |session| {
        if (std.ascii.eqlIgnoreCase(session, "KDE") or
            std.ascii.eqlIgnoreCase(session, "plasma") or
            std.ascii.eqlIgnoreCase(session, "plasmawayland")) return true;
    }
    return false;
}

pub fn detect(env: *const std.process.Environ.Map, requested: Kind) DetectError!DesktopBackend {
    switch (requested) {
        .hyprland => {
            if (nonEmpty(env, "HYPRLAND_INSTANCE_SIGNATURE") == null) return error.NoHyprland;
            const ipc = hypr.Ipc.fromEnv(env) catch return error.NoHyprland;
            return .{ .hypr = ipc };
        },
        .kde => {
            const cfg = kdeConfigFromEnv(env);
            if (cfg.wayland_display == null and cfg.dbus_address == null and cfg.runtime_dir == null) {
                return error.NoKde;
            }
            return .{ .kde = cfg };
        },
        .auto => {
            if (nonEmpty(env, "HYPRLAND_INSTANCE_SIGNATURE") != null) {
                const ipc = hypr.Ipc.fromEnv(env) catch return error.NoHyprland;
                return .{ .hypr = ipc };
            }
            if (isKdeEnv(env)) {
                return .{ .kde = kdeConfigFromEnv(env) };
            }
            return error.NoCompositor;
        },
    }
}

const testing = std.testing;

test "detect: explicit hyprland requires signature and runtime dir" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    try testing.expectError(error.NoHyprland, detect(&env, .hyprland));

    try env.put("HYPRLAND_INSTANCE_SIGNATURE", "abc123");
    try testing.expectError(error.NoHyprland, detect(&env, .hyprland));

    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");
    const b = try detect(&env, .hyprland);
    try testing.expectEqual(Kind.hyprland, b.kind());
    switch (b) {
        .hypr => |ipc| try testing.expectEqualStrings("/run/user/1000/hypr/abc123/.socket.sock", ipc.path_buf[0..ipc.path_len]),
        .kde => return error.TestUnexpectedResult,
    }
}

test "detect: explicit kde checks Wayland / D-Bus / runtime dir" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    try testing.expectError(error.NoKde, detect(&env, .kde));

    try env.put("WAYLAND_DISPLAY", "wayland-0");
    const b1 = try detect(&env, .kde);
    try testing.expectEqual(Kind.kde, b1.kind());
    try testing.expectEqualStrings("wayland-0", b1.kde.wayland_display.?);
    try testing.expect(b1.kde.dbus_address == null);
    try testing.expect(b1.kde.runtime_dir == null);

    var env2 = std.process.Environ.Map.init(testing.allocator);
    defer env2.deinit();
    try env2.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/run/user/1000/bus");
    try env2.put("XDG_RUNTIME_DIR", "/run/user/1000");
    const b2 = try detect(&env2, .kde);
    try testing.expectEqual(Kind.kde, b2.kind());
    try testing.expect(b2.kde.wayland_display == null);
    try testing.expectEqualStrings("unix:path=/run/user/1000/bus", b2.kde.dbus_address.?);
    try testing.expectEqualStrings("/run/user/1000", b2.kde.runtime_dir.?);
}

test "detect: auto prefers Hyprland when both Hyprland and KDE env are set" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env.put("HYPRLAND_INSTANCE_SIGNATURE", "sig1");
    try env.put("KDE_FULL_SESSION", "true");
    try env.put("XDG_CURRENT_DESKTOP", "KDE");
    try env.put("WAYLAND_DISPLAY", "wayland-0");

    const b = try detect(&env, .auto);
    try testing.expectEqual(Kind.hyprland, b.kind());
    const forced = try detect(&env, .kde);
    try testing.expectEqual(Kind.kde, forced.kind());
}

test "detect: auto recognizes KDE env variants and rejects unrelated or empty env" {
    var empty = std.process.Environ.Map.init(testing.allocator);
    defer empty.deinit();
    try testing.expectError(error.NoCompositor, detect(&empty, .auto));

    var gnome = std.process.Environ.Map.init(testing.allocator);
    defer gnome.deinit();
    try gnome.put("XDG_CURRENT_DESKTOP", "GNOME");
    try gnome.put("XDG_SESSION_DESKTOP", "gnome");
    try gnome.put("WAYLAND_DISPLAY", "wayland-0");
    try testing.expectError(error.NoCompositor, detect(&gnome, .auto));

    var fake_kde = std.process.Environ.Map.init(testing.allocator);
    defer fake_kde.deinit();
    try fake_kde.put("XDG_CURRENT_DESKTOP", "MYKDE");
    try testing.expectError(error.NoCompositor, detect(&fake_kde, .auto));

    for ([_][]const u8{ "true", "TRUE", "1" }) |val| {
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("KDE_FULL_SESSION", val);
        try env.put("WAYLAND_DISPLAY", "wayland-0");
        const b = try detect(&env, .auto);
        try testing.expectEqual(Kind.kde, b.kind());
        try testing.expectEqualStrings("wayland-0", b.kde.wayland_display.?);
    }

    var kde_false = std.process.Environ.Map.init(testing.allocator);
    defer kde_false.deinit();
    try kde_false.put("KDE_FULL_SESSION", "false");
    try testing.expectError(error.NoCompositor, detect(&kde_false, .auto));

    for ([_][]const u8{ "KDE", "ubuntu:KDE", "KDE:Wayland", "foo:kde:bar" }) |val| {
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_CURRENT_DESKTOP", val);
        const b = try detect(&env, .auto);
        try testing.expectEqual(Kind.kde, b.kind());
    }

    for ([_][]const u8{ "KDE", "plasma", "plasmawayland", "Plasma" }) |val| {
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("XDG_SESSION_DESKTOP", val);
        const b = try detect(&env, .auto);
        try testing.expectEqual(Kind.kde, b.kind());
    }
}

test "detect: empty HYPRLAND_INSTANCE_SIGNATURE is ignored in auto and rejected in hyprland" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env.put("HYPRLAND_INSTANCE_SIGNATURE", "");
    try env.put("XDG_CURRENT_DESKTOP", "KDE");

    try testing.expectError(error.NoHyprland, detect(&env, .hyprland));
    const b = try detect(&env, .auto);
    try testing.expectEqual(Kind.kde, b.kind());
}

test "DesktopBackend.windowSource preserves backend payload" {
    var ipc: hypr.Ipc = .{};
    ipc.path_len = 4;
    const hb: DesktopBackend = .{ .hypr = ipc };
    const hws = hb.windowSource().?;
    try testing.expect(hws == .hypr);
    try testing.expectEqual(@as(usize, 4), hws.hypr.path_len);

    const kb: DesktopBackend = .{ .kde = .{ .wayland_display = "wayland-1" } };
    try testing.expect(kb.windowSource() == null);
}
