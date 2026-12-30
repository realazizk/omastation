const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const eis = @import("eis.zig");
const kde_kbd = @import("keyboard.zig");
const console = @import("../console.zig");
const keyboard = @import("../../input/keyboard.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_lock);

extern "c" var environ: [*:null]?[*:0]u8;

pub const screensaver_service: [:0]const u8 = "org.freedesktop.ScreenSaver";
pub const screensaver_path: [:0]const u8 = "/ScreenSaver";
pub const screensaver_iface: [:0]const u8 = "org.freedesktop.ScreenSaver";
pub const kde_screensaver_iface: [:0]const u8 = "org.kde.screensaver";

pub const default_timeout_ms: u32 = 2000;
pub const max_lock_attempts: u32 = 3;
pub const leave_poll_ms: u32 = 100;
pub const lock_at_start_timeout_ms: i64 = 10_000;
pub const lock_at_start_retry_ms: i64 = 3_000;
pub const lock_at_start_poll_ms: u32 = 200;

var lock_children: [16]c.pid_t = @splat(0);

pub fn reapChildren() void {
    for (&lock_children) |*slot| {
        if (slot.* <= 0) continue;
        if (c.waitpid(slot.*, null, c.WNOHANG) != 0) slot.* = 0;
    }
}

fn trackChild(pid: c.pid_t) void {
    reapChildren();
    for (&lock_children) |*slot| {
        if (slot.* == 0) {
            slot.* = pid;
            return;
        }
    }
    log.warn("lock child table full; spawned pid {d} will be reaped by init if needed", .{pid});
}

pub fn spawnCommand(cmd: []const u8) error{SpawnFailed}!void {
    reapChildren();
    if (cmd.len == 0 or cmd.len >= 1024) return error.SpawnFailed;
    var cmd_buf: [1024]u8 = undefined;
    @memcpy(cmd_buf[0..cmd.len], cmd);
    cmd_buf[cmd.len] = 0;
    const cmd_z: [*:0]const u8 = @ptrCast(&cmd_buf);

    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&fa);

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);

    var no_signals: c.sigset_t = undefined;
    _ = c.sigemptyset(&no_signals);

    if (c.posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", c.O_RDONLY, 0) != 0 or
        c.posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", c.O_WRONLY, 0) != 0 or
        c.posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", c.O_WRONLY, 0) != 0 or
        c.posix_spawnattr_setflags(&attr, c.POSIX_SPAWN_SETPGROUP | c.POSIX_SPAWN_SETSIGMASK) != 0 or
        c.posix_spawnattr_setpgroup(&attr, 0) != 0 or
        c.posix_spawnattr_setsigmask(&attr, &no_signals) != 0)
    {
        return error.SpawnFailed;
    }

    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z };
    var pid: c.pid_t = 0;
    if (c.posix_spawn(&pid, "/bin/sh", &fa, &attr, @ptrCast(@constCast(&argv)), @ptrCast(environ)) != 0) {
        return error.SpawnFailed;
    }
    trackChild(pid);
}

