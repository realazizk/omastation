const std = @import("std");
const c = @import("c");
const pw_runtime = @import("../../core/pipewire.zig");
const wl = @import("../../wl/wl.zig");
const cursor_mod = @import("../cursor.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kde_pw);

pub const Error = error{
    OutOfMemory,
    Unavailable,
    StreamFailed,
    EventFdFailed,
    Stopped,
    CaptureFailed,
};

pub const Options = struct {
    remote: ?[:0]const u8 = null,
    gpu_capture: bool = true,
    name: [:0]const u8 = "omastation-screen",
    initial_width: u32 = 0,
    initial_height: u32 = 0,
    target_serial: ?u64 = null,
    max_fps: u32 = 60,
};

pub fn maxFpsForInterval(frame_interval_ms: u32) u32 {
    if (frame_interval_ms == 0) return 60;
    const fps = (1000 + frame_interval_ms - 1) / frame_interval_ms;
    return if (frame_interval_ms <= 16) std.math.clamp(fps, 60, 240) else std.math.clamp(fps, 1, 240);
}

pub const FormatInfo = struct {
    shm: wl.proto.WlShm.Format,
    drm: u32,
};

pub fn spaToFormat(spa_fmt: u32) ?FormatInfo {
    return switch (spa_fmt) {
        c.SPA_VIDEO_FORMAT_BGRx => .{ .shm = .xrgb8888, .drm = wl.dmabuf.format_xrgb8888 },
        c.SPA_VIDEO_FORMAT_BGRA => .{ .shm = .argb8888, .drm = wl.dmabuf.format_argb8888 },
        c.SPA_VIDEO_FORMAT_RGBx => .{ .shm = .xbgr8888, .drm = wl.dmabuf.format_xbgr8888 },
        c.SPA_VIDEO_FORMAT_RGBA => .{ .shm = .abgr8888, .drm = wl.dmabuf.format_abgr8888 },
        else => null,
    };
}

pub fn spaTransformToWl(t: u32) wl.proto.WlOutput.Transform {
    return switch (t) {
        c.SPA_META_TRANSFORMATION_90 => .@"90",
        c.SPA_META_TRANSFORMATION_180 => .@"180",
        c.SPA_META_TRANSFORMATION_270 => .@"270",
        c.SPA_META_TRANSFORMATION_Flipped => .flipped,
        c.SPA_META_TRANSFORMATION_Flipped90 => .flipped_90,
        c.SPA_META_TRANSFORMATION_Flipped180 => .flipped_180,
        c.SPA_META_TRANSFORMATION_Flipped270 => .flipped_270,
        else => .normal,
    };
}

pub const VideoFormat = struct {
    spa_format: u32 = c.SPA_VIDEO_FORMAT_UNKNOWN,
    format: ?FormatInfo = null,
    width: u32 = 0,
    height: u32 = 0,
    has_modifier: bool = false,
    modifier: u64 = wl.dmabuf.mod_invalid,
    has_linear_modifier: bool = false,
    modifier_fixation_required: bool = false,
};

const PodBuilder = struct {
    buf: []align(8) u8,
    len: usize = 0,

    fn putU32(b: *PodBuilder, v: u32) void {
        std.mem.writeInt(u32, b.buf[b.len..][0..4], v, .native);
        b.len += 4;
    }

    fn putI32(b: *PodBuilder, v: i32) void {
        std.mem.writeInt(i32, b.buf[b.len..][0..4], v, .native);
        b.len += 4;
    }

    fn putI64(b: *PodBuilder, v: i64) void {
        std.mem.writeInt(i64, b.buf[b.len..][0..8], v, .native);
        b.len += 8;
    }

    fn pad(b: *PodBuilder) void {
        while (b.len % 8 != 0) : (b.len += 1) b.buf[b.len] = 0;
    }

    fn beginObject(b: *PodBuilder, obj_type: u32, obj_id: u32) void {
        b.putU32(0);
        b.putU32(c.SPA_TYPE_Object);
        b.putU32(obj_type);
        b.putU32(obj_id);
    }

    fn endObject(b: *PodBuilder) []align(8) const u8 {
        b.pad();
        std.mem.writeInt(u32, b.buf[0..4], @intCast(b.len - 8), .native);
        return b.buf[0..b.len];
    }

    fn propHeader(b: *PodBuilder, key: u32, flags: u32, body_size: u32, ty: u32) void {
        b.putU32(key);
        b.putU32(flags);
        b.putU32(body_size);
        b.putU32(ty);
    }

    fn propId(b: *PodBuilder, key: u32, val: u32) void {
        b.propHeader(key, 0, 4, c.SPA_TYPE_Id);
        b.putU32(val);
        b.pad();
    }

    fn propInt(b: *PodBuilder, key: u32, val: i32) void {
        b.propHeader(key, 0, 4, c.SPA_TYPE_Int);
        b.putI32(val);
        b.pad();
    }

    fn propLongFlags(b: *PodBuilder, key: u32, flags: u32, val: i64) void {
        b.propHeader(key, flags, 8, c.SPA_TYPE_Long);
        b.putI64(val);
        b.pad();
    }

    fn propChoiceIds(b: *PodBuilder, key: u32, choice_type: u32, vals: []const u32) void {
        const body_size: u32 = @intCast(16 + vals.len * 4);
        b.propHeader(key, 0, body_size, c.SPA_TYPE_Choice);
        b.putU32(choice_type);
        b.putU32(0);
        b.putU32(4);
        b.putU32(c.SPA_TYPE_Id);
        for (vals) |v| b.putU32(v);
        b.pad();
    }

    fn propChoiceInts(b: *PodBuilder, key: u32, choice_type: u32, vals: []const i32) void {
        const body_size: u32 = @intCast(16 + vals.len * 4);
        b.propHeader(key, 0, body_size, c.SPA_TYPE_Choice);
        b.putU32(choice_type);
        b.putU32(0);
        b.putU32(4);
        b.putU32(c.SPA_TYPE_Int);
        for (vals) |v| b.putI32(v);
        b.pad();
    }

    fn propChoiceLongs(b: *PodBuilder, key: u32, flags: u32, choice_type: u32, vals: []const i64) void {
        const body_size: u32 = @intCast(16 + vals.len * 8);
        b.propHeader(key, flags, body_size, c.SPA_TYPE_Choice);
        b.putU32(choice_type);
        b.putU32(0);
        b.putU32(8);
        b.putU32(c.SPA_TYPE_Long);
        for (vals) |v| b.putI64(v);
        b.pad();
    }

    fn propRect(b: *PodBuilder, key: u32, rect: [2]u32) void {
        b.propHeader(key, 0, 8, c.SPA_TYPE_Rectangle);
        b.putU32(rect[0]);
        b.putU32(rect[1]);
        b.pad();
    }

    fn propChoiceRectRange(b: *PodBuilder, key: u32, def: [2]u32, min_v: [2]u32, max_v: [2]u32) void {
        b.propHeader(key, 0, 16 + 3 * 8, c.SPA_TYPE_Choice);
        b.putU32(c.SPA_CHOICE_Range);
        b.putU32(0);
        b.putU32(8);
        b.putU32(c.SPA_TYPE_Rectangle);
        for ([_][2]u32{ def, min_v, max_v }) |r| {
            b.putU32(r[0]);
            b.putU32(r[1]);
        }
        b.pad();
    }

    fn propChoiceFracRange(b: *PodBuilder, key: u32, def: [2]u32, min_v: [2]u32, max_v: [2]u32) void {
        b.propHeader(key, 0, 16 + 3 * 8, c.SPA_TYPE_Choice);
        b.putU32(c.SPA_CHOICE_Range);
        b.putU32(0);
        b.putU32(8);
        b.putU32(c.SPA_TYPE_Fraction);
        for ([_][2]u32{ def, min_v, max_v }) |f| {
            b.putU32(f[0]);
            b.putU32(f[1]);
        }
        b.pad();
    }
};

pub const max_pod_size = 512;

pub fn buildVideoEnumFormat(
    buf: *align(8) [max_pod_size]u8,
    modifier: ?u64,
    fixate: bool,
    size: ?[2]u32,
) []align(8) const u8 {
    return buildVideoEnumFormatWithFps(buf, modifier, fixate, size, 60);
}

pub fn buildVideoEnumFormatWithFps(
    buf: *align(8) [max_pod_size]u8,
    modifier: ?u64,
    fixate: bool,
    size: ?[2]u32,
    max_fps: u32,
) []align(8) const u8 {
    var b: PodBuilder = .{ .buf = buf };
    b.beginObject(c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
    b.propId(c.SPA_FORMAT_mediaType, c.SPA_MEDIA_TYPE_video);
    b.propId(c.SPA_FORMAT_mediaSubtype, c.SPA_MEDIA_SUBTYPE_raw);
    b.propChoiceIds(c.SPA_FORMAT_VIDEO_format, c.SPA_CHOICE_Enum, &.{
        c.SPA_VIDEO_FORMAT_BGRx,
        c.SPA_VIDEO_FORMAT_BGRx,
        c.SPA_VIDEO_FORMAT_BGRA,
        c.SPA_VIDEO_FORMAT_RGBx,
        c.SPA_VIDEO_FORMAT_RGBA,
    });
    if (modifier) |m| {
        const ml: i64 = @bitCast(m);
        if (fixate) {
            b.propLongFlags(c.SPA_FORMAT_VIDEO_modifier, c.SPA_POD_PROP_FLAG_MANDATORY, ml);
        } else {
            b.propChoiceLongs(
                c.SPA_FORMAT_VIDEO_modifier,
                c.SPA_POD_PROP_FLAG_MANDATORY | c.SPA_POD_PROP_FLAG_DONT_FIXATE,
                c.SPA_CHOICE_Enum,
                &.{ ml, ml },
            );
        }
    }
    if (size) |sz| {
        if (sz[0] > 0 and sz[1] > 0) {
            b.propRect(c.SPA_FORMAT_VIDEO_size, sz);
        } else {
            b.propChoiceRectRange(c.SPA_FORMAT_VIDEO_size, .{ 1920, 1080 }, .{ 1, 1 }, .{ 16384, 16384 });
        }
    } else {
        b.propChoiceRectRange(c.SPA_FORMAT_VIDEO_size, .{ 1920, 1080 }, .{ 1, 1 }, .{ 16384, 16384 });
    }
    const cap_fps: u32 = if (max_fps == 0) 60 else std.math.clamp(max_fps, 1, 240);
    b.propChoiceFracRange(c.SPA_FORMAT_VIDEO_framerate, .{ 0, 1 }, .{ 0, 1 }, .{ cap_fps, 1 });
    b.propChoiceFracRange(c.SPA_FORMAT_VIDEO_maxFramerate, .{ cap_fps, 1 }, .{ 0, 1 }, .{ cap_fps, 1 });
    return b.endObject();
}

pub fn buildEnumFormatParams(
    pod_dmabuf: *align(8) [max_pod_size]u8,
    pod_shm: *align(8) [max_pod_size]u8,
    params: *[2][*c]const c.struct_spa_pod,
    allow_dmabuf: bool,
    size: ?[2]u32,
) u32 {
    return buildEnumFormatParamsWithFps(pod_dmabuf, pod_shm, params, allow_dmabuf, size, 60);
}

pub fn buildEnumFormatParamsWithFps(
    pod_dmabuf: *align(8) [max_pod_size]u8,
    pod_shm: *align(8) [max_pod_size]u8,
    params: *[2][*c]const c.struct_spa_pod,
    allow_dmabuf: bool,
    size: ?[2]u32,
    max_fps: u32,
) u32 {
    var n: u32 = 0;
    if (allow_dmabuf) {
        const p = buildVideoEnumFormatWithFps(pod_dmabuf, wl.dmabuf.mod_linear, false, size, max_fps);
        params[n] = @ptrCast(p.ptr);
        n += 1;
    }
    const p_shm = buildVideoEnumFormatWithFps(pod_shm, null, false, size, max_fps);
    params[n] = @ptrCast(p_shm.ptr);
    n += 1;
    return n;
}

pub fn formatTargetSerial(buf: *[32]u8, serial: u64) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{d}", .{serial}, 0) catch unreachable;
}

pub fn buildBuffersParam(buf: *align(8) [max_pod_size]u8, data_type_mask: i32) []align(8) const u8 {
    return buildBuffersParamRange(buf, data_type_mask, 4, 3, 4);
}

pub fn buildBuffersParamRange(
    buf: *align(8) [max_pod_size]u8,
    data_type_mask: i32,
    def_bufs: i32,
    min_bufs: i32,
    max_bufs: i32,
) []align(8) const u8 {
    var b: PodBuilder = .{ .buf = buf };
    b.beginObject(c.SPA_TYPE_OBJECT_ParamBuffers, c.SPA_PARAM_Buffers);
    if (min_bufs == max_bufs) {
        b.propInt(c.SPA_PARAM_BUFFERS_buffers, def_bufs);
    } else {
        b.propChoiceInts(c.SPA_PARAM_BUFFERS_buffers, c.SPA_CHOICE_Range, &.{ def_bufs, min_bufs, max_bufs });
    }
    b.propInt(c.SPA_PARAM_BUFFERS_blocks, 1);
    b.propInt(c.SPA_PARAM_BUFFERS_dataType, data_type_mask);
    return b.endObject();
}

pub fn buildMetaParam(buf: *align(8) [max_pod_size]u8, meta_type: u32, def_size: i32, min_size: i32, max_size: i32) []align(8) const u8 {
    var b: PodBuilder = .{ .buf = buf };
    b.beginObject(c.SPA_TYPE_OBJECT_ParamMeta, c.SPA_PARAM_Meta);
    b.propId(c.SPA_PARAM_META_type, meta_type);
    if (min_size == max_size) {
        b.propInt(c.SPA_PARAM_META_size, def_size);
    } else {
        b.propChoiceInts(c.SPA_PARAM_META_size, c.SPA_CHOICE_Range, &.{ def_size, min_size, max_size });
    }
    return b.endObject();
}

pub fn parseVideoFormat(pod_bytes: []const u8) ?VideoFormat {
    if (pod_bytes.len < 16) return null;
    const size = std.mem.readInt(u32, pod_bytes[0..4], .native);
    const ty = std.mem.readInt(u32, pod_bytes[4..8], .native);
    if (ty != c.SPA_TYPE_Object or size < 8 or size > pod_bytes.len - 8) return null;
    const obj_type = std.mem.readInt(u32, pod_bytes[8..12], .native);
    if (obj_type != c.SPA_TYPE_OBJECT_Format) return null;

    var media_type: u32 = 0;
    var media_subtype: u32 = 0;
    var out: VideoFormat = .{};

    const end = 8 + @as(usize, size);
    var at: usize = 16;
    while (at + 16 <= end) {
        const key = std.mem.readInt(u32, pod_bytes[at..][0..4], .native);
        const flags = std.mem.readInt(u32, pod_bytes[at + 4 ..][0..4], .native);
        const vsize = std.mem.readInt(u32, pod_bytes[at + 8 ..][0..4], .native);
        const body_start = at + 16;
        if (vsize > end - body_start) return null;
        const val_pod = pod_bytes[at + 8 .. body_start + vsize];

        switch (key) {
            c.SPA_FORMAT_mediaType => {
                if (readPodScalarU32(val_pod, c.SPA_TYPE_Id)) |v| media_type = v;
            },
            c.SPA_FORMAT_mediaSubtype => {
                if (readPodScalarU32(val_pod, c.SPA_TYPE_Id)) |v| media_subtype = v;
            },
            c.SPA_FORMAT_VIDEO_format => {
                if (readPodScalarU32(val_pod, c.SPA_TYPE_Id)) |v| {
                    out.spa_format = v;
                    out.format = spaToFormat(v);
                }
            },
            c.SPA_FORMAT_VIDEO_size => {
                if (readPodRect(val_pod)) |r| {
                    out.width = r[0];
                    out.height = r[1];
                }
            },
            c.SPA_FORMAT_VIDEO_modifier => {
                out.has_modifier = true;
                if (flags & c.SPA_POD_PROP_FLAG_DONT_FIXATE != 0) {
                    out.modifier_fixation_required = true;
                }
                if (readPodScalarI64(val_pod, c.SPA_TYPE_Long)) |v| {
                    out.modifier = @bitCast(v);
                }
                if (podContainsI64(val_pod, c.SPA_TYPE_Long, @bitCast(wl.dmabuf.mod_linear))) {
                    out.has_linear_modifier = true;
                }
            },
            else => {},
        }
        at = body_start + std.mem.alignForward(usize, vsize, 8);
    }

    if (media_type != c.SPA_MEDIA_TYPE_video or media_subtype != c.SPA_MEDIA_SUBTYPE_raw) return null;
    return out;
}

fn readPodScalarU32(p: []const u8, want_ty: u32) ?u32 {
    if (p.len < 8) return null;
    const sz = std.mem.readInt(u32, p[0..4], .native);
    const ty = std.mem.readInt(u32, p[4..8], .native);
    if (ty == want_ty and sz >= 4 and p.len >= 12) {
        return std.mem.readInt(u32, p[8..12], .native);
    }
    if (ty == c.SPA_TYPE_Choice and sz >= 20 and p.len >= 28) {
        const c_sz = std.mem.readInt(u32, p[16..20], .native);
        const c_ty = std.mem.readInt(u32, p[20..24], .native);
        if (c_ty == want_ty and c_sz >= 4) {
            return std.mem.readInt(u32, p[24..28], .native);
        }
    }
    return null;
}

fn readPodScalarI64(p: []const u8, want_ty: u32) ?i64 {
    if (p.len < 8) return null;
    const sz = std.mem.readInt(u32, p[0..4], .native);
    const ty = std.mem.readInt(u32, p[4..8], .native);
    if (ty == want_ty and sz >= 8 and p.len >= 16) {
        return std.mem.readInt(i64, p[8..16], .native);
    }
    if (ty == c.SPA_TYPE_Choice and sz >= 24 and p.len >= 32) {
        const c_sz = std.mem.readInt(u32, p[16..20], .native);
        const c_ty = std.mem.readInt(u32, p[20..24], .native);
        if (c_ty == want_ty and c_sz >= 8) {
            return std.mem.readInt(i64, p[24..32], .native);
        }
    }
    return null;
}

fn podContainsI64(p: []const u8, want_ty: u32, needle: i64) bool {
    if (p.len < 8) return false;
    const sz = std.mem.readInt(u32, p[0..4], .native);
    const ty = std.mem.readInt(u32, p[4..8], .native);
    if (ty == want_ty and sz >= 8 and p.len >= 16) {
        return std.mem.readInt(i64, p[8..16], .native) == needle;
    }
    if (ty == c.SPA_TYPE_Choice and sz >= 24 and p.len >= 8 + sz) {
        const c_sz = std.mem.readInt(u32, p[16..20], .native);
        const c_ty = std.mem.readInt(u32, p[20..24], .native);
        if (c_ty == want_ty and c_sz == 8) {
            const count = (sz - 16) / 8;
            for (0..count) |i| {
                const off = 24 + i * 8;
                if (std.mem.readInt(i64, p[off..][0..8], .native) == needle) return true;
            }
        }
    }
    return false;
}

fn readPodRect(p: []const u8) ?[2]u32 {
    if (p.len < 8) return null;
    const sz = std.mem.readInt(u32, p[0..4], .native);
    const ty = std.mem.readInt(u32, p[4..8], .native);
    if (ty == c.SPA_TYPE_Rectangle and sz >= 8 and p.len >= 16) {
        return .{
            std.mem.readInt(u32, p[8..12], .native),
            std.mem.readInt(u32, p[12..16], .native),
        };
    }
    if (ty == c.SPA_TYPE_Choice and sz >= 24 and p.len >= 32) {
        const c_sz = std.mem.readInt(u32, p[16..20], .native);
        const c_ty = std.mem.readInt(u32, p[20..24], .native);
        if (c_ty == c.SPA_TYPE_Rectangle and c_sz >= 8) {
            return .{
                std.mem.readInt(u32, p[24..28], .native),
                std.mem.readInt(u32, p[28..32], .native),
            };
        }
    }
    return null;
}

pub fn parseVideoDamage(meta_bytes: []const u8, width: u32, height: u32) ?wl.capture.Damage {
    if (width == 0 or height == 0) return null;

    var dmg: wl.capture.Damage = .{};
    const elem_size = @sizeOf(c.struct_spa_meta_region);
    var off: usize = 0;
    var valid_count: usize = 0;
    while (off + elem_size <= meta_bytes.len) : (off += elem_size) {
        const r = std.mem.bytesToValue(c.struct_spa_meta_region, meta_bytes[off..][0..elem_size]);
        if (r.region.size.width == 0 or r.region.size.height == 0) break;

        const w_i32: i32 = @intCast(@min(r.region.size.width, @as(u32, std.math.maxInt(i32))));
        const h_i32: i32 = @intCast(@min(r.region.size.height, @as(u32, std.math.maxInt(i32))));
        const prev_len = dmg.len;
        const prev_full = dmg.full;
        dmg.add(.{
            .x = r.region.position.x,
            .y = r.region.position.y,
            .width = w_i32,
            .height = h_i32,
        }, width, height);
        if (dmg.collapsed) {
            dmg.setFull();
            return dmg;
        }
        if (dmg.full or dmg.len != prev_len or prev_full) {
            valid_count += 1;
        }
    }

    if (valid_count == 0 or dmg.isEmpty()) return null;
    return dmg;
}

pub const ParsedCursor = struct {
    id: u32,
    pos_x: i32,
    pos_y: i32,
    has_bitmap: bool,
    visible: bool,
    width: u32 = 0,
    height: u32 = 0,
    stride: usize = 0,
    hot_x: i32 = 0,
    hot_y: i32 = 0,
    spa_format: u32 = c.SPA_VIDEO_FORMAT_UNKNOWN,
    raw_pixels: []const u8 = &.{},
};

pub fn parseCursorMeta(meta_bytes: []const u8) ?ParsedCursor {
    const hdr_sz = @sizeOf(c.struct_spa_meta_cursor);
    if (meta_bytes.len < hdr_sz) return null;
    const cur = std.mem.bytesToValue(c.struct_spa_meta_cursor, meta_bytes[0..hdr_sz]);
    if (cur.id == 0) return null;

    var out: ParsedCursor = .{
        .id = cur.id,
        .pos_x = cur.position.x,
        .pos_y = cur.position.y,
        .has_bitmap = false,
        .visible = false,
    };

    if (cur.bitmap_offset == 0) return out;
    const bm_sz = @sizeOf(c.struct_spa_meta_bitmap);
    if (cur.bitmap_offset < hdr_sz or cur.bitmap_offset > meta_bytes.len - bm_sz) return out;

    const bm_slice = meta_bytes[cur.bitmap_offset..];
    const bm = std.mem.bytesToValue(c.struct_spa_meta_bitmap, bm_slice[0..bm_sz]);

    if (bm.offset == 0 or bm.size.width == 0 or bm.size.height == 0) {
        out.has_bitmap = true;
        out.spa_format = bm.format;
        out.visible = false;
        return out;
    }
    if (bm.format == 0) return out;

    out.has_bitmap = true;
    out.spa_format = bm.format;
    if (bm.size.width > cursor_mod.max_side or bm.size.height > cursor_mod.max_side) return out;
    if (bm.stride <= 0) return out;
    const stride: usize = @intCast(bm.stride);
    const row_bytes: usize = @as(usize, bm.size.width) * 4;
    if (stride < row_bytes) return out;
    if (bm.offset < bm_sz or bm.offset > bm_slice.len) return out;
    const needed = stride * (bm.size.height - 1) + row_bytes;
    if (needed > bm_slice.len - bm.offset) return out;
    if (spaToFormat(bm.format) == null) return out;

    out.visible = true;
    out.width = bm.size.width;
    out.height = bm.size.height;
    out.stride = stride;
    out.hot_x = std.math.clamp(cur.hotspot.x, 0, @as(i32, @intCast(bm.size.width)) - 1);
    out.hot_y = std.math.clamp(cur.hotspot.y, 0, @as(i32, @intCast(bm.size.height)) - 1);
    out.raw_pixels = bm_slice[bm.offset .. bm.offset + needed];
    return out;
}

pub fn convertCursorPixels(dst: []u8, parsed: *const ParsedCursor) void {
    const w: usize = parsed.width;
    const h: usize = parsed.height;
    const dst_stride = w * 4;
    const swap_rb = parsed.spa_format == c.SPA_VIDEO_FORMAT_RGBA or parsed.spa_format == c.SPA_VIDEO_FORMAT_RGBx;
    const opaque_alpha = parsed.spa_format == c.SPA_VIDEO_FORMAT_BGRx or parsed.spa_format == c.SPA_VIDEO_FORMAT_RGBx;

    for (0..h) |y| {
        const src_row = parsed.raw_pixels[y * parsed.stride ..][0..dst_stride];
        const dst_row = dst[y * dst_stride ..][0..dst_stride];
        if (!swap_rb and !opaque_alpha) {
            @memcpy(dst_row, src_row);
            continue;
        }
        var x: usize = 0;
        while (x < dst_stride) : (x += 4) {
            const p = src_row[x..][0..4];
            dst_row[x..][0..4].* = if (swap_rb)
                .{ p[2], p[1], p[0], if (opaque_alpha) 0xFF else p[3] }
            else
                .{ p[0], p[1], p[2], 0xFF };
        }
    }
}

pub const CursorUpdate = struct {
    id: u32 = 0,
    pos_x: i32 = 0,
    pos_y: i32 = 0,
    has_position: bool = false,
    shape_changed: bool = false,
    visible: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    stride: usize = 0,
    hot_x: i32 = 0,
    hot_y: i32 = 0,
    pixels: []const u8 = &.{},

    pub fn asCaptured(u: *const CursorUpdate) ?cursor_mod.Captured {
        if (!u.visible or u.width == 0 or u.height == 0) return null;
        return .{
            .width = u.width,
            .height = u.height,
            .stride = u.stride,
            .pixels = u.pixels,
            .hot_x = u.hot_x,
            .hot_y = u.hot_y,
        };
    }
};

pub fn applyCursorShape(tracker: *cursor_mod.Tracker, upd: *const CursorUpdate, now_ms: i64) Allocator.Error!bool {
    if (!upd.shape_changed) return false;
    if (upd.asCaptured()) |cap| {
        return tracker.onImage(cap, .unknown, now_ms);
    }
    const empty = [_]u8{ 0, 0, 0, 0 };
    return tracker.onImage(.{
        .width = 1,
        .height = 1,
        .stride = 4,
        .pixels = &empty,
        .hot_x = 0,
        .hot_y = 0,
    }, .none, now_ms);
}

pub const EventWake = struct {
    event_fd: c_int = -1,

    pub fn init() Error!EventWake {
        const efd = c.eventfd(0, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
        if (efd < 0) return error.EventFdFailed;
        return .{ .event_fd = efd };
    }

    pub fn deinit(w: *EventWake) void {
        if (w.event_fd >= 0) {
            _ = c.close(w.event_fd);
            w.event_fd = -1;
        }
    }

    pub fn fd(w: *const EventWake) c_int {
        return w.event_fd;
    }

    pub fn signal(w: *const EventWake) void {
        if (w.event_fd < 0) return;
        const one: u64 = 1;
        _ = c.write(w.event_fd, &one, @sizeOf(u64));
    }

    pub fn drain(w: *const EventWake) bool {
        if (w.event_fd < 0) return false;
        var val: u64 = 0;
        while (true) {
            const rc = c.read(w.event_fd, &val, @sizeOf(u64));
            if (rc > 0) return val > 0;
            if (rc < 0 and c.__errno_location().* == c.EINTR) continue;
            return false;
        }
    }
};

pub const ShmRing = struct {
    pub const slot_count = 3;

    pub const Slot = struct {
        pixels: []u8 = &.{},
        width: u32 = 0,
        height: u32 = 0,
        stride: u32 = 0,
        format: wl.proto.WlShm.Format = .xrgb8888,
        transform: wl.proto.WlOutput.Transform = .normal,
        damage: wl.capture.Damage = .{},
        pending_copy: wl.capture.Damage = .{ .full = true },
        presented_ns: u64 = 0,
        ready_ns: u64 = 0,
    };

    gpa: Allocator,
    slots: [slot_count]Slot = @splat(.{}),
    front: ?u8 = null,
    ready: ?u8 = null,
    writing: ?u8 = null,
    last_taken_shape: ?[4]u32 = null,

    pub fn init(gpa: Allocator) ShmRing {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *ShmRing) void {
        for (&r.slots) |*s| {
            if (s.pixels.len > 0) r.gpa.free(s.pixels);
            s.pixels = &.{};
        }
        r.front = null;
        r.ready = null;
        r.writing = null;
    }

    pub fn beginWrite(r: *ShmRing) u8 {
        var idx: u8 = 0;
        while (idx < slot_count) : (idx += 1) {
            if (r.front != idx and r.ready != idx) {
                r.writing = idx;
                return idx;
            }
        }
        unreachable;
    }

    pub fn ensureSlotBytes(r: *ShmRing, idx: u8, byte_len: usize) Allocator.Error![]u8 {
        const s = &r.slots[idx];
        if (s.pixels.len < byte_len) {
            if (s.pixels.len > 0) r.gpa.free(s.pixels);
            s.pixels = &.{};
            s.pixels = try r.gpa.alloc(u8, byte_len);
        }
        return s.pixels[0..byte_len];
    }

    pub fn commitWrite(
        r: *ShmRing,
        idx: u8,
        width: u32,
        height: u32,
        stride: u32,
        format: wl.proto.WlShm.Format,
        transform: wl.proto.WlOutput.Transform,
        damage: wl.capture.Damage,
        presented_ns: u64,
        ready_ns: u64,
    ) void {
        var dmg = damage;
        if (r.ready) |prev_idx| {
            const prev = &r.slots[prev_idx];
            if (prev.width == width and prev.height == height and prev.format == format) {
                dmg.merge(&prev.damage, width, height);
            } else {
                dmg.setFull();
            }
        }
        const s = &r.slots[idx];
        s.width = width;
        s.height = height;
        s.stride = stride;
        s.format = format;
        s.transform = transform;
        s.damage = dmg;
        s.pending_copy = .{};
        s.presented_ns = presented_ns;
        s.ready_ns = ready_ns;
        for (&r.slots, 0..) |*other, oi| {
            if (oi == idx) continue;
            if (other.width != width or other.height != height or other.stride != stride or other.format != format) {
                other.pending_copy.setFull();
            } else {
                other.pending_copy.merge(&damage, width, height);
            }
        }
        r.ready = idx;
        r.writing = null;
    }

    pub fn copyDamageFor(
        r: *const ShmRing,
        idx: u8,
        width: u32,
        height: u32,
        stride: u32,
        format: wl.proto.WlShm.Format,
        needed: usize,
        incoming_damage: *const wl.capture.Damage,
    ) wl.capture.Damage {
        const sl = &r.slots[idx];
        if (sl.width != width or sl.height != height or sl.stride != stride or sl.format != format or sl.pixels.len < needed) {
            var full: wl.capture.Damage = .{};
            full.setFull();
            return full;
        }
        var copy_dmg = sl.pending_copy;
        copy_dmg.merge(incoming_damage, width, height);
        return copy_dmg;
    }

    pub fn copyFramePixels(
        dst: []u8,
        src_base: [*]const u8,
        width: u32,
        height: u32,
        stride: u32,
        copy_dmg: *const wl.capture.Damage,
    ) void {
        if (copy_dmg.full or copy_dmg.len == 0) {
            @memcpy(dst, src_base[0..dst.len]);
            return;
        }
        for (copy_dmg.rects[0..copy_dmg.len]) |rc| {
            const x0: usize = @intCast(@max(rc.x, 0));
            const y0: usize = @intCast(@max(rc.y, 0));
            const x1: usize = @min(@as(usize, width), x0 + @as(usize, @intCast(@max(rc.width, 0))));
            const y1: usize = @min(@as(usize, height), y0 + @as(usize, @intCast(@max(rc.height, 0))));
            if (x1 <= x0 or y1 <= y0) continue;
            const row_bytes = (x1 - x0) * 4;
            var y: usize = y0;
            while (y < y1) : (y += 1) {
                const off = y * @as(usize, stride) + x0 * 4;
                @memcpy(dst[off..][0..row_bytes], src_base[off..][0..row_bytes]);
            }
        }
    }

    pub fn take(r: *ShmRing) ?struct { slot: u8, full_damage: bool } {
        const idx = r.ready orelse return null;
        r.front = idx;
        r.ready = null;
        const s = &r.slots[idx];
        const shape = [4]u32{ s.width, s.height, s.stride, @backingInt(s.format) };
        const same = if (r.last_taken_shape) |lt| std.mem.eql(u32, &lt, &shape) else false;
        r.last_taken_shape = shape;
        return .{ .slot = idx, .full_damage = !same };
    }
};

pub const CursorState = struct {
    gpa: Allocator,
    front_pixels: []u8 = &.{},
    back_pixels: []u8 = &.{},
    pending: CursorUpdate = .{},
    has_pending: bool = false,
    last_id: u32 = 0,
    last_visible: bool = false,
    last_w: u32 = 0,
    last_h: u32 = 0,
    last_hot_x: i32 = 0,
    last_hot_y: i32 = 0,
    last_hash: u64 = 0,
    last_pos_x: i32 = std.math.minInt(i32),
    last_pos_y: i32 = std.math.minInt(i32),

    pub fn init(gpa: Allocator) CursorState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(cs: *CursorState) void {
        if (cs.front_pixels.len > 0) cs.gpa.free(cs.front_pixels);
        if (cs.back_pixels.len > 0) cs.gpa.free(cs.back_pixels);
        cs.front_pixels = &.{};
        cs.back_pixels = &.{};
    }

    pub fn onParsed(cs: *CursorState, parsed: *const ParsedCursor) Allocator.Error!bool {
        var changed = false;

        if (parsed.pos_x != cs.last_pos_x or parsed.pos_y != cs.last_pos_y) {
            cs.last_pos_x = parsed.pos_x;
            cs.last_pos_y = parsed.pos_y;
            cs.pending.pos_x = parsed.pos_x;
            cs.pending.pos_y = parsed.pos_y;
            cs.pending.has_position = true;
            changed = true;
        }

        if (parsed.has_bitmap) {
            if (!parsed.visible) {
                if (cs.last_id != parsed.id or cs.last_visible) {
                    cs.last_id = parsed.id;
                    cs.last_visible = false;
                    cs.last_w = 0;
                    cs.last_h = 0;
                    cs.last_hash = 0;
                    cs.pending.id = parsed.id;
                    cs.pending.shape_changed = true;
                    cs.pending.visible = false;
                    cs.pending.width = 0;
                    cs.pending.height = 0;
                    cs.pending.stride = 0;
                    cs.pending.hot_x = 0;
                    cs.pending.hot_y = 0;
                    changed = true;
                }
            } else {
                const byte_len = @as(usize, parsed.width) * @as(usize, parsed.height) * 4;
                if (cs.back_pixels.len < byte_len) {
                    if (cs.back_pixels.len > 0) cs.gpa.free(cs.back_pixels);
                    cs.back_pixels = &.{};
                    cs.back_pixels = try cs.gpa.alloc(u8, byte_len);
                }
                convertCursorPixels(cs.back_pixels[0..byte_len], parsed);
                const h = std.hash.Wyhash.hash(0x6b64_6563_7572, cs.back_pixels[0..byte_len]);

                const same_shape = cs.last_visible and
                    cs.last_id == parsed.id and
                    cs.last_w == parsed.width and
                    cs.last_h == parsed.height and
                    cs.last_hot_x == parsed.hot_x and
                    cs.last_hot_y == parsed.hot_y and
                    cs.last_hash == h;

                if (!same_shape) {
                    cs.last_id = parsed.id;
                    cs.last_visible = true;
                    cs.last_w = parsed.width;
                    cs.last_h = parsed.height;
                    cs.last_hot_x = parsed.hot_x;
                    cs.last_hot_y = parsed.hot_y;
                    cs.last_hash = h;
                    cs.pending.id = parsed.id;
                    cs.pending.shape_changed = true;
                    cs.pending.visible = true;
                    cs.pending.width = parsed.width;
                    cs.pending.height = parsed.height;
                    cs.pending.stride = @as(usize, parsed.width) * 4;
                    cs.pending.hot_x = parsed.hot_x;
                    cs.pending.hot_y = parsed.hot_y;
                    changed = true;
                }
            }
        }

        if (changed) cs.has_pending = true;
        return changed;
    }

    pub fn take(cs: *CursorState) ?CursorUpdate {
        if (!cs.has_pending) return null;
        var out = cs.pending;
        if (out.shape_changed and out.visible) {
            const tmp = cs.front_pixels;
            cs.front_pixels = cs.back_pixels;
            cs.back_pixels = tmp;
            const byte_len = out.stride * out.height;
            out.pixels = cs.front_pixels[0..byte_len];
        } else if (!out.shape_changed and cs.last_visible) {
            const byte_len = out.stride * out.height;
            out.pixels = if (byte_len > 0 and cs.front_pixels.len >= byte_len)
                cs.front_pixels[0..byte_len]
            else
                &.{};
        } else {
            out.pixels = &.{};
        }
        cs.has_pending = false;
        cs.pending.has_position = false;
        cs.pending.shape_changed = false;
        return out;
    }
};

const max_dmabuf_slots = wl.dmabuf.BufferSet.max_buffers;

const DmabufSlot = struct {
    pw_buf: ?*c.struct_pw_buffer = null,
    bo: wl.dmabuf.Bo = undefined,
    format: wl.proto.WlShm.Format = .xrgb8888,
    transform: wl.proto.WlOutput.Transform = .normal,
    damage: wl.capture.Damage = .{},
    presented_ns: u64 = 0,
    ready_ns: u64 = 0,
    dequeued: bool = false,
};

const FutexMutex = struct {
    state: std.atomic.Value(u32) = .init(0),

    fn lock(m: *FutexMutex) void {
        if (m.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
        m.lockSlow();
    }

    fn lockSlow(m: *FutexMutex) void {
        while (true) {
            if (m.state.swap(2, .acquire) == 0) return;
            _ = std.os.linux.futex_4arg(@ptrCast(&m.state.raw), .{ .cmd = .WAIT, .private = true }, 2, null);
        }
    }

    fn unlock(m: *FutexMutex) void {
        if (m.state.swap(0, .release) == 2) {
            _ = std.os.linux.futex_3arg(@ptrCast(&m.state.raw), .{ .cmd = .WAKE, .private = true }, 1);
        }
    }
};

pub const Capture = PwCapture;

pub const PwCapture = struct {
    gpa: Allocator,
    node_id: u32,
    opts: Options,
    wake: EventWake,

    loop: *c.struct_pw_thread_loop,
    context: *c.struct_pw_context,
    core: *c.struct_pw_core,
    core_hook: c.struct_spa_hook = std.mem.zeroes(c.struct_spa_hook),
    stream: *c.struct_pw_stream,
    stream_hook: c.struct_spa_hook = std.mem.zeroes(c.struct_spa_hook),

    // Lock order is always pw_thread_loop_lock -> mu.
    mu: FutexMutex = .{},

    stream_state: wl.capture.State = .negotiating,
    negotiated: VideoFormat = .{},
    requested_size: ?[2]u32 = null,
    dmabuf_off: bool = false,
    using_dmabuf: bool = false,
    ring_gen: u32 = 1,

    shm: ShmRing,
    dmabufs: [max_dmabuf_slots]DmabufSlot = @splat(.{}),
    dmabuf_count: u8 = 0,
    dmabuf_ready: ?u8 = null,
    dmabuf_front: ?u8 = null,
    dmabuf_pinned: ?u8 = null,
    dmabuf_return_mask: u8 = 0,
    last_dmabuf_shape: ?[4]u32 = null,

    cursor_state: CursorState,

    out: wl.Frame = undefined,
    out_rect: [1]wl.capture.Rect = undefined,
    out_damage: wl.capture.Damage = .{},
    seq: u64 = 0,

    pub fn create(gpa: Allocator, node_id: u32, opts: Options) Error!*PwCapture {
        const self = try gpa.create(PwCapture);
        errdefer gpa.destroy(self);

        var wake = try EventWake.init();
        errdefer wake.deinit();

        pw_runtime.ensureInit();

        const loop = c.pw_thread_loop_new("omastation-video", null) orelse return error.Unavailable;
        errdefer c.pw_thread_loop_destroy(loop);

        const context = c.pw_context_new(c.pw_thread_loop_get_loop(loop), null, 0) orelse return error.Unavailable;
        errdefer c.pw_context_destroy(context);

        var core_props: ?*c.struct_pw_properties = null;
        if (opts.remote) |r| {
            core_props = c.pw_properties_new(c.PW_KEY_REMOTE_NAME, r.ptr, @as(?*const u8, null)) orelse return error.OutOfMemory;
        }
        const core = c.pw_context_connect(context, core_props, 0) orelse return error.Unavailable;
        errdefer _ = c.pw_core_disconnect(core);

        const stream_props = c.pw_properties_new(
            c.PW_KEY_MEDIA_TYPE,
            "Video",
            c.PW_KEY_MEDIA_CATEGORY,
            "Capture",
            c.PW_KEY_MEDIA_ROLE,
            "Screen",
            c.PW_KEY_APP_NAME,
            "omastation",
            @as(?*const u8, null),
        ) orelse return error.OutOfMemory;
        if (opts.target_serial) |serial| {
            var serial_buf: [32]u8 = undefined;
            const serial_z = formatTargetSerial(&serial_buf, serial);
            _ = c.pw_properties_set(stream_props, c.PW_KEY_TARGET_OBJECT, serial_z.ptr);
        }

        const stream = c.pw_stream_new(core, opts.name.ptr, stream_props) orelse return error.StreamFailed;
        errdefer c.pw_stream_destroy(stream);

        const initial_size: ?[2]u32 = if (opts.initial_width > 0 and opts.initial_height > 0)
            .{ opts.initial_width, opts.initial_height }
        else
            null;

        self.* = .{
            .gpa = gpa,
            .node_id = node_id,
            .opts = opts,
            .wake = wake,
            .loop = loop,
            .context = context,
            .core = core,
            .stream = stream,
            .requested_size = initial_size,
            .dmabuf_off = !opts.gpu_capture,
            .shm = ShmRing.init(gpa),
            .cursor_state = CursorState.init(gpa),
        };

        _ = c.pw_core_add_listener(core, &self.core_hook, &core_events, self);
        c.pw_stream_add_listener(stream, &self.stream_hook, &stream_events, self);

        var pod_dmabuf: [max_pod_size]u8 align(8) = undefined;
        var pod_shm: [max_pod_size]u8 align(8) = undefined;
        var params: [2][*c]const c.struct_spa_pod = undefined;
        const n_params = buildEnumFormatParamsWithFps(&pod_dmabuf, &pod_shm, &params, opts.gpu_capture, initial_size, opts.max_fps);

        const flags: c.enum_pw_stream_flags = c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS;
        const target_id: u32 = if (opts.target_serial != null) c.PW_ID_ANY else node_id;
        if (c.pw_stream_connect(stream, c.PW_DIRECTION_INPUT, target_id, flags, &params, n_params) < 0) {
            c.spa_hook_remove(&self.stream_hook);
            c.spa_hook_remove(&self.core_hook);
            return error.StreamFailed;
        }

        if (c.pw_thread_loop_start(loop) < 0) {
            _ = c.pw_stream_disconnect(stream);
            c.spa_hook_remove(&self.stream_hook);
            c.spa_hook_remove(&self.core_hook);
            return error.Unavailable;
        }

        return self;
    }

    pub fn destroy(self: *PwCapture) void {
        c.pw_thread_loop_lock(self.loop);
        self.returnPendingDmabufsLocked();
        c.spa_hook_remove(&self.stream_hook);
        c.spa_hook_remove(&self.core_hook);
        _ = c.pw_stream_disconnect(self.stream);
        c.pw_stream_destroy(self.stream);
        _ = c.pw_core_disconnect(self.core);
        c.pw_context_destroy(self.context);
        c.pw_thread_loop_unlock(self.loop);

        c.pw_thread_loop_stop(self.loop);
        c.pw_thread_loop_destroy(self.loop);

        self.shm.deinit();
        self.cursor_state.deinit();
        self.wake.deinit();
        self.gpa.destroy(self);
    }

    fn lock(self: *PwCapture) void {
        self.mu.lock();
    }

    fn unlock(self: *PwCapture) void {
        self.mu.unlock();
    }

    fn from(data: ?*anyopaque) *PwCapture {
        return @ptrCast(@alignCast(data.?));
    }

    pub fn fd(self: *const PwCapture) c_int {
        return self.wake.fd();
    }

    pub fn drainEvents(self: *PwCapture) void {
        _ = self.wake.drain();
    }

    pub fn state(self: *PwCapture) wl.capture.State {
        self.lock();
        defer self.unlock();
        return self.stream_state;
    }

    pub fn usingDmabuf(self: *PwCapture) bool {
        self.lock();
        defer self.unlock();
        return self.using_dmabuf and !self.dmabuf_off;
    }

    pub fn frameReady(self: *PwCapture) bool {
        self.lock();
        defer self.unlock();
        return self.dmabuf_ready != null or self.shm.ready != null;
    }

    pub fn hasCursorUpdate(self: *PwCapture) bool {
        self.lock();
        defer self.unlock();
        return self.cursor_state.has_pending;
    }

    pub fn requestFrame(self: *PwCapture) Error!void {
        self.lock();
        const st = self.stream_state;
        self.unlock();
        return switch (st) {
            .stopped => error.Stopped,
            .failed => error.CaptureFailed,
            else => {},
        };
    }

    pub fn takeFrame(self: *PwCapture) ?*const wl.Frame {
        var need_recycle = false;
        self.lock();
        if (self.dmabuf_ready) |idx| {
            const old_front = self.dmabuf_front;
            self.dmabuf_front = idx;
            self.dmabuf_ready = null;
            if (old_front) |of| {
                if (of != idx and of != self.dmabuf_pinned) {
                    self.dmabuf_return_mask |= @as(u8, 1) << @intCast(of);
                    need_recycle = true;
                }
            }
            const ds = &self.dmabufs[idx];
            const shape = [4]u32{ ds.bo.width, ds.bo.height, ds.bo.planes[0].stride, @backingInt(ds.format) };
            const same = if (self.last_dmabuf_shape) |lt| std.mem.eql(u32, &lt, &shape) else false;
            self.last_dmabuf_shape = shape;
            self.out_damage = ds.damage;
            if (!same) self.out_damage.setFull();
            self.out_rect[0] = .{ .x = 0, .y = 0, .width = @intCast(ds.bo.width), .height = @intCast(ds.bo.height) };
            self.out = .{
                .data = &.{},
                .dmabuf = &ds.bo,
                .width = ds.bo.width,
                .height = ds.bo.height,
                .stride = ds.bo.planes[0].stride,
                .format = ds.format,
                .transform = ds.transform,
                .y_invert = false,
                .damage = if (self.out_damage.full) &self.out_rect else self.out_damage.rects[0..self.out_damage.len],
                .presented_ns = ds.presented_ns,
                .latency_ns = 0,
                .ready_ns = ds.ready_ns,
                .seq = self.seq,
                .slot = idx,
                .ring = self.ring_gen,
            };
            self.seq += 1;
            self.unlock();
            if (need_recycle) self.recycleDmabufs();
            return &self.out;
        }

        if (self.shm.take()) |taken| {
            const s = &self.shm.slots[taken.slot];
            self.out_damage = s.damage;
            if (taken.full_damage) self.out_damage.setFull();
            self.out_rect[0] = .{ .x = 0, .y = 0, .width = @intCast(s.width), .height = @intCast(s.height) };
            const byte_len = @as(usize, s.stride) * s.height;
            self.out = .{
                .data = s.pixels[0..byte_len],
                .dmabuf = null,
                .width = s.width,
                .height = s.height,
                .stride = s.stride,
                .format = s.format,
                .transform = s.transform,
                .y_invert = false,
                .damage = if (self.out_damage.full) &self.out_rect else self.out_damage.rects[0..self.out_damage.len],
                .presented_ns = s.presented_ns,
                .latency_ns = 0,
                .ready_ns = s.ready_ns,
                .seq = self.seq,
                .slot = taken.slot,
                .ring = self.ring_gen,
            };
            self.seq += 1;
            self.unlock();
            return &self.out;
        }
        self.unlock();
        return null;
    }

    pub fn takeCursor(self: *PwCapture) ?CursorUpdate {
        self.lock();
        defer self.unlock();
        return self.cursor_state.take();
    }

    pub fn pin(self: *PwCapture, slot: u8) bool {
        var need_recycle = false;
        self.lock();
        if (self.using_dmabuf and !self.dmabuf_off and slot < self.dmabuf_count and self.dmabuf_count >= 3 and self.dmabufs[slot].dequeued) {
            const old = self.dmabuf_pinned;
            self.dmabuf_pinned = slot;
            if (old) |op| {
                if (op != slot and op != self.dmabuf_front and op != self.dmabuf_ready) {
                    self.dmabuf_return_mask |= @as(u8, 1) << @intCast(op);
                    need_recycle = true;
                }
            }
            self.unlock();
            if (need_recycle) self.recycleDmabufs();
            return true;
        }
        const old = self.dmabuf_pinned;
        self.dmabuf_pinned = null;
        if (old) |op| {
            if (op != self.dmabuf_front and op != self.dmabuf_ready) {
                self.dmabuf_return_mask |= @as(u8, 1) << @intCast(op);
                need_recycle = true;
            }
        }
        self.unlock();
        if (need_recycle) self.recycleDmabufs();
        return false;
    }

    pub fn unpin(self: *PwCapture) void {
        var need_recycle = false;
        self.lock();
        if (self.dmabuf_pinned) |op| {
            self.dmabuf_pinned = null;
            if (op != self.dmabuf_front and op != self.dmabuf_ready) {
                self.dmabuf_return_mask |= @as(u8, 1) << @intCast(op);
                need_recycle = true;
            }
        }
        self.unlock();
        if (need_recycle) self.recycleDmabufs();
    }

    pub fn resize(self: *PwCapture, width: u32, height: u32) Error!void {
        if (width == 0 or height == 0) return error.CaptureFailed;
        c.pw_thread_loop_lock(self.loop);
        defer c.pw_thread_loop_unlock(self.loop);

        self.lock();
        const allow_dma = !self.dmabuf_off;
        self.requested_size = .{ width, height };
        self.unlock();

        var pod_dmabuf: [max_pod_size]u8 align(8) = undefined;
        var pod_shm: [max_pod_size]u8 align(8) = undefined;
        var params: [2][*c]const c.struct_spa_pod = undefined;
        const n = buildEnumFormatParamsWithFps(&pod_dmabuf, &pod_shm, &params, allow_dma, .{ width, height }, self.opts.max_fps);
        if (c.pw_stream_update_params(self.stream, &params, n) < 0) {
            return error.StreamFailed;
        }
    }

    pub fn useShm(self: *PwCapture) void {
        c.pw_thread_loop_lock(self.loop);
        defer c.pw_thread_loop_unlock(self.loop);

        self.lock();
        if (self.dmabuf_off) {
            self.unlock();
            return;
        }
        self.dmabuf_off = true;
        self.using_dmabuf = false;
        const sz = self.requested_size;
        self.releaseAllDmabufsUnderMu();
        self.unlock();

        self.returnPendingDmabufsLocked();
        log.info("PipeWire capture: DMA-BUF off, renegotiating SHM", .{});

        var pod_shm: [max_pod_size]u8 align(8) = undefined;
        const p = buildVideoEnumFormatWithFps(&pod_shm, null, false, sz, self.opts.max_fps);
        var params = [_][*c]const c.struct_spa_pod{@ptrCast(p.ptr)};
        _ = c.pw_stream_update_params(self.stream, &params, params.len);
    }

    fn recycleDmabufs(self: *PwCapture) void {
        c.pw_thread_loop_lock(self.loop);
        defer c.pw_thread_loop_unlock(self.loop);
        self.returnPendingDmabufsLocked();
    }

    fn returnPendingDmabufsLocked(self: *PwCapture) void {
        var to_queue: [max_dmabuf_slots]?*c.struct_pw_buffer = @splat(null);
        var count: usize = 0;

        self.lock();
        var i: u8 = 0;
        while (i < max_dmabuf_slots) : (i += 1) {
            const bit = @as(u8, 1) << @intCast(i);
            if (self.dmabuf_return_mask & bit == 0) continue;
            self.dmabuf_return_mask &= ~bit;
            if (self.dmabufs[i].dequeued and self.dmabufs[i].pw_buf != null and
                self.dmabuf_front != i and self.dmabuf_pinned != i and self.dmabuf_ready != i)
            {
                self.dmabufs[i].dequeued = false;
                to_queue[count] = self.dmabufs[i].pw_buf;
                count += 1;
            }
        }
        self.unlock();

        for (to_queue[0..count]) |pb| {
            if (pb) |b| _ = c.pw_stream_queue_buffer(self.stream, b);
        }
    }

    fn releaseAllDmabufsUnderMu(self: *PwCapture) void {
        self.dmabuf_ready = null;
        self.dmabuf_front = null;
        self.dmabuf_pinned = null;
        var i: u8 = 0;
        while (i < max_dmabuf_slots) : (i += 1) {
            if (self.dmabufs[i].dequeued) {
                self.dmabuf_return_mask |= @as(u8, 1) << @intCast(i);
            }
        }
    }

    const core_events: c.struct_pw_core_events = .{
        .version = c.PW_VERSION_CORE_EVENTS,
        .@"error" = onCoreError,
    };

    fn onCoreError(data: ?*anyopaque, id: u32, seq: c_int, res: c_int, message: [*c]const u8) callconv(.c) void {
        _ = seq;
        const self = from(data);
        if (id != c.PW_ID_CORE) return;
        log.warn("PipeWire video core error: {s} ({d})", .{ if (message != null) std.mem.span(message) else "error", res });
        if (res == -c.EPIPE) {
            self.lock();
            self.stream_state = .failed;
            self.unlock();
            self.wake.signal();
        }
    }

    const stream_events: c.struct_pw_stream_events = .{
        .version = c.PW_VERSION_STREAM_EVENTS,
        .state_changed = onStateChanged,
        .param_changed = onParamChanged,
        .add_buffer = onAddBuffer,
        .remove_buffer = onRemoveBuffer,
        .process = onProcess,
    };

    fn onStateChanged(data: ?*anyopaque, old: c.enum_pw_stream_state, new: c.enum_pw_stream_state, err_msg: [*c]const u8) callconv(.c) void {
        _ = old;
        const self = from(data);
        const mapped: wl.capture.State = switch (new) {
            c.PW_STREAM_STATE_ERROR => .failed,
            c.PW_STREAM_STATE_UNCONNECTED => .stopped,
            c.PW_STREAM_STATE_CONNECTING, c.PW_STREAM_STATE_PAUSED => .negotiating,
            c.PW_STREAM_STATE_STREAMING => .capturing,
            else => .negotiating,
        };
        if (new == c.PW_STREAM_STATE_ERROR) {
            log.warn("PipeWire video stream error: {s}", .{if (err_msg != null) std.mem.span(err_msg) else "unknown"});
        }
        self.lock();
        self.stream_state = mapped;
        self.unlock();
        self.wake.signal();
    }

    fn onParamChanged(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
        const self = from(data);
        if (id != c.SPA_PARAM_Format or param == null) return;

        const pod_size: usize = @sizeOf(c.struct_spa_pod) + param.*.size;
        const pod_bytes: []const u8 = @as([*]const u8, @ptrCast(param))[0..pod_size];
        const vf = parseVideoFormat(pod_bytes) orelse return;
        if (vf.format == null or vf.width == 0 or vf.height == 0) return;

        if (vf.has_modifier and vf.modifier_fixation_required) {
            var pod_fix: [max_pod_size]u8 align(8) = undefined;
            var pod_shm: [max_pod_size]u8 align(8) = undefined;
            var params: [2][*c]const c.struct_spa_pod = undefined;
            var n: u32 = 0;
            self.lock();
            const allow_dma = !self.dmabuf_off;
            const sz = self.requested_size;
            self.unlock();
            if (allow_dma and vf.has_linear_modifier) {
                const pf = buildVideoEnumFormatWithFps(&pod_fix, wl.dmabuf.mod_linear, true, sz, self.opts.max_fps);
                params[n] = @ptrCast(pf.ptr);
                n += 1;
            }
            const ps = buildVideoEnumFormatWithFps(&pod_shm, null, false, sz, self.opts.max_fps);
            params[n] = @ptrCast(ps.ptr);
            n += 1;
            _ = c.pw_stream_update_params(self.stream, &params, n);
            return;
        }

        self.lock();
        const want_dma = !self.dmabuf_off and vf.has_modifier and vf.modifier == wl.dmabuf.mod_linear;
        self.negotiated = vf;
        self.using_dmabuf = want_dma;
        self.ring_gen +%= 1;
        self.unlock();

        const data_mask: i32 = if (want_dma)
            (@as(i32, 1) << c.SPA_DATA_DmaBuf)
        else
            (@as(i32, 1) << c.SPA_DATA_MemFd) | (@as(i32, 1) << c.SPA_DATA_MemPtr);

        var p_bufs_pref: [max_pod_size]u8 align(8) = undefined;
        var p_bufs_fallback: [max_pod_size]u8 align(8) = undefined;
        var p_hdr: [max_pod_size]u8 align(8) = undefined;
        var p_dmg: [max_pod_size]u8 align(8) = undefined;
        var p_cur: [max_pod_size]u8 align(8) = undefined;
        var p_xfm: [max_pod_size]u8 align(8) = undefined;

        const reg_sz: i32 = @intCast(@sizeOf(c.struct_spa_meta_region));
        const cur_min: i32 = @intCast(@sizeOf(c.struct_spa_meta_cursor) + @sizeOf(c.struct_spa_meta_bitmap));
        const cur_def: i32 = cur_min + 256 * 256 * 4;
        const cur_max: i32 = cur_min + 512 * 512 * 4;

        var params = [_][*c]const c.struct_spa_pod{
            @ptrCast(buildBuffersParamRange(&p_bufs_pref, data_mask, 4, 4, 4).ptr),
            @ptrCast(buildBuffersParamRange(&p_bufs_fallback, data_mask, 3, 2, 4).ptr),
            @ptrCast(buildMetaParam(&p_hdr, c.SPA_META_Header, @intCast(@sizeOf(c.struct_spa_meta_header)), @intCast(@sizeOf(c.struct_spa_meta_header)), @intCast(@sizeOf(c.struct_spa_meta_header))).ptr),
            @ptrCast(buildMetaParam(&p_dmg, c.SPA_META_VideoDamage, reg_sz * 16, reg_sz, reg_sz * 32).ptr),
            @ptrCast(buildMetaParam(&p_cur, c.SPA_META_Cursor, cur_def, cur_min, cur_max).ptr),
            @ptrCast(buildMetaParam(&p_xfm, c.SPA_META_VideoTransform, @intCast(@sizeOf(c.struct_spa_meta_videotransform)), @intCast(@sizeOf(c.struct_spa_meta_videotransform)), @intCast(@sizeOf(c.struct_spa_meta_videotransform))).ptr),
        };
        _ = c.pw_stream_update_params(self.stream, &params, params.len);
    }

    fn onAddBuffer(data: ?*anyopaque, pw_buf: [*c]c.struct_pw_buffer) callconv(.c) void {
        const self = from(data);
        if (pw_buf == null) return;
        self.lock();
        defer self.unlock();
        var i: u8 = 0;
        while (i < max_dmabuf_slots) : (i += 1) {
            if (self.dmabufs[i].pw_buf == null) {
                self.dmabufs[i] = .{ .pw_buf = pw_buf };
                if (i + 1 > self.dmabuf_count) self.dmabuf_count = i + 1;
                return;
            }
        }
    }

    fn onRemoveBuffer(data: ?*anyopaque, pw_buf: [*c]c.struct_pw_buffer) callconv(.c) void {
        const self = from(data);
        if (pw_buf == null) return;
        self.lock();
        defer self.unlock();
        var i: u8 = 0;
        while (i < max_dmabuf_slots) : (i += 1) {
            if (self.dmabufs[i].pw_buf == pw_buf) {
                if (self.dmabuf_ready == i) self.dmabuf_ready = null;
                if (self.dmabuf_front == i) self.dmabuf_front = null;
                if (self.dmabuf_pinned == i) self.dmabuf_pinned = null;
                self.dmabuf_return_mask &= ~(@as(u8, 1) << @intCast(i));
                self.dmabufs[i] = .{};
                self.ring_gen +%= 1;
                break;
            }
        }
        var count: u8 = 0;
        var k: u8 = 0;
        while (k < max_dmabuf_slots) : (k += 1) {
            if (self.dmabufs[k].pw_buf != null) count = k + 1;
        }
        self.dmabuf_count = count;
    }

    fn onProcess(data: ?*anyopaque) callconv(.c) void {
        const self = from(data);
        self.returnPendingDmabufsLocked();

        var latest: ?*c.struct_pw_buffer = null;
        var latest_damage: wl.capture.Damage = .{};
        var merged_damage: wl.capture.Damage = .{};
        var have_merged_damage = false;
        var wake_needed = false;

        self.lock();
        const vf = self.negotiated;
        self.unlock();

        while (c.pw_stream_dequeue_buffer(self.stream)) |b| {
            const spa_b = b.*.buffer;
            if (spa_b == null) {
                _ = c.pw_stream_queue_buffer(self.stream, b);
                continue;
            }

            if (self.extractCursorFromBuffer(spa_b)) wake_needed = true;

            if (vf.format == null or vf.width == 0 or vf.height == 0 or !hasVideoPayload(spa_b)) {
                _ = c.pw_stream_queue_buffer(self.stream, b);
                continue;
            }

            const b_dmg = extractDamageFromBuffer(spa_b, vf.width, vf.height) orelse {
                _ = c.pw_stream_queue_buffer(self.stream, b);
                continue;
            };

            if (latest) |prev| {
                if (!have_merged_damage) {
                    merged_damage = latest_damage;
                    have_merged_damage = true;
                } else {
                    merged_damage.merge(&latest_damage, vf.width, vf.height);
                }
                _ = c.pw_stream_queue_buffer(self.stream, prev);
            }
            latest = b;
            latest_damage = b_dmg;
        }

        const buf = latest orelse {
            if (wake_needed) self.wake.signal();
            return;
        };
        const spa_buf = buf.buffer;
        const fmt = vf.format.?;
        const d0 = spa_buf.*.datas[0];

        var frame_dmg = latest_damage;
        if (have_merged_damage) frame_dmg.merge(&merged_damage, vf.width, vf.height);
        const transform = extractTransformFromBuffer(spa_buf);
        const presented_ns = extractPtsFromBuffer(spa_buf);
        const ready_ns = nowNs();

        if (d0.type == c.SPA_DATA_DmaBuf) {
            switch (self.ingestDmabuf(buf, &d0, vf, fmt, transform, frame_dmg, presented_ns, ready_ns)) {
                .ready_new => {
                    self.wake.signal();
                    return;
                },
                .ready_replaced => {
                    if (wake_needed) self.wake.signal();
                    return;
                },
                .failed => {},
            }
            _ = c.pw_stream_queue_buffer(self.stream, buf);
            self.triggerShmFallbackLocked();
            if (wake_needed) self.wake.signal();
            return;
        }

        if (d0.type == c.SPA_DATA_MemFd or d0.type == c.SPA_DATA_MemPtr) {
            if (self.ingestShm(&d0, vf, fmt, transform, frame_dmg, presented_ns, ready_ns)) {
                wake_needed = true;
            }
        }

        _ = c.pw_stream_queue_buffer(self.stream, buf);
        if (wake_needed) self.wake.signal();
    }

    fn extractCursorFromBuffer(self: *PwCapture, spa_buf: [*c]c.struct_spa_buffer) bool {
        const meta = c.spa_buffer_find_meta(spa_buf, c.SPA_META_Cursor);
        if (meta == null or meta.*.data == null or meta.*.size == 0) return false;
        const meta_bytes = @as([*]const u8, @ptrCast(meta.*.data))[0..meta.*.size];
        const parsed = parseCursorMeta(meta_bytes) orelse return false;

        self.lock();
        defer self.unlock();
        return self.cursor_state.onParsed(&parsed) catch false;
    }

    const DmabufIngestResult = enum { failed, ready_new, ready_replaced };

    fn ingestDmabuf(
        self: *PwCapture,
        pw_buf: *c.struct_pw_buffer,
        d0: *const c.struct_spa_data,
        vf: VideoFormat,
        fmt: FormatInfo,
        transform: wl.proto.WlOutput.Transform,
        damage: wl.capture.Damage,
        presented_ns: u64,
        ready_ns: u64,
    ) DmabufIngestResult {
        if (d0.fd < 0 or d0.chunk == null) return .failed;
        const stride_raw = d0.chunk.*.stride;
        const stride: u32 = if (stride_raw > 0) @intCast(stride_raw) else vf.width * 4;
        if (stride < vf.width * 4 or vf.modifier != wl.dmabuf.mod_linear) return .failed;
        if (d0.chunk.*.offset % 4 != 0 or stride % 4 != 0) return .failed;

        var recycle_prev: ?*c.struct_pw_buffer = null;
        self.lock();
        if (self.dmabuf_off) {
            self.unlock();
            return .failed;
        }
        const slot_idx: u8 = blk: {
            var i: u8 = 0;
            while (i < max_dmabuf_slots) : (i += 1) {
                if (self.dmabufs[i].pw_buf == pw_buf) break :blk i;
            }
            self.unlock();
            return .failed;
        };

        const was_ready = self.dmabuf_ready != null;
        var dmg = damage;
        if (self.dmabuf_ready) |prev_idx| {
            const prev = &self.dmabufs[prev_idx];
            if (prev.bo.width == vf.width and prev.bo.height == vf.height and prev.format == fmt.shm) {
                dmg.merge(&prev.damage, vf.width, vf.height);
            } else {
                dmg.setFull();
            }
            if (prev_idx != slot_idx and prev_idx != self.dmabuf_front and prev_idx != self.dmabuf_pinned and prev.dequeued) {
                prev.dequeued = false;
                recycle_prev = prev.pw_buf;
            }
        }

        const ds = &self.dmabufs[slot_idx];
        ds.bo = .{
            .width = vf.width,
            .height = vf.height,
            .format = fmt.drm,
            .modifier = vf.modifier,
            .nplanes = 1,
        };
        ds.bo.planes[0] = .{
            .fd = @intCast(d0.fd),
            .offset = d0.chunk.*.offset,
            .stride = stride,
        };
        ds.format = fmt.shm;
        ds.transform = transform;
        ds.damage = dmg;
        ds.presented_ns = presented_ns;
        ds.ready_ns = ready_ns;
        ds.dequeued = true;
        self.dmabuf_ready = slot_idx;
        self.using_dmabuf = true;
        self.unlock();

        if (recycle_prev) |pb| _ = c.pw_stream_queue_buffer(self.stream, pb);
        return if (was_ready) .ready_replaced else .ready_new;
    }

    fn ingestShm(
        self: *PwCapture,
        d0: *const c.struct_spa_data,
        vf: VideoFormat,
        fmt: FormatInfo,
        transform: wl.proto.WlOutput.Transform,
        damage: wl.capture.Damage,
        presented_ns: u64,
        ready_ns: u64,
    ) bool {
        const chunk = d0.chunk orelse return false;
        const stride: u32 = if (chunk.*.stride > 0) @intCast(chunk.*.stride) else vf.width * 4;
        if (stride < vf.width * 4) return false;
        const needed: usize = @as(usize, stride) * vf.height;
        const offset: usize = if (d0.maxsize > 0) chunk.*.offset % d0.maxsize else chunk.*.offset;

        var mapped_ptr: ?*anyopaque = null;
        var mapped_len: usize = 0;
        defer if (mapped_ptr) |mp| {
            _ = std.c.munmap(@ptrCast(@alignCast(mp)), mapped_len);
        };

        const src_base: [*]const u8 = if (d0.data != null) blk: {
            if (offset + needed > d0.maxsize) return false;
            break :blk @as([*]const u8, @ptrCast(d0.data)) + offset;
        } else if (d0.type == c.SPA_DATA_MemFd and d0.fd >= 0) blk: {
            const total_len: usize = @as(usize, d0.mapoffset) + d0.maxsize;
            if (total_len == 0 or offset + needed > d0.maxsize) return false;
            const p = std.c.mmap(null, d0.maxsize, .{ .READ = true }, .{ .TYPE = .SHARED }, @intCast(d0.fd), @intCast(d0.mapoffset));
            if (p == std.c.MAP_FAILED) return false;
            mapped_ptr = p;
            mapped_len = d0.maxsize;
            break :blk @as([*]const u8, @ptrCast(p)) + offset;
        } else return false;

        self.lock();
        const slot_idx = self.shm.beginWrite();
        const copy_dmg = self.shm.copyDamageFor(slot_idx, vf.width, vf.height, stride, fmt.shm, needed, &damage);
        self.unlock();

        const dst = self.shm.ensureSlotBytes(slot_idx, needed) catch return false;
        ShmRing.copyFramePixels(dst, src_base, vf.width, vf.height, stride, &copy_dmg);

        self.lock();
        const was_ready = self.shm.ready != null;
        self.shm.commitWrite(slot_idx, vf.width, vf.height, stride, fmt.shm, transform, damage, presented_ns, ready_ns);
        self.unlock();
        return !was_ready;
    }

    fn triggerShmFallbackLocked(self: *PwCapture) void {
        self.lock();
        if (self.dmabuf_off) {
            self.unlock();
            return;
        }
        self.dmabuf_off = true;
        self.using_dmabuf = false;
        const sz = self.requested_size;
        self.releaseAllDmabufsUnderMu();
        self.unlock();

        self.returnPendingDmabufsLocked();
        var pod_shm: [max_pod_size]u8 align(8) = undefined;
        const p = buildVideoEnumFormatWithFps(&pod_shm, null, false, sz, self.opts.max_fps);
        var params = [_][*c]const c.struct_spa_pod{@ptrCast(p.ptr)};
        _ = c.pw_stream_update_params(self.stream, &params, params.len);
    }
};

fn hasVideoPayload(spa_buf: [*c]c.struct_spa_buffer) bool {
    if (spa_buf.*.n_datas == 0 or spa_buf.*.datas == null) return false;
    const chunk = spa_buf.*.datas[0].chunk;
    if (chunk == null) return false;
    if ((chunk.*.flags & c.SPA_CHUNK_FLAG_CORRUPTED) != 0) return false;
    if (chunk.*.size == 0 or (chunk.*.flags & c.SPA_CHUNK_FLAG_EMPTY) != 0) return false;
    return true;
}

pub fn extractDamageFromBuffer(spa_buf: [*c]c.struct_spa_buffer, width: u32, height: u32) ?wl.capture.Damage {
    const meta = c.spa_buffer_find_meta(spa_buf, c.SPA_META_VideoDamage);
    if (meta == null or meta.*.data == null) {
        var d: wl.capture.Damage = .{};
        d.setFull();
        return d;
    }
    const bytes = @as([*]const u8, @ptrCast(meta.*.data))[0..meta.*.size];
    return parseVideoDamage(bytes, width, height);
}

fn extractTransformFromBuffer(spa_buf: [*c]c.struct_spa_buffer) wl.proto.WlOutput.Transform {
    const meta = c.spa_buffer_find_meta(spa_buf, c.SPA_META_VideoTransform);
    if (meta == null or meta.*.data == null or meta.*.size < @sizeOf(c.struct_spa_meta_videotransform)) {
        return .normal;
    }
    const bytes = @as([*]const u8, @ptrCast(meta.*.data))[0..@sizeOf(c.struct_spa_meta_videotransform)];
    const xfm = std.mem.bytesToValue(c.struct_spa_meta_videotransform, bytes);
    return spaTransformToWl(xfm.transform);
}

fn extractPtsFromBuffer(spa_buf: [*c]c.struct_spa_buffer) u64 {
    const meta = c.spa_buffer_find_meta(spa_buf, c.SPA_META_Header);
    if (meta == null or meta.*.data == null or meta.*.size < @sizeOf(c.struct_spa_meta_header)) {
        return 0;
    }
    const bytes = @as([*]const u8, @ptrCast(meta.*.data))[0..@sizeOf(c.struct_spa_meta_header)];
    const hdr = std.mem.bytesToValue(c.struct_spa_meta_header, bytes);
    return if (hdr.pts > 0) @intCast(hdr.pts) else 0;
}

fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.tv_nsec));
}

