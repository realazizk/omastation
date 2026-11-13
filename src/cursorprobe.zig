//! `zig build cursorprobe -- --output NAME [--seconds N] [--dump DIR]`: what the compositor's
//! cursor capture gives, as omastation's session receives it. Prints a line per cursor image
//! (CLOCK_MONOTONIC milliseconds, size, hotspot, what it holds, a hash of its pixels) and per
//! enter/leave of the output; `--dump DIR` also writes each image as DIR/NNNN.pam (RGBA,
//! premultiplied). Point it at a nested compositor (WAYLAND_DISPLAY) and change the cursor
//! there: a working capture gives a `shape` image at every change, at once.

const std = @import("std");
const c = @import("c");
const omastation = @import("omastation");
const wl = omastation.wl;

const Opts = struct {
    display: ?[]const u8 = null,
    output: ?[]const u8 = null,
    seconds: u32 = 0,
    dump: ?[:0]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var o: Opts = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const a = args[i];
        const v = if (i + 1 < args.len) args[i + 1] else return error.MissingValue;
        if (std.mem.eql(u8, a, "--display")) {
            o.display = v;
        } else if (std.mem.eql(u8, a, "--output")) {
            o.output = v;
        } else if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = try std.fmt.parseInt(u32, v, 10);
        } else if (std.mem.eql(u8, a, "--dump")) {
            o.dump = try arena.dupeSentinel(u8, v, 0);
        } else return error.BadArgument;
    }

    const client = try wl.Client.connect(gpa, .{ .display = o.display });
    defer client.deinit();
    const out = if (o.output) |n| client.findOutput(n) orelse {
        std.debug.print("no output {s}; outputs:", .{n});
        for (client.outputs()) |x| if (!x.removed) std.debug.print(" {s}", .{x.name()});
        std.debug.print("\n", .{});
        return error.NoOutput;
    } else client.outputs()[0];
    // The seat has a pointer once a pointer device exists (a headless compositor has none).
    var vp = try wl.VirtualPointer.init(client, null);
    defer vp.deinit();
    const cur = try wl.Cursor.init(client, out);
    defer cur.deinit();

    const start = wl.sys.nowNs();
    var inside = cur.inside;
    var images: u32 = 0;
    while (o.seconds == 0 or wl.sys.nowNs() - start < @as(u64, o.seconds) * std.time.ns_per_s) {
        _ = try client.dispatchTimeout(50);
        if (cur.inside != inside) {
            inside = cur.inside;
            print("{s}", .{if (inside) "enter" else "leave"});
        }
        const img = (try cur.takeImage()) orelse switch (cur.image_capture.state) {
            .stopped => return print("stopped", .{}),
            .failed => return print("failed", .{}),
            else => continue,
        };
        const f = img.frame;
        const s = summarize(f.data, f.width, f.height, f.stride);
        print("image {d}x{d} hotspot {d},{d} {t} opaque {d} translucent {d} hash {x:0>16}", .{
            f.width, f.height, img.hotspot_x, img.hotspot_y, s.class, s.opaque_px, s.translucent_px, s.hash,
        });
        if (o.dump) |dir| dumpPam(dir, images, f.data, f.width, f.height, f.stride);
        images += 1;
    }
}

fn print(comptime fmt: []const u8, args: anytype) void {
    const ms = @as(f64, @floatFromInt(wl.sys.nowNs())) / std.time.ns_per_ms;
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d:.1} " ++ fmt ++ "\n", .{ms} ++ args) catch return;
    _ = c.write(1, line.ptr, line.len);
}

const Class = enum { empty, black, shape };

const Summary = struct { class: Class, opaque_px: u32, translucent_px: u32, hash: u64 };

/// B, G, R, A rows. `black` is all opaque black: Hyprland's image of a cursor off the output.
fn summarize(data: []const u8, w: u32, h: u32, stride: u32) Summary {
    var s: Summary = .{ .class = .empty, .opaque_px = 0, .translucent_px = 0, .hash = 0 };
    var hasher = std.hash.Wyhash.init(0);
    var all_black = true;
    for (0..h) |y| {
        const row = data[y * stride ..][0 .. w * 4];
        hasher.update(row);
        var x: usize = 0;
        while (x < row.len) : (x += 4) {
            const p = row[x..][0..4];
            switch (p[3]) {
                0 => {},
                0xFF => s.opaque_px += 1,
                else => s.translucent_px += 1,
            }
            if (p[0] | p[1] | p[2] != 0 or p[3] != 0xFF) all_black = false;
        }
    }
    s.hash = hasher.final();
    s.class = if (s.opaque_px + s.translucent_px == 0) .empty else if (all_black) .black else .shape;
    return s;
}

fn dumpPam(dir: [:0]const u8, n: u32, data: []const u8, w: u32, h: u32, stride: u32) void {
    var path_buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{d:0>4}.pam", .{ dir, n }, 0) catch return;
    const f = c.fopen(path.ptr, "wb") orelse return;
    defer _ = c.fclose(f);
    var head: [128]u8 = undefined;
    const header = std.fmt.bufPrint(&head, "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", .{ w, h }) catch return;
    _ = c.fwrite(header.ptr, 1, header.len, f);
    for (0..h) |y| for (0..w) |x| {
        const p = data[y * stride + x * 4 ..][0..4];
        const rgba = [4]u8{ p[2], p[1], p[0], p[3] };
        _ = c.fwrite(&rgba, 1, 4, f);
    };
}