pub const LockMonitor = struct {
    active_slot: dbus.Slot = .{},
    about_to_lock_slot: dbus.Slot = .{},
    cached_locked: ?bool = null,
    about_to_lock: bool = false,
    last_query_ms: i64 = 0,
    last_signal_ms: i64 = 0,
    signal_count: u32 = 0,
    about_to_lock_count: u32 = 0,
    query_interval_ms: i64 = 1000,
    service: [:0]const u8 = screensaver_service,

    pub fn init() LockMonitor {
        return .{};
    }

    pub fn subscribe(self: *LockMonitor, bus: *dbus.Bus) dbus.Error!void {
        self.deinit();
        self.active_slot = try bus.matchSignal(
            null,
            screensaver_path,
            screensaver_iface,
            "ActiveChanged",
            onActiveChangedCb,
            self,
        );
        errdefer self.active_slot.deinit();
        self.about_to_lock_slot = try bus.matchSignal(
            null,
            screensaver_path,
            kde_screensaver_iface,
            "AboutToLock",
            onAboutToLockCb,
            self,
        );
    }

    pub fn deinit(self: *LockMonitor) void {
        self.active_slot.deinit();
        self.about_to_lock_slot.deinit();
    }

    pub fn poll(self: *LockMonitor, bus: *dbus.Bus) void {
        _ = self;
        _ = bus.process() catch {};
    }

    pub fn queryActive(self: *LockMonitor, bus: *dbus.Bus) dbus.Error!bool {
        const active = try bus.callBool(
            self.service,
            screensaver_path,
            screensaver_iface,
            "GetActive",
            &.{},
            default_timeout_ms,
        );
        self.cached_locked = active;
        self.last_query_ms = nowMs();
        if (active) self.about_to_lock = false;
        return active;
    }

    pub const signal_fallback_interval_ms: i64 = 60_000;

    pub fn effectiveQueryInterval(self: *const LockMonitor, interval_ms: i64) i64 {
        if (self.active_slot.raw != null and interval_ms >= self.query_interval_ms) {
            return @max(interval_ms, signal_fallback_interval_ms);
        }
        return interval_ms;
    }

    pub fn lockedState(self: *LockMonitor, bus: *dbus.Bus) ?bool {
        return self.lockedStateWithInterval(bus, self.query_interval_ms);
    }

    pub fn lockedStateWithInterval(self: *LockMonitor, bus: *dbus.Bus, interval_ms: i64) ?bool {
        self.poll(bus);
        const now = nowMs();
        const effective_interval = self.effectiveQueryInterval(interval_ms);
        const fresh_signal = self.last_signal_ms > 0 and (now - self.last_signal_ms) < effective_interval;
        const fresh_query = self.last_query_ms > 0 and (now - self.last_query_ms) < effective_interval;
        if (self.cached_locked != null and (fresh_signal or fresh_query)) {
            return self.cached_locked;
        }
        return self.queryActive(bus) catch null;
    }

    pub fn isLocked(self: *LockMonitor, bus: *dbus.Bus) bool {
        return self.lockedState(bus) orelse (self.cached_locked orelse false);
    }

    pub fn remoteUnlocked(self: *LockMonitor, bus: *dbus.Bus) bool {
        return !(self.lockedState(bus) orelse true);
    }

    pub fn forget(self: *LockMonitor) void {
        self.cached_locked = null;
        self.about_to_lock = false;
        self.last_query_ms = 0;
        self.last_signal_ms = 0;
    }

    pub fn parseActiveChanged(msg: *c.sd_bus_message) dbus.Error!bool {
        return dbus.readBasicBool(msg);
    }

    pub fn handleActiveChanged(self: *LockMonitor, active: bool, now_ms: i64) void {
        self.cached_locked = active;
        self.last_signal_ms = now_ms;
        self.signal_count +%= 1;
        if (active) self.about_to_lock = false;
    }

    pub fn handleAboutToLock(self: *LockMonitor, now_ms: i64) void {
        self.about_to_lock = true;
        self.last_signal_ms = now_ms;
        self.about_to_lock_count +%= 1;
    }

    fn onActiveChangedCb(msg: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
        const self: *LockMonitor = @ptrCast(@alignCast(userdata orelse return 0));
        const m = msg orelse return 0;
        const active = parseActiveChanged(m) catch return 0;
        self.handleActiveChanged(active, nowMs());
        return 1;
    }

    fn onAboutToLockCb(_: ?*c.sd_bus_message, userdata: ?*anyopaque, _: ?*c.sd_bus_error) callconv(.c) c_int {
        const self: *LockMonitor = @ptrCast(@alignCast(userdata orelse return 0));
        self.handleAboutToLock(nowMs());
        return 1;
    }
};

pub fn requestLock(bus: ?*dbus.Bus, attempt: u32, custom_lock_command: []const u8) void {
    requestLockService(bus, screensaver_service, attempt, custom_lock_command);
}

pub fn requestLockService(
    bus: ?*dbus.Bus,
    service: [:0]const u8,
    attempt: u32,
    custom_lock_command: []const u8,
) void {
    if (attempt == 1 and custom_lock_command.len > 0) {
        log.info("locking session with custom command: {s}", .{custom_lock_command});
        spawnCommand(custom_lock_command) catch |err| {
            log.warn("custom lock command failed to spawn ({t})", .{err});
        };
        return;
    }
    if (attempt == 1) {
        if (bus) |b| {
            log.info("locking session via {s}.Lock()", .{screensaver_iface});
            b.callVoid(service, screensaver_path, screensaver_iface, "Lock", &.{}, default_timeout_ms) catch |err| {
                log.warn("{s}.Lock() failed ({t})", .{ screensaver_iface, err });
            };
            return;
        }
    }
    log.info("locking session via fallback: loginctl lock-session (attempt {d})", .{attempt});
    spawnCommand("loginctl lock-session") catch |err| {
        log.warn("loginctl lock-session failed to spawn ({t})", .{err});
    };
}

pub fn settleAndLock(
    bus: *dbus.Bus,
    eis_client: ?*eis.Client,
    keys_ms: ?i64,
    keys_delivered: bool,
    custom_lock_command: []const u8,
) bool {
    return settleAndLockService(bus, screensaver_service, eis_client, keys_ms, keys_delivered, custom_lock_command);
}