const testing = std.testing;

test "pw_capture: SPA video format conversion matches wl_shm and DRM fourcc" {
    const bgrx = spaToFormat(c.SPA_VIDEO_FORMAT_BGRx).?;
    try testing.expectEqual(wl.proto.WlShm.Format.xrgb8888, bgrx.shm);
    try testing.expectEqual(wl.dmabuf.format_xrgb8888, bgrx.drm);

    const bgra = spaToFormat(c.SPA_VIDEO_FORMAT_BGRA).?;
    try testing.expectEqual(wl.proto.WlShm.Format.argb8888, bgra.shm);
    try testing.expectEqual(wl.dmabuf.format_argb8888, bgra.drm);

    const rgbx = spaToFormat(c.SPA_VIDEO_FORMAT_RGBx).?;
    try testing.expectEqual(wl.proto.WlShm.Format.xbgr8888, rgbx.shm);
    try testing.expectEqual(wl.dmabuf.format_xbgr8888, rgbx.drm);

    const rgba = spaToFormat(c.SPA_VIDEO_FORMAT_RGBA).?;
    try testing.expectEqual(wl.proto.WlShm.Format.abgr8888, rgba.shm);
    try testing.expectEqual(wl.dmabuf.format_abgr8888, rgba.drm);

    try testing.expectEqual(@as(?FormatInfo, null), spaToFormat(c.SPA_VIDEO_FORMAT_NV12));
    try testing.expectEqual(@as(?FormatInfo, null), spaToFormat(c.SPA_VIDEO_FORMAT_UNKNOWN));
}

