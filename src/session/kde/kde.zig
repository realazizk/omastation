pub const desktop = @import("desktop.zig");
pub const ini = @import("ini.zig");
pub const dbus = @import("dbus.zig");
pub const eis = @import("eis.zig");
pub const altdrag = @import("altdrag.zig");
pub const pw_capture = @import("pw_capture.zig");
pub const outputs = @import("outputs.zig");
pub const lock = @import("lock.zig");
pub const keyboard = @import("keyboard.zig");
pub const touch = @import("touch.zig");
pub const kwin_bridge = @import("kwin_bridge.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