pub fn settleAndLockService(
    bus: *dbus.Bus,
    service: [:0]const u8,
    eis_client: ?*eis.Client,
    keys_ms: ?i64,
    keys_delivered: bool,
    custom_lock_command: []const u8,
) bool {
    const LiveOps = struct {
        bus: *dbus.Bus,
        service: [:0]const u8,
        eis_client: ?*eis.Client,

        pub fn nowMsFn(_: *@This()) i64 {
            return nowMs();
        }

        pub fn deliverKeys(self: *@This(), timeout_ms: i32) bool {
            const client = self.eis_client orelse return false;
            return client.ping(timeout_ms) catch |err| {
                log.warn("EIS ping barrier failed ({t})", .{err});
                return false;
            };
        }

        pub fn queryLocked(self: *@This()) ?bool {
            _ = self.bus.process() catch {};
            return self.bus.callBool(
                self.service,
                screensaver_path,
                screensaver_iface,
                "GetActive",
                &.{},
                default_timeout_ms,
            ) catch null;
        }

        pub fn requestLockFn(self: *@This(), attempt: u32, cmd: []const u8) void {
            requestLockService(self.bus, self.service, attempt, cmd);
        }

        pub fn waitMs(self: *@This(), ms: u32) void {
            const deadline = nowMs() + ms;
            const bfd = self.bus.fd();
            while (true) {
                const rem = deadline - nowMs();
                if (rem <= 0) break;
                if (bfd >= 0) {
                    var pfd = c.struct_pollfd{ .fd = bfd, .events = c.POLLIN, .revents = 0 };
                    const rc = c.poll(&pfd, 1, @intCast(rem));
                    if (rc > 0) {
                        if (pfd.revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL) != 0) {
                            sleepMs(@intCast(rem));
                            break;
                        }
                        _ = self.bus.process() catch {
                            sleepMs(@intCast(rem));
                            break;
                        };
                    }
                } else {
                    sleepMs(@intCast(rem));
                    break;
                }
            }
        }
    };

    var ops: LiveOps = .{ .bus = bus, .service = service, .eis_client = eis_client };
    const ok = settleAndLockWith(&ops, keys_ms, keys_delivered, custom_lock_command);
    if (!ok) log.err("KDE session lock not confirmed: physical monitors stay OFF", .{});
    return ok;
}

pub fn settleAndLockWith(
    ops: anytype,
    keys_ms: ?i64,
    keys_delivered: bool,
    custom_lock_command: []const u8,
) bool {
    if (keys_ms) |keys| {
        const start = ops.nowMsFn();
        if (start - keys < console.Settle.window_ms) {
            var delivered = keys_delivered;
            if (!delivered) delivered = ops.deliverKeys(console.Settle.max_ms);
            var s = console.Settle{ .started_ms = start, .keys_ms = keys, .delivered = delivered };
            while (true) {
                const locked = ops.queryLocked();
                const now = ops.nowMsFn();
                switch (s.next(now, locked, .silent)) {
                    .wait => ops.waitMs(console.Settle.poll_ms),
                    .unlocked, .settled => break,
                    .gave_up => {
                        log.warn("lock screen did not settle within {d} ms after last key: monitors stay OFF", .{now - keys});
                        return false;
                    },
                }
            }
        }
    }

    var leave = console.Leave{};
    var lock_requests: u32 = 0;
    while (true) {
        const locked = ops.queryLocked() orelse false;
        switch (leave.next(locked)) {
            .request_lock => {
                if (lock_requests >= max_lock_attempts) {
                    log.warn("session lock not confirmed after {d} attempt(s): physical monitors stay OFF", .{lock_requests});
                    return false;
                }
                lock_requests += 1;
                ops.requestLockFn(lock_requests, custom_lock_command);
                ops.waitMs(leave_poll_ms);
            },
            .poll_lock => ops.waitMs(leave_poll_ms),
            .keep_dark_and_retry => {
                log.warn("session lock not confirmed after attempt {d}; keeping monitors dark and retrying", .{lock_requests});
            },
            .restore, .finished => return true,
        }
    }
}

pub fn lockAtStart(bus: *dbus.Bus, custom_lock_command: []const u8, always_or_headless: bool) bool {
    return lockAtStartService(bus, screensaver_service, custom_lock_command, always_or_headless);
}

pub fn lockAtStartService(
    bus: *dbus.Bus,
    service: [:0]const u8,
    custom_lock_command: []const u8,
    always_or_headless: bool,
) bool {
    if (!always_or_headless) return false;

    const StartOps = struct {
        bus: *dbus.Bus,
        service: [:0]const u8,

        pub fn nowMsFn(_: *@This()) i64 {
            return nowMs();
        }

        pub fn queryLocked(self: *@This()) ?bool {
            return self.bus.callBool(
                self.service,
                screensaver_path,
                screensaver_iface,
                "GetActive",
                &.{},
                default_timeout_ms,
            ) catch null;
        }

        pub fn requestLockFn(self: *@This(), attempt: u32, cmd: []const u8) void {
            requestLockService(self.bus, self.service, attempt, cmd);
        }

        pub fn waitMs(_: *@This(), ms: u32) void {
            sleepMs(ms);
        }
    };

    var ops: StartOps = .{ .bus = bus, .service = service };
    return lockAtStartWith(&ops, custom_lock_command, lock_at_start_timeout_ms);
}