test "pw_capture: video EnumFormat POD roundtrip (SHM, linear DMA-BUF, fixed size, and resize params)" {
    var buf: [max_pod_size]u8 align(8) = undefined;

    const shm_pod = buildVideoEnumFormat(&buf, null, false, null);
    const vf_shm = parseVideoFormat(shm_pod).?;
    try testing.expectEqual(@as(u32, c.SPA_VIDEO_FORMAT_BGRx), vf_shm.spa_format);
    try testing.expectEqual(wl.proto.WlShm.Format.xrgb8888, vf_shm.format.?.shm);
    try testing.expectEqual(@as(u32, 1920), vf_shm.width);
    try testing.expectEqual(@as(u32, 1080), vf_shm.height);
    try testing.expect(!vf_shm.has_modifier);
    try testing.expect(!vf_shm.modifier_fixation_required);

    const fixed_pod = buildVideoEnumFormat(&buf, null, false, .{ 2560, 1440 });
    const vf_fixed = parseVideoFormat(fixed_pod).?;
    try testing.expectEqual(@as(u32, 2560), vf_fixed.width);
    try testing.expectEqual(@as(u32, 1440), vf_fixed.height);
    try testing.expect(!vf_fixed.has_modifier);

    const dma_unfix = buildVideoEnumFormat(&buf, wl.dmabuf.mod_linear, false, .{ 1280, 720 });
    const vf_unfix = parseVideoFormat(dma_unfix).?;
    try testing.expect(vf_unfix.has_modifier);
    try testing.expectEqual(wl.dmabuf.mod_linear, vf_unfix.modifier);
    try testing.expect(vf_unfix.modifier_fixation_required);
    try testing.expectEqual(@as(u32, 1280), vf_unfix.width);
    try testing.expectEqual(@as(u32, 720), vf_unfix.height);

    const dma_fix = buildVideoEnumFormat(&buf, wl.dmabuf.mod_linear, true, .{ 1440, 900 });
    const vf_fix = parseVideoFormat(dma_fix).?;
    try testing.expect(vf_fix.has_modifier);
    try testing.expectEqual(wl.dmabuf.mod_linear, vf_fix.modifier);
    try testing.expect(!vf_fix.modifier_fixation_required);
    try testing.expectEqual(@as(u32, 1440), vf_fix.width);
    try testing.expectEqual(@as(u32, 900), vf_fix.height);

    var pod_dma: [max_pod_size]u8 align(8) = undefined;
    var pod_shm: [max_pod_size]u8 align(8) = undefined;
    var params: [2][*c]const c.struct_spa_pod = undefined;
    const n_gpu = buildEnumFormatParams(&pod_dma, &pod_shm, &params, true, .{ 3840, 2160 });
    try testing.expectEqual(@as(u32, 2), n_gpu);
    const p0_len = @sizeOf(c.struct_spa_pod) + params[0].*.size;
    const p1_len = @sizeOf(c.struct_spa_pod) + params[1].*.size;
    const r0 = parseVideoFormat(@as([*]const u8, @ptrCast(params[0]))[0..p0_len]).?;
    const r1 = parseVideoFormat(@as([*]const u8, @ptrCast(params[1]))[0..p1_len]).?;
    try testing.expect(r0.has_modifier and r0.width == 3840 and r0.height == 2160);
    try testing.expect(!r1.has_modifier and r1.width == 3840 and r1.height == 2160);

    const n_shm = buildEnumFormatParams(&pod_dma, &pod_shm, &params, false, .{ 1600, 900 });
    try testing.expectEqual(@as(u32, 1), n_shm);
    const s0_len = @sizeOf(c.struct_spa_pod) + params[0].*.size;
    const rs0 = parseVideoFormat(@as([*]const u8, @ptrCast(params[0]))[0..s0_len]).?;
    try testing.expect(!rs0.has_modifier and rs0.width == 1600 and rs0.height == 900);

    var sbuf: [32]u8 = undefined;
    try testing.expectEqualStrings("4294967297", formatTargetSerial(&sbuf, (@as(u64, 1) << 32) | 1));

    var multi_buf: [max_pod_size]u8 align(8) = undefined;
    var mb: PodBuilder = .{ .buf = &multi_buf };
    mb.beginObject(c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_Format);
    mb.propId(c.SPA_FORMAT_mediaType, c.SPA_MEDIA_TYPE_video);
    mb.propId(c.SPA_FORMAT_mediaSubtype, c.SPA_MEDIA_SUBTYPE_raw);
    mb.propId(c.SPA_FORMAT_VIDEO_format, c.SPA_VIDEO_FORMAT_BGRx);
    mb.propChoiceLongs(
        c.SPA_FORMAT_VIDEO_modifier,
        c.SPA_POD_PROP_FLAG_MANDATORY | c.SPA_POD_PROP_FLAG_DONT_FIXATE,
        c.SPA_CHOICE_Enum,
        &.{ 0x0200_0000_0000_0001, 0x0200_0000_0000_0001, 0 },
    );
    const vf_multi = parseVideoFormat(mb.endObject()).?;
    try testing.expect(vf_multi.has_modifier and vf_multi.modifier_fixation_required and vf_multi.has_linear_modifier);

    for (0..dma_fix.len) |n| _ = parseVideoFormat(dma_fix[0..n]);
}

