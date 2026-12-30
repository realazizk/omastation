const std = @import("std");

pub const BackendKind = enum {
    auto,
    hyprland,
    kde,
};

pub const MonitorState = struct {
    name: []const u8,
    width: u32,
    height: u32,
    refresh: f64,
    x: i32,
    y: i32,
    scale: f64,
    transform: u8,
    disabled: bool,
    workspace: []const u8,
    workspace_id: i64 = 0,
    focused: bool = false,
    dpms: bool = true,
    id: i64 = -1,
    special_workspace: []const u8 = "",
    special_workspace_id: i64 = 0,
    reserved: [4]i32 = @splat(0),
    description: []const u8 = "",
};

pub const ClientState = struct {
    address: u64,
    stable_id: u64 = 0,
    mapped: bool = true,
    hidden: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    workspace_id: i64 = 0,
    workspace: []const u8 = "",
    floating: bool = false,
    monitor: i64 = -1,
    class: []const u8 = "",
    title: []const u8 = "",
    initial_class: []const u8 = "",
    initial_title: []const u8 = "",
    pid: i64 = 0,
    xwayland: bool = false,
    pinned: bool = false,
    fullscreen: u8 = 0,
    focus_history_id: i64 = -1,
};

pub fn isRdpOutput(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "RDP-") or std.mem.startsWith(u8, name, "Virtual-RDP-");
}

test "isRdpOutput matches Hyprland and KWin virtual RDP outputs" {
    try std.testing.expect(isRdpOutput("RDP-1"));
    try std.testing.expect(isRdpOutput("RDP-16"));
    try std.testing.expect(isRdpOutput("Virtual-RDP-1"));
    try std.testing.expect(isRdpOutput("Virtual-RDP-16"));
    try std.testing.expect(!isRdpOutput("DP-1"));
    try std.testing.expect(!isRdpOutput("HDMI-A-1"));
    try std.testing.expect(!isRdpOutput("Virtual-0"));
    try std.testing.expect(!isRdpOutput("HEADLESS-1"));
}