pub fn lockAtStartWith(ops: anytype, custom_lock_command: []const u8, timeout_ms: i64) bool {
    const start = ops.nowMsFn();
    var next_request: i64 = start;
    var attempt: u32 = 0;

    while (ops.nowMsFn() - start < timeout_ms) {
        if (ops.queryLocked() == true) {
            log.info("KDE session confirmed locked at startup", .{});
            return true;
        }
        const now = ops.nowMsFn();
        if (now >= next_request) {
            attempt += 1;
            ops.requestLockFn(attempt, custom_lock_command);
            next_request = now + lock_at_start_retry_ms;
        }
        ops.waitMs(lock_at_start_poll_ms);
    }
    if (ops.queryLocked() == true) return true;
    log.warn("KDE session did not lock within {d} s at startup", .{@divTrunc(timeout_ms, 1000)});
    return false;
}

pub const Unlock = struct {
    gpa: Allocator,
    secret: ?[]u8 = null,
    state: State = .waiting_for_locked,
    started_ms: i64,
    next_step_ms: i64 = 0,
    unlock_deadline_ms: i64 = 0,
    attempts: u8 = 0,

    pub const State = enum {
        waiting_for_locked,
        waking_greeter,
        typing,
        submitting,
        waiting_unlock,
        done,
        failed,
    };

    pub const ready_delay_ms: i64 = 900;
    pub const wake_delay_ms: i64 = 600;
    pub const submit_delay_ms: i64 = 300;
    pub const attempt_wait_ms: i64 = 2500;
    pub const max_attempts: u8 = 3;
    pub const unlock_timeout_ms: i64 = 5000;
    pub const lock_wait_timeout_ms: i64 = 3000;
    pub const key_backspace: u16 = 14;

    pub fn init(gpa: Allocator, password: []const u8, now_ms: i64) Allocator.Error!Unlock {
        const copy = try gpa.dupe(u8, password);
        return .{
            .gpa = gpa,
            .secret = copy,
            .state = .waiting_for_locked,
            .started_ms = now_ms,
        };
    }

    pub fn deinit(self: *Unlock) void {
        self.wipe();
    }

    pub fn cancel(self: *Unlock) void {
        self.wipe();
        if (self.state != .done) self.state = .failed;
    }

    pub fn isActive(self: *const Unlock) bool {
        return self.state != .done and self.state != .failed;
    }

    pub fn blocksRemoteKeys(self: *const Unlock) bool {
        return switch (self.state) {
            .waking_greeter, .typing, .submitting => true,
            else => false,
        };
    }

    pub fn zeroSecret(self: *Unlock) void {
        if (self.secret) |buf| {
            std.crypto.secureZero(u8, buf);
        }
    }

    fn wipe(self: *Unlock) void {
        self.zeroSecret();
        if (self.secret) |buf| {
            self.gpa.free(buf);
            self.secret = null;
        }
    }

    pub fn tick(
        self: *Unlock,
        now_ms: i64,
        locked: ?bool,
        eis_client: anytype,
        kbd_mapper: anytype,
    ) State {
        switch (self.state) {
            .done, .failed => return self.state,

            .waiting_for_locked => {
                if (locked == false) {
                    self.wipe();
                    self.state = .done;
                    return .done;
                }
                if (locked == null) {
                    if (now_ms >= self.started_ms + lock_wait_timeout_ms) {
                        self.wipe();
                        self.state = .failed;
                        return .failed;
                    }
                    return .waiting_for_locked;
                }
                const sec = self.secret orelse {
                    self.state = .failed;
                    return .failed;
                };
                if (sec.len == 0) {
                    self.wipe();
                    self.state = .failed;
                    return .failed;
                }
                if (!std.unicode.utf8ValidateSlice(sec)) {
                    self.wipe();
                    self.state = .failed;
                    return .failed;
                }
                self.state = .waking_greeter;
                self.next_step_ms = now_ms + ready_delay_ms;
                return .waking_greeter;
            },

            .waking_greeter => {
                if (locked == false) {
                    self.wipe();
                    self.state = .done;
                    return .done;
                }
                if (now_ms < self.next_step_ms) return .waking_greeter;
                const EisT = switch (@typeInfo(@TypeOf(eis_client))) {
                    .pointer => |p| p.child,
                    else => @TypeOf(eis_client),
                };
                if (comptime @typeInfo(EisT) == .@"struct" and @hasDecl(EisT, "pointerRel")) {
                    eis_client.pointerRel(2.0, 0.0);
                }
                if (self.attempts == 0) {
                    kbd_mapper.tapKey(eis_client, key_backspace);
                } else {
                    const clear_n: usize = if (self.secret) |s| @min(s.len + 2, 16) else 4;
                    for (0..clear_n) |_| kbd_mapper.tapKey(eis_client, key_backspace);
                }
                self.state = .typing;
                self.next_step_ms = now_ms + wake_delay_ms;
                return .typing;
            },

            .typing => {
                if (locked != true) {
                    if (locked == false) {
                        self.wipe();
                        self.state = .done;
                        return .done;
                    }
                    return .typing;
                }
                if (now_ms < self.next_step_ms) return .typing;
                const sec = self.secret orelse {
                    self.state = .failed;
                    return .failed;
                };
                const view = std.unicode.Utf8View.init(sec) catch {
                    self.wipe();
                    self.state = .failed;
                    return .failed;
                };
                self.attempts += 1;
                var it = view.iterator();
                while (it.nextCodepoint()) |cp| {
                    kbd_mapper.typeCodepoint(eis_client, cp);
                }
                if (self.attempts >= max_attempts) self.wipe();
                self.state = .submitting;
                self.next_step_ms = now_ms + submit_delay_ms;
                return .submitting;
            },

            .submitting => {
                if (locked == false) {
                    self.wipe();
                    self.state = .done;
                    return .done;
                }
                if (now_ms < self.next_step_ms) return .submitting;
                kbd_mapper.tapKey(eis_client, keyboard.KEY_ENTER);
                self.state = .waiting_unlock;
                const wait_ms = if (self.attempts < max_attempts) attempt_wait_ms else unlock_timeout_ms;
                self.unlock_deadline_ms = now_ms + wait_ms;
                return .waiting_unlock;
            },

            .waiting_unlock => {
                if (locked == false) {
                    self.wipe();
                    self.state = .done;
                    return .done;
                }
                if (now_ms >= self.unlock_deadline_ms) {
                    if (self.attempts < max_attempts and self.secret != null) {
                        log.debug("KDE session still locked after NLA unlock attempt {d}/{d}; retrying", .{ self.attempts, max_attempts });
                        self.state = .waking_greeter;
                        self.next_step_ms = now_ms + wake_delay_ms;
                        return .waking_greeter;
                    }
                    log.warn("KDE session still locked {d} ms after final NLA password submission ({d} attempt(s))", .{ unlock_timeout_ms, self.attempts });
                    self.wipe();
                    self.state = .failed;
                    return .failed;
                }
                return .waiting_unlock;
            },
        }
    }
};

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn sleepMs(ms: u32) void {
    var ts: c.struct_timespec = .{
        .tv_sec = @intCast(ms / 1000),
        .tv_nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms),
    };
    while (c.nanosleep(&ts, &ts) != 0) {}
}