test "pw_capture: SPA_META_VideoDamage clipping, terminator, 0-rect cursor-only skip, absent fallback, and overflow collapse" {
    const regs = [_]c.struct_spa_meta_region{
        .{ .region = .{ .position = .{ .x = -10, .y = 20 }, .size = .{ .width = 50, .height = 30 } } },
        .{ .region = .{ .position = .{ .x = 1900, .y = 1070 }, .size = .{ .width = 100, .height = 50 } } },
        .{ .region = .{ .position = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } } },
        .{ .region = .{ .position = .{ .x = 500, .y = 500 }, .size = .{ .width = 10, .height = 10 } } },
    };
    const d1 = parseVideoDamage(std.mem.sliceAsBytes(&regs), 1920, 1080).?;
    try testing.expect(!d1.full);
    try testing.expectEqual(@as(usize, 2), d1.len);
    try testing.expectEqual(wl.capture.Rect{ .x = 0, .y = 20, .width = 40, .height = 30 }, d1.rects[0]);
    try testing.expectEqual(wl.capture.Rect{ .x = 1900, .y = 1070, .width = 20, .height = 10 }, d1.rects[1]);

    try testing.expectEqual(@as(?wl.capture.Damage, null), parseVideoDamage(&.{}, 1920, 1080));
    const zero_rect = [_]c.struct_spa_meta_region{
        .{ .region = .{ .position = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } } },
    };
    try testing.expectEqual(@as(?wl.capture.Damage, null), parseVideoDamage(std.mem.sliceAsBytes(&zero_rect), 1920, 1080));

    const oob = [_]c.struct_spa_meta_region{
        .{ .region = .{ .position = .{ .x = 5000, .y = 5000 }, .size = .{ .width = 20, .height = 20 } } },
    };
    try testing.expectEqual(@as(?wl.capture.Damage, null), parseVideoDamage(std.mem.sliceAsBytes(&oob), 1920, 1080));

    var no_meta_buf = std.mem.zeroes(c.struct_spa_buffer);
    const fallback = extractDamageFromBuffer(&no_meta_buf, 1920, 1080).?;
    try testing.expect(fallback.full);

    var zero_rect_mut = zero_rect;
    var meta_entry = c.struct_spa_meta{
        .type = c.SPA_META_VideoDamage,
        .size = @sizeOf(@TypeOf(zero_rect_mut)),
        .data = @ptrCast(&zero_rect_mut),
    };
    var cursor_only_buf = std.mem.zeroes(c.struct_spa_buffer);
    cursor_only_buf.n_metas = 1;
    cursor_only_buf.metas = &meta_entry;
    try testing.expectEqual(@as(?wl.capture.Damage, null), extractDamageFromBuffer(&cursor_only_buf, 1920, 1080));

    var many: [wl.capture.Damage.capacity + 2]c.struct_spa_meta_region = undefined;
    for (&many, 0..) |*m, i| {
        m.* = .{ .region = .{ .position = .{ .x = @intCast(i * 10), .y = 0 }, .size = .{ .width = 5, .height = 5 } } };
    }
    const d_over = parseVideoDamage(std.mem.sliceAsBytes(&many), 1920, 1080).?;
    try testing.expect(d_over.full);
}

