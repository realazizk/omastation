const std = @import("std");
const c = @import("c");

pub const Once = struct {
    state: std.atomic.Value(u8) = .init(0),

    pub fn call(self: *Once, comptime initFn: fn () void) void {
        if (self.state.load(.acquire) == 2) return;
        while (true) {
            if (self.state.cmpxchgWeak(0, 1, .acquire, .acquire)) |cur| {
                if (cur == 2) return;
                std.Thread.yield() catch {};
                continue;
            }
            initFn();
            self.state.store(2, .release);
            return;
        }
    }
};

var pw_once: Once = .{};

fn callPwInit() void {
    c.pw_init(null, null);
}

// pw_init/pw_deinit is not thread-safe in libpipewire and unloads SPA plugins at refcount 0; initialize once per process.
pub fn ensureInit() void {
    pw_once.call(callPwInit);
}

test "Once runs initFn strictly once across concurrent threads" {
    const State = struct {
        var once: Once = .{};
        var calls: std.atomic.Value(u32) = .init(0);
        var ready: std.atomic.Value(u32) = .init(0);

        fn init() void {
            _ = calls.fetchAdd(1, .acq_rel);
            ready.store(1, .release);
        }

        fn worker() void {
            for (0..64) |_| {
                once.call(init);
                std.debug.assert(ready.load(.acquire) == 1);
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, State.worker, .{});
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 1), State.calls.load(.acquire));
}

test "ensureInit is idempotent" {
    ensureInit();
    ensureInit();
}