const testing = std.testing;

const MockMapper = struct {
    tapped: [16]u16 = undefined,
    tapped_len: usize = 0,
    typed: [64]u21 = undefined,
    typed_len: usize = 0,

    pub fn tapKey(self: *MockMapper, _: *u8, evdev: u16) void {
        if (self.tapped_len < self.tapped.len) {
            self.tapped[self.tapped_len] = evdev;
            self.tapped_len += 1;
        }
    }

    pub fn typeCodepoint(self: *MockMapper, _: *u8, cp: u21) void {
        if (self.typed_len < self.typed.len) {
            self.typed[self.typed_len] = cp;
            self.typed_len += 1;
        }
    }
};

const FreeCountAllocator = struct {
    backing: Allocator,
    freed_count: usize = 0,

    fn allocator(self: *FreeCountAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FreeCountAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FreeCountAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FreeCountAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FreeCountAllocator = @ptrCast(@alignCast(ctx));
        self.freed_count += 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "kde lock: Unlock immediately wipes and finishes when session is already unlocked" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "TopSecret123!", 1000);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    try testing.expectEqual(Unlock.State.done, u.tick(1000, false, &dummy_eis, &mapper));
    try testing.expect(!u.isActive());
    try testing.expectEqual(@as(?[]u8, null), u.secret);
    try testing.expectEqual(@as(usize, 0), mapper.tapped_len);
    try testing.expectEqual(@as(usize, 0), mapper.typed_len);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
}

test "kde lock: Unlock normal flow (wait -> wake -> type -> submit -> unlock)" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "Pass!42", 1000);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};

    try testing.expectEqual(Unlock.State.waking_greeter, u.tick(1000, true, &dummy_eis, &mapper));
    try testing.expect(u.blocksRemoteKeys());
    try testing.expectEqual(Unlock.State.waking_greeter, u.tick(1000 + Unlock.ready_delay_ms - 10, true, &dummy_eis, &mapper));
    try testing.expectEqual(@as(usize, 0), mapper.tapped_len);

    const t_wake = 1000 + Unlock.ready_delay_ms;
    try testing.expectEqual(Unlock.State.typing, u.tick(t_wake, true, &dummy_eis, &mapper));
    try testing.expectEqualSlices(u16, &.{Unlock.key_backspace}, mapper.tapped[0..mapper.tapped_len]);

    const t_type = t_wake + Unlock.wake_delay_ms;
    try testing.expectEqual(Unlock.State.submitting, u.tick(t_type, true, &dummy_eis, &mapper));
    try testing.expectEqualSlices(u21, &.{ 'P', 'a', 's', 's', '!', '4', '2' }, mapper.typed[0..mapper.typed_len]);
    try testing.expectEqual(@as(u8, 1), u.attempts);

    try testing.expectEqual(Unlock.State.submitting, u.tick(t_type + 10, true, &dummy_eis, &mapper));
    const t_sub = t_type + Unlock.submit_delay_ms;
    try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t_sub, true, &dummy_eis, &mapper));
    try testing.expectEqualSlices(u16, &.{ Unlock.key_backspace, keyboard.KEY_ENTER }, mapper.tapped[0..mapper.tapped_len]);
    try testing.expect(!u.blocksRemoteKeys());

    try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t_sub + 500, true, &dummy_eis, &mapper));
    try testing.expectEqual(Unlock.State.done, u.tick(t_sub + 600, false, &dummy_eis, &mapper));
    try testing.expect(!u.isActive());
    try testing.expectEqual(@as(?[]u8, null), u.secret);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
}