fn buildCursorMetaBuf(
    buf: []u8,
    id: u32,
    pos_x: i32,
    pos_y: i32,
    hot_x: i32,
    hot_y: i32,
    include_bitmap: bool,
    fmt: u32,
    w: u32,
    h: u32,
    bitmap_offset_zero: bool,
    rgba_pixel: [4]u8,
) []const u8 {
    const hdr_sz = @sizeOf(c.struct_spa_meta_cursor);
    const bm_sz = @sizeOf(c.struct_spa_meta_bitmap);
    const cur = c.struct_spa_meta_cursor{
        .id = id,
        .flags = 0,
        .position = .{ .x = pos_x, .y = pos_y },
        .hotspot = .{ .x = hot_x, .y = hot_y },
        .bitmap_offset = if (include_bitmap) hdr_sz else 0,
    };
    @memcpy(buf[0..hdr_sz], std.mem.asBytes(&cur));
    if (!include_bitmap) return buf[0..hdr_sz];

    const bm = c.struct_spa_meta_bitmap{
        .format = fmt,
        .size = .{ .width = w, .height = h },
        .stride = @intCast(w * 4),
        .offset = if (bitmap_offset_zero) 0 else bm_sz,
    };
    @memcpy(buf[hdr_sz .. hdr_sz + bm_sz], std.mem.asBytes(&bm));
    if (bitmap_offset_zero or w == 0 or h == 0) return buf[0 .. hdr_sz + bm_sz];

    const pix_off = hdr_sz + bm_sz;
    const npix = @as(usize, w) * h;
    for (0..npix) |i| {
        buf[pix_off + i * 4 ..][0..4].* = rgba_pixel;
    }
    return buf[0 .. pix_off + npix * 4];
}