test "kde lock: Unlock retries when greeter misses first attempt and wipes on unlock" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "qa", 0);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};

    _ = u.tick(0, true, &dummy_eis, &mapper);
    const t1 = Unlock.ready_delay_ms;
    try testing.expectEqual(Unlock.State.typing, u.tick(t1, true, &dummy_eis, &mapper));
    const t1_type = t1 + Unlock.wake_delay_ms;
    try testing.expectEqual(Unlock.State.submitting, u.tick(t1_type, true, &dummy_eis, &mapper));
    const t1_sub = t1_type + Unlock.submit_delay_ms;
    try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t1_sub, true, &dummy_eis, &mapper));
    try testing.expectEqual(@as(u8, 1), u.attempts);

    const t2_start = t1_sub + Unlock.attempt_wait_ms;
    try testing.expectEqual(Unlock.State.waking_greeter, u.tick(t2_start, true, &dummy_eis, &mapper));
    const t2_wake = t2_start + Unlock.wake_delay_ms;
    try testing.expectEqual(Unlock.State.typing, u.tick(t2_wake, true, &dummy_eis, &mapper));
    const t2_type = t2_wake + Unlock.wake_delay_ms;
    try testing.expectEqual(Unlock.State.submitting, u.tick(t2_type, true, &dummy_eis, &mapper));
    try testing.expectEqual(@as(u8, 2), u.attempts);
    const t2_sub = t2_type + Unlock.submit_delay_ms;
    try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t2_sub, true, &dummy_eis, &mapper));

    try testing.expectEqual(Unlock.State.done, u.tick(t2_sub + 200, false, &dummy_eis, &mapper));
    try testing.expectEqual(@as(?[]u8, null), u.secret);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
    try testing.expectEqualSlices(u21, &.{ 'q', 'a', 'q', 'a' }, mapper.typed[0..mapper.typed_len]);
}

test "kde lock: Unlock wrong password exhausts bounded retries and fails with secret wiped" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "wrong", 0);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    var t: i64 = 0;
    _ = u.tick(t, true, &dummy_eis, &mapper);
    t += Unlock.ready_delay_ms;

    var att: u8 = 0;
    while (att < Unlock.max_attempts) : (att += 1) {
        try testing.expectEqual(Unlock.State.typing, u.tick(t, true, &dummy_eis, &mapper));
        t += Unlock.wake_delay_ms;
        try testing.expectEqual(Unlock.State.submitting, u.tick(t, true, &dummy_eis, &mapper));
        t += Unlock.submit_delay_ms;
        try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t, true, &dummy_eis, &mapper));
        if (att + 1 < Unlock.max_attempts) {
            t += Unlock.attempt_wait_ms;
            try testing.expectEqual(Unlock.State.waking_greeter, u.tick(t, true, &dummy_eis, &mapper));
            t += Unlock.wake_delay_ms;
        }
    }
    try testing.expectEqual(@as(?[]u8, null), u.secret);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
    try testing.expectEqual(Unlock.State.waiting_unlock, u.tick(t + Unlock.unlock_timeout_ms - 1, true, &dummy_eis, &mapper));
    try testing.expectEqual(Unlock.State.failed, u.tick(t + Unlock.unlock_timeout_ms, true, &dummy_eis, &mapper));
    try testing.expect(!u.isActive());
}

test "kde lock: Unlock zeroSecret zeroes every byte and cancel frees buffer immediately" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "S3cr3t-P@ssw0rd!", 500);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    try testing.expectEqual(Unlock.State.waking_greeter, u.tick(500, true, &dummy_eis, &mapper));

    u.zeroSecret();
    for (u.secret.?) |b| try testing.expectEqual(@as(u8, 0), b);

    u.cancel();
    try testing.expectEqual(Unlock.State.failed, u.state);
    try testing.expect(!u.isActive());
    try testing.expectEqual(@as(?[]u8, null), u.secret);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
    try testing.expectEqual(@as(usize, 0), mapper.typed_len);
}

test "kde lock: Unlock rejects empty password and invalid UTF-8 without typing anything" {
    var empty = try Unlock.init(testing.allocator, "", 100);
    defer empty.deinit();
    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    try testing.expectEqual(Unlock.State.failed, empty.tick(100, true, &dummy_eis, &mapper));
    try testing.expectEqual(@as(usize, 0), mapper.tapped_len);
    try testing.expectEqual(@as(usize, 0), mapper.typed_len);

    var bad_utf8 = try Unlock.init(testing.allocator, &.{ 0xFF, 0xFE }, 100);
    defer bad_utf8.deinit();
    try testing.expectEqual(Unlock.State.failed, bad_utf8.tick(100, true, &dummy_eis, &mapper));
    try testing.expectEqual(@as(?[]u8, null), bad_utf8.secret);
}

test "kde lock: Unlock times out cleanly when lock status stays unknown (null)" {
    var u = try Unlock.init(testing.allocator, "secret", 1000);
    defer u.deinit();
    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    try testing.expectEqual(Unlock.State.waiting_for_locked, u.tick(2000, null, &dummy_eis, &mapper));
    try testing.expectEqual(Unlock.State.failed, u.tick(1000 + Unlock.lock_wait_timeout_ms, null, &dummy_eis, &mapper));
    try testing.expectEqual(@as(?[]u8, null), u.secret);
}

test "kde lock: Unlock types non-ASCII UTF-8 password codepoints (accented, Euro, emoji)" {
    const pw = "café€😀";
    var u = try Unlock.init(testing.allocator, pw, 0);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    _ = u.tick(0, true, &dummy_eis, &mapper);
    _ = u.tick(Unlock.ready_delay_ms, true, &dummy_eis, &mapper);
    try testing.expectEqual(Unlock.State.submitting, u.tick(Unlock.ready_delay_ms + Unlock.wake_delay_ms, true, &dummy_eis, &mapper));
    try testing.expectEqualSlices(u21, &.{ 'c', 'a', 'f', 0x00E9, 0x20AC, 0x1F600 }, mapper.typed[0..mapper.typed_len]);
}

test "kde lock: Unlock aborts without typing if session unlocks during waking_greeter" {
    var fcount: FreeCountAllocator = .{ .backing = testing.allocator };
    var u = try Unlock.init(fcount.allocator(), "NeverTypeIntoApp", 0);
    defer u.deinit();

    var dummy_eis: u8 = 0;
    var mapper: MockMapper = .{};
    try testing.expectEqual(Unlock.State.waking_greeter, u.tick(0, true, &dummy_eis, &mapper));
    try testing.expectEqual(Unlock.State.done, u.tick(100, false, &dummy_eis, &mapper));
    try testing.expectEqual(@as(usize, 0), mapper.typed_len);
    try testing.expectEqual(@as(usize, 1), fcount.freed_count);
}

test "kde lock: spawnCommand rejects empty commands and spawns/reaps valid shell commands" {
    try testing.expectError(error.SpawnFailed, spawnCommand(""));
    try spawnCommand("true");
    sleepMs(20);
    reapChildren();
}

test "kde lock: Unlock compiles cleanly with real eis.Client and kde_kbd.KeyInjector" {
    var client: eis.Client = .{};
    defer client.deinit();
    var inj = try kde_kbd.KeyInjector.initFromNames(.{ .layout = "us" });
    defer inj.deinit();
    var u = try Unlock.init(testing.allocator, "abc", 0);
    defer u.deinit();
    try testing.expectEqual(Unlock.State.done, u.tick(0, false, &client, &inj));
}

test "kde lock: LockMonitor signal state updates for ActiveChanged and AboutToLock" {
    var mon = LockMonitor.init();
    defer mon.deinit();

    try testing.expectEqual(@as(?bool, null), mon.cached_locked);
    try testing.expect(!mon.about_to_lock);

    mon.handleAboutToLock(1000);
    try testing.expect(mon.about_to_lock);
    try testing.expectEqual(@as(u32, 1), mon.about_to_lock_count);

    mon.handleActiveChanged(true, 1020);
    try testing.expectEqual(@as(?bool, true), mon.cached_locked);
    try testing.expect(!mon.about_to_lock);
    try testing.expectEqual(@as(u32, 1), mon.signal_count);

    mon.handleActiveChanged(false, 2500);
    try testing.expectEqual(@as(?bool, false), mon.cached_locked);
    try testing.expectEqual(@as(u32, 2), mon.signal_count);

    mon.forget();
    try testing.expectEqual(@as(?bool, null), mon.cached_locked);
}

const FakeLockOps = struct {
    clock_ms: i64 = 1000,
    locked_after_attempt: ?u32 = null,
    always_locked: bool = false,
    unlock_at_ms: ?i64 = null,
    lock_attempts: u32 = 0,
    deliver_calls: u32 = 0,
    deliver_ok: bool = true,
    poll_count: u32 = 0,

    pub fn nowMsFn(self: *FakeLockOps) i64 {
        return self.clock_ms;
    }

    pub fn deliverKeys(self: *FakeLockOps, _: i32) bool {
        self.deliver_calls += 1;
        return self.deliver_ok;
    }

    pub fn queryLocked(self: *FakeLockOps) ?bool {
        self.poll_count += 1;
        if (self.unlock_at_ms) |t| {
            if (self.clock_ms >= t and self.lock_attempts == 0) return false;
        }
        if (self.always_locked) return true;
        if (self.locked_after_attempt) |need| {
            return self.lock_attempts >= need;
        }
        return false;
    }

    pub fn requestLockFn(self: *FakeLockOps, attempt: u32, _: []const u8) void {
        self.lock_attempts = attempt;
    }

    pub fn waitMs(self: *FakeLockOps, ms: u32) void {
        self.clock_ms += ms;
    }
};