test "pw_capture: SPA_META_Cursor parsing (visible, RGBA->BGRA swizzle, hotspot clamp, hidden, dedup, Tracker integration)" {
    var raw: [512]u8 = undefined;

    const none_bytes = buildCursorMetaBuf(&raw, 0, 10, 20, 0, 0, false, 0, 0, 0, false, .{ 0, 0, 0, 0 });
    try testing.expect(parseCursorMeta(none_bytes) == null);

    const vis_bytes = buildCursorMetaBuf(&raw, 42, 300, 400, 99, -5, true, c.SPA_VIDEO_FORMAT_RGBA, 4, 4, false, .{ 0x11, 0x22, 0x33, 0xFF });
    const parsed = parseCursorMeta(vis_bytes).?;
    try testing.expectEqual(@as(u32, 42), parsed.id);
    try testing.expect(parsed.has_bitmap and parsed.visible);
    try testing.expectEqual(@as(i32, 3), parsed.hot_x);
    try testing.expectEqual(@as(i32, 0), parsed.hot_y);

    var cs = CursorState.init(testing.allocator);
    defer cs.deinit();
    var tracker = cursor_mod.Tracker.init(testing.allocator, .auto);
    defer tracker.deinit();

    try testing.expect(try cs.onParsed(&parsed));
    const upd1 = cs.take().?;
    try testing.expect(upd1.shape_changed and upd1.visible and upd1.has_position);
    try testing.expectEqual(@as(i32, 300), upd1.pos_x);
    try testing.expectEqual(@as(i32, 400), upd1.pos_y);
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0xFF }, upd1.pixels[0..4]);

    try testing.expect(try applyCursorShape(&tracker, &upd1, 100));
    try testing.expect(!tracker.painting and tracker.works and !tracker.hidden);
    try testing.expectEqual(@as(u16, 3), tracker.image.?.hot_x);

    try testing.expect(!try cs.onParsed(&parsed));
    try testing.expect(cs.take() == null);

    const move_bytes = buildCursorMetaBuf(&raw, 42, 350, 420, 0, 0, false, 0, 0, 0, false, .{ 0, 0, 0, 0 });
    const parsed_move = parseCursorMeta(move_bytes).?;
    try testing.expect(!parsed_move.has_bitmap);
    try testing.expect(try cs.onParsed(&parsed_move));
    const upd2 = cs.take().?;
    try testing.expect(!upd2.shape_changed and upd2.has_position);
    try testing.expect(upd2.visible);
    try testing.expectEqual(@as(u32, 4), upd2.width);
    try testing.expectEqual(@as(u32, 4), upd2.height);
    try testing.expectEqual(@as(i32, 3), upd2.hot_x);
    try testing.expectEqual(@as(i32, 0), upd2.hot_y);
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0xFF }, upd2.pixels[0..4]);
    try testing.expectEqual(@as(i32, 350), upd2.pos_x);
    try testing.expect(!try applyCursorShape(&tracker, &upd2, 150));
    try testing.expect(!tracker.hidden);

    const hide_bytes = buildCursorMetaBuf(&raw, 43, 350, 420, 0, 0, true, 0, 0, 0, true, .{ 0, 0, 0, 0 });
    const parsed_hide = parseCursorMeta(hide_bytes).?;
    try testing.expect(parsed_hide.has_bitmap and !parsed_hide.visible);
    try testing.expect(try cs.onParsed(&parsed_hide));
    const upd3 = cs.take().?;
    try testing.expect(upd3.shape_changed and !upd3.visible);
    _ = try applyCursorShape(&tracker, &upd3, 200);
    try testing.expect(tracker.hidden);
}

test "pw_capture: ShmRing triple-buffered lifecycle preserves front slot and merges unread damage" {
    var ring = ShmRing.init(testing.allocator);
    defer ring.deinit();

    const s0 = ring.beginWrite();
    const p0 = try ring.ensureSlotBytes(s0, 16 * 16 * 4);
    @memset(p0, 0xAA);
    var d1: wl.capture.Damage = .{};
    d1.add(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, 16, 16);
    ring.commitWrite(s0, 16, 16, 64, .xrgb8888, .normal, d1, 1000, 1001);

    const t1 = ring.take().?;
    try testing.expectEqual(s0, t1.slot);
    try testing.expect(t1.full_damage);
    try testing.expectEqual(@as(u8, 0xAA), ring.slots[t1.slot].pixels[0]);

    const s1 = ring.beginWrite();
    try testing.expect(s1 != s0);
    const p1 = try ring.ensureSlotBytes(s1, 16 * 16 * 4);
    @memset(p1, 0xBB);
    var d2: wl.capture.Damage = .{};
    d2.add(.{ .x = 2, .y = 2, .width = 4, .height = 4 }, 16, 16);
    ring.commitWrite(s1, 16, 16, 64, .xrgb8888, .normal, d2, 2000, 2001);

    const s2 = ring.beginWrite();
    try testing.expect(s2 != s0 and s2 != s1);
    const p2 = try ring.ensureSlotBytes(s2, 16 * 16 * 4);
    @memset(p2, 0xCC);
    var d3: wl.capture.Damage = .{};
    d3.add(.{ .x = 10, .y = 10, .width = 4, .height = 4 }, 16, 16);
    ring.commitWrite(s2, 16, 16, 64, .xrgb8888, .normal, d3, 3000, 3001);

    try testing.expectEqual(@as(u8, 0xAA), ring.slots[s0].pixels[0]);

    const t2 = ring.take().?;
    try testing.expectEqual(s2, t2.slot);
    try testing.expect(!t2.full_damage);
    try testing.expectEqual(@as(u8, 0xCC), ring.slots[t2.slot].pixels[0]);
    try testing.expectEqual(@as(usize, 2), ring.slots[t2.slot].damage.len);
    try testing.expect(ring.take() == null);
}