test "kde lock: settleAndLock exhausts 3-attempt Leave budget and returns false (monitors stay dark)" {
    var ops: FakeLockOps = .{ .locked_after_attempt = null };
    try testing.expect(!settleAndLockWith(&ops, null, true, ""));
    try testing.expectEqual(@as(u32, max_lock_attempts), ops.lock_attempts);
}

test "kde lock: settleAndLock delivers recent keys via ping barrier, settles, and confirms lock on attempt 2" {
    var ops: FakeLockOps = .{
        .clock_ms = 5000,
        .unlock_at_ms = 5300,
        .locked_after_attempt = 2,
    };
    try testing.expect(settleAndLockWith(&ops, 4900, false, ""));
    try testing.expectEqual(@as(u32, 1), ops.deliver_calls);
    try testing.expectEqual(@as(u32, 2), ops.lock_attempts);
}

test "kde lock: settleAndLock already locked with recent keys waits quiet_ms then confirms" {
    var ops: FakeLockOps = .{ .clock_ms = 2000, .always_locked = true };
    try testing.expect(settleAndLockWith(&ops, 1900, false, ""));
    try testing.expectEqual(@as(u32, 1), ops.deliver_calls);
    try testing.expect(ops.clock_ms >= 1900 + console.Settle.quiet_ms);
    try testing.expectEqual(@as(u32, 0), ops.lock_attempts);
}

test "kde lock: lockAtStartWith locks and confirms before timeout, or returns false on timeout" {
    var ok_ops: FakeLockOps = .{ .clock_ms = 0, .locked_after_attempt = 2 };
    try testing.expect(lockAtStartWith(&ok_ops, "", lock_at_start_timeout_ms));
    try testing.expectEqual(@as(u32, 2), ok_ops.lock_attempts);

    var fail_ops: FakeLockOps = .{ .clock_ms = 0, .locked_after_attempt = null };
    try testing.expect(!lockAtStartWith(&fail_ops, "", lock_at_start_timeout_ms));
    try testing.expect(fail_ops.lock_attempts >= 3);
}

test "kde lock: live private dbus-daemon ActiveChanged and AboutToLock signal reception + GetActive" {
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

    var server = try dbus.Bus.openAddress(addr);
    defer server.deinit();
    var client = try dbus.Bus.openAddress(addr);
    defer client.deinit();

    var mon = LockMonitor.init();
    try mon.subscribe(&client);
    defer mon.deinit();
    _ = try client.process();

    try server.emitSignal(screensaver_path, kde_screensaver_iface, "AboutToLock", &.{});
    try server.emitSignal(screensaver_path, screensaver_iface, "ActiveChanged", &.{.{ .bool = true }});

    var iters: u32 = 0;
    while ((mon.signal_count < 1 or mon.about_to_lock_count < 1) and iters < 50) : (iters += 1) {
        var pf = c.struct_pollfd{ .fd = client.fd(), .events = client.events(), .revents = 0 };
        _ = c.poll(&pf, 1, 50);
        mon.poll(&client);
    }
    try testing.expectEqual(@as(u32, 1), mon.about_to_lock_count);
    try testing.expectEqual(@as(u32, 1), mon.signal_count);
    try testing.expectEqual(@as(?bool, true), mon.cached_locked);
    try testing.expect(mon.isLocked(&client));
    try testing.expect(!mon.remoteUnlocked(&client));

    try server.emitSignal(screensaver_path, screensaver_iface, "ActiveChanged", &.{.{ .bool = false }});
    iters = 0;
    while (mon.signal_count < 2 and iters < 50) : (iters += 1) {
        var pf = c.struct_pollfd{ .fd = client.fd(), .events = client.events(), .revents = 0 };
        _ = c.poll(&pf, 1, 50);
        mon.poll(&client);
    }
    try testing.expectEqual(@as(?bool, false), mon.cached_locked);
    try testing.expect(!mon.isLocked(&client));
    try testing.expect(mon.remoteUnlocked(&client));

    try testing.expectEqual(LockMonitor.signal_fallback_interval_ms, mon.effectiveQueryInterval(1000));
    try testing.expectEqual(@as(i64, 200), mon.effectiveQueryInterval(200));
    mon.last_signal_ms = nowMs() - 10_000;
    mon.last_query_ms = 0;
    try testing.expect(mon.remoteUnlocked(&client));
    try testing.expect(!mon.isLocked(&client));
    try testing.expectEqual(@as(?bool, null), mon.lockedStateWithInterval(&client, 200));
}