test "pw_capture: EventWake eventfd signal, poll readability, and non-blocking drain" {
    var wake = try EventWake.init();
    defer wake.deinit();
    try testing.expect(wake.fd() >= 0);

    var pfd = c.struct_pollfd{ .fd = wake.fd(), .events = c.POLLIN, .revents = 0 };
    try testing.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
    try testing.expect(!wake.drain());

    wake.signal();
    wake.signal();
    try testing.expectEqual(@as(c_int, 1), c.poll(&pfd, 1, 0));
    try testing.expect(pfd.revents & c.POLLIN != 0);
    try testing.expect(wake.drain());
    try testing.expectEqual(@as(c_int, 0), c.poll(&pfd, 1, 0));
    try testing.expect(!wake.drain());
}

test "pw_capture: maxFpsForInterval, SPA_FORMAT_VIDEO_maxFramerate, and 4-buffer negotiation PODs" {
    try testing.expectEqual(@as(u32, 60), maxFpsForInterval(0));
    try testing.expectEqual(@as(u32, 33), maxFpsForInterval(31));
    try testing.expectEqual(@as(u32, 63), maxFpsForInterval(16));
    try testing.expectEqual(@as(u32, 125), maxFpsForInterval(8));
    try testing.expectEqual(@as(u32, 5), maxFpsForInterval(200));

    var pod: [max_pod_size]u8 align(8) = undefined;
    const fmt_pod = buildVideoEnumFormatWithFps(&pod, wl.dmabuf.mod_linear, false, .{ 1920, 1080 }, 33);
    try testing.expect(fmt_pod.len <= max_pod_size);
    const vf = parseVideoFormat(fmt_pod).?;
    try testing.expectEqual(@as(u32, 1920), vf.width);
    try testing.expectEqual(@as(u32, 1080), vf.height);
    try testing.expect(vf.has_modifier and vf.modifier_fixation_required);

    var saw_max_fps = false;
    var at: usize = 16;
    while (at + 16 <= fmt_pod.len) {
        const key = std.mem.readInt(u32, fmt_pod[at..][0..4], .native);
        const vsize = std.mem.readInt(u32, fmt_pod[at + 8 ..][0..4], .native);
        if (key == c.SPA_FORMAT_VIDEO_maxFramerate) {
            saw_max_fps = true;
            const def_num = std.mem.readInt(u32, fmt_pod[at + 16 + 16 ..][0..4], .native);
            const max_num = std.mem.readInt(u32, fmt_pod[at + 16 + 32 ..][0..4], .native);
            try testing.expectEqual(@as(u32, 33), def_num);
            try testing.expectEqual(@as(u32, 33), max_num);
        }
        at += 16 + ((vsize + 7) & ~@as(usize, 7));
    }
    try testing.expect(saw_max_fps);

    const bpod_exact = buildBuffersParamRange(&pod, 1 << c.SPA_DATA_DmaBuf, 4, 4, 4);
    var saw_exact = false;
    at = 16;
    while (at + 16 <= bpod_exact.len) {
        const key = std.mem.readInt(u32, bpod_exact[at..][0..4], .native);
        const vsize = std.mem.readInt(u32, bpod_exact[at + 8 ..][0..4], .native);
        const vtype = std.mem.readInt(u32, bpod_exact[at + 12 ..][0..4], .native);
        if (key == c.SPA_PARAM_BUFFERS_buffers) {
            saw_exact = true;
            try testing.expectEqual(@as(u32, c.SPA_TYPE_Int), vtype);
            try testing.expectEqual(@as(i32, 4), std.mem.readInt(i32, bpod_exact[at + 16 ..][0..4], .native));
        }
        at += 16 + ((vsize + 7) & ~@as(usize, 7));
    }
    try testing.expect(saw_exact);

    const bpod = buildBuffersParam(&pod, 1 << c.SPA_DATA_DmaBuf);
    var saw_bufs = false;
    at = 16;
    while (at + 16 <= bpod.len) {
        const key = std.mem.readInt(u32, bpod[at..][0..4], .native);
        const vsize = std.mem.readInt(u32, bpod[at + 8 ..][0..4], .native);
        if (key == c.SPA_PARAM_BUFFERS_buffers) {
            saw_bufs = true;
            const def_v = std.mem.readInt(i32, bpod[at + 16 + 16 ..][0..4], .native);
            const min_v = std.mem.readInt(i32, bpod[at + 16 + 20 ..][0..4], .native);
            const max_v = std.mem.readInt(i32, bpod[at + 16 + 24 ..][0..4], .native);
            try testing.expectEqual(@as(i32, 4), def_v);
            try testing.expectEqual(@as(i32, 3), min_v);
            try testing.expectEqual(@as(i32, 4), max_v);
        }
        at += 16 + ((vsize + 7) & ~@as(usize, 7));
    }
    try testing.expect(saw_bufs);
}

test "pw_capture: ShmRing per-slot pending_copy tracks cross-slot damage and avoids full copies" {
    var ring = ShmRing.init(testing.allocator);
    defer ring.deinit();

    const w: u32 = 16;
    const h: u32 = 16;
    const stride: u32 = w * 4;
    const nbytes: usize = stride * h;
    var src: [nbytes]u8 = @splat(0x10);

    {
        const s0 = ring.beginWrite();
        var d0: wl.capture.Damage = .{};
        d0.setFull();
        const cd0 = ring.copyDamageFor(s0, w, h, stride, .xrgb8888, nbytes, &d0);
        try testing.expect(cd0.full);
        const dst0 = try ring.ensureSlotBytes(s0, nbytes);
        ShmRing.copyFramePixels(dst0, &src, w, h, stride, &cd0);
        ring.commitWrite(s0, w, h, stride, .xrgb8888, .normal, d0, 1, 1);
        _ = ring.take().?;
    }

    for (0..4) |y| @memset(src[y * stride ..][0..16], 0x55);
    var dA: wl.capture.Damage = .{};
    dA.add(.{ .x = 0, .y = 0, .width = 4, .height = 4 }, w, h);
    const s1 = ring.beginWrite();
    const cd1 = ring.copyDamageFor(s1, w, h, stride, .xrgb8888, nbytes, &dA);
    try testing.expect(cd1.full);
    const dst1 = try ring.ensureSlotBytes(s1, nbytes);
    ShmRing.copyFramePixels(dst1, &src, w, h, stride, &cd1);
    ring.commitWrite(s1, w, h, stride, .xrgb8888, .normal, dA, 2, 2);
    _ = ring.take().?;

    for (8..12) |y| @memset(src[y * stride + 8 * 4 ..][0..16], 0x99);
    var dB: wl.capture.Damage = .{};
    dB.add(.{ .x = 8, .y = 8, .width = 4, .height = 4 }, w, h);
    const sB = ring.beginWrite();
    try testing.expect(sB != s1);
    const cdB = ring.copyDamageFor(sB, w, h, stride, .xrgb8888, nbytes, &dB);
    try testing.expect(!cdB.full and cdB.len == 2);
    const dstB = try ring.ensureSlotBytes(sB, nbytes);
    dstB[15 * stride + 15 * 4] = 0xFE;
    ShmRing.copyFramePixels(dstB, &src, w, h, stride, &cdB);
    try testing.expectEqual(@as(u8, 0xFE), dstB[15 * stride + 15 * 4]);
    dstB[15 * stride + 15 * 4] = 0x10;
    try testing.expectEqualSlices(u8, &src, dstB);
    ring.commitWrite(sB, w, h, stride, .xrgb8888, .normal, dB, 3, 3);
    _ = ring.take().?;
}

test "pw_capture: FutexMutex mutual exclusion under contention" {
    const Ctx = struct {
        mu: FutexMutex = .{},
        counter: u64 = 0,
        fn worker(ctx: *@This()) void {
            for (0..5000) |_| {
                ctx.mu.lock();
                ctx.counter += 1;
                ctx.mu.unlock();
            }
        }
    };
    var ctx: Ctx = .{};
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Ctx.worker, .{&ctx});
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u64, 20_000), ctx.counter);
}
