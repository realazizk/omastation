const std = @import("std");
const c = @import("c");

const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    IoFailed,
    PathTooLong,
    InvalidBackup,
};

pub const absent_sentinel = "ABSENT\n";
const present_prefix = "PRESENT\n";

const max_file_bytes: usize = 4 * 1024 * 1024;
var tmp_seq = std.atomic.Value(u32).init(1);

const Line = struct {
    start: usize,
    content_end: usize,
    end: usize,

    fn raw(l: Line, content: []const u8) []const u8 {
        return content[l.start..l.end];
    }

    fn text(l: Line, content: []const u8) []const u8 {
        return content[l.start..l.content_end];
    }

    fn eol(l: Line, content: []const u8) []const u8 {
        return content[l.content_end..l.end];
    }
};

const LineIter = struct {
    content: []const u8,
    pos: usize = 0,

    fn next(it: *LineIter) ?Line {
        if (it.pos >= it.content.len) return null;
        const start = it.pos;
        const nl = std.mem.indexOfScalarPos(u8, it.content, start, '\n');
        if (nl) |idx| {
            const content_end = if (idx > start and it.content[idx - 1] == '\r') idx - 1 else idx;
            it.pos = idx + 1;
            return .{ .start = start, .content_end = content_end, .end = idx + 1 };
        }
        it.pos = it.content.len;
        const content_end = if (it.content.len > start and it.content[it.content.len - 1] == '\r')
            it.content.len - 1
        else
            it.content.len;
        return .{ .start = start, .content_end = content_end, .end = it.content.len };
    }
};

fn normalizeGroup(group: []const u8) []const u8 {
    if (group.len >= 2 and group[0] == '[' and group[group.len - 1] == ']') {
        return group[1 .. group.len - 1];
    }
    return group;
}

fn trimSpaces(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn parseGroupHeader(text: []const u8) ?[]const u8 {
    const t = trimSpaces(text);
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') {
        return t[1 .. t.len - 1];
    }
    return null;
}

const KeyValue = struct {
    indent: []const u8,
    key: []const u8,
    value: []const u8,
};

fn parseKeyValue(text: []const u8) ?KeyValue {
    const t = trimSpaces(text);
    if (t.len == 0 or t[0] == '#' or t[0] == ';' or t[0] == '[') return null;
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse return null;
    const raw_key = text[0..eq];
    const key = trimSpaces(raw_key);
    if (key.len == 0) return null;
    var indent_len: usize = 0;
    while (indent_len < raw_key.len and (raw_key[indent_len] == ' ' or raw_key[indent_len] == '\t')) : (indent_len += 1) {}
    const val = trimSpaces(text[eq + 1 ..]);
    return .{
        .indent = text[0..indent_len],
        .key = key,
        .value = val,
    };
}

fn detectEol(content: []const u8) []const u8 {
    var it: LineIter = .{ .content = content };
    while (it.next()) |line| {
        const e = line.eol(content);
        if (e.len > 0) return e;
    }
    return "\n";
}

pub fn get(content: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    const want_group = normalizeGroup(group);
    var cur_group: []const u8 = "";
    var found: ?[]const u8 = null;
    var it: LineIter = .{ .content = content };
    while (it.next()) |line| {
        const text = line.text(content);
        if (parseGroupHeader(text)) |hdr| {
            cur_group = hdr;
            continue;
        }
        if (!std.mem.eql(u8, cur_group, want_group)) continue;
        if (parseKeyValue(text)) |kv| {
            if (std.mem.eql(u8, kv.key, key)) found = kv.value;
        }
    }
    return found;
}

pub fn set(gpa: Allocator, content: []const u8, group: []const u8, key: []const u8, value: []const u8) Allocator.Error![]u8 {
    const want_group = normalizeGroup(group);
    const eol = detectEol(content);

    var cur_group: []const u8 = "";
    var last_match_start: ?usize = null;
    var group_found = want_group.len == 0;
    var group_insert_after: usize = 0;
    var group_insert_needs_eol = false;
    var group_indent: []const u8 = "";

    var it: LineIter = .{ .content = content };
    while (it.next()) |line| {
        const text = line.text(content);
        if (parseGroupHeader(text)) |hdr| {
            cur_group = hdr;
            if (std.mem.eql(u8, cur_group, want_group)) {
                group_found = true;
                group_insert_after = line.end;
                group_insert_needs_eol = line.eol(content).len == 0;
                group_indent = "";
            }
            continue;
        }
        if (!std.mem.eql(u8, cur_group, want_group)) continue;
        if (parseKeyValue(text)) |kv| {
            group_insert_after = line.end;
            group_insert_needs_eol = line.eol(content).len == 0;
            group_indent = kv.indent;
            if (std.mem.eql(u8, kv.key, key)) {
                last_match_start = line.start;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, content.len + group.len + key.len + value.len + 16);

    if (last_match_start) |target_start| {
        cur_group = "";
        var it2: LineIter = .{ .content = content };
        while (it2.next()) |line| {
            const text = line.text(content);
            if (parseGroupHeader(text)) |hdr| {
                cur_group = hdr;
                try out.appendSlice(gpa, line.raw(content));
                continue;
            }
            if (std.mem.eql(u8, cur_group, want_group)) {
                if (parseKeyValue(text)) |kv| {
                    if (std.mem.eql(u8, kv.key, key)) {
                        if (line.start == target_start) {
                            try out.appendSlice(gpa, kv.indent);
                            try out.appendSlice(gpa, key);
                            try out.append(gpa, '=');
                            try out.appendSlice(gpa, value);
                            try out.appendSlice(gpa, line.eol(content));
                        }
                        continue;
                    }
                }
            }
            try out.appendSlice(gpa, line.raw(content));
        }
        return out.toOwnedSlice(gpa);
    }

    if (group_found) {
        try out.appendSlice(gpa, content[0..group_insert_after]);
        if (group_insert_needs_eol) try out.appendSlice(gpa, eol);
        try out.appendSlice(gpa, group_indent);
        try out.appendSlice(gpa, key);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, value);
        try out.appendSlice(gpa, eol);
        try out.appendSlice(gpa, content[group_insert_after..]);
        return out.toOwnedSlice(gpa);
    }

    try out.appendSlice(gpa, content);
    if (content.len > 0) {
        if (!std.mem.endsWith(u8, content, "\n")) {
            try out.appendSlice(gpa, eol);
        }
        const already_blank = std.mem.endsWith(u8, out.items, "\n\n") or std.mem.endsWith(u8, out.items, "\r\n\r\n");
        if (!already_blank) {
            try out.appendSlice(gpa, eol);
        }
    }
    try out.append(gpa, '[');
    try out.appendSlice(gpa, want_group);
    try out.append(gpa, ']');
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, key);
    try out.append(gpa, '=');
    try out.appendSlice(gpa, value);
    try out.appendSlice(gpa, eol);
    return out.toOwnedSlice(gpa);
}

pub fn remove(gpa: Allocator, content: []const u8, group: []const u8, key: []const u8) Allocator.Error![]u8 {
    const want_group = normalizeGroup(group);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, content.len);

    var cur_group: []const u8 = "";
    var it: LineIter = .{ .content = content };
    while (it.next()) |line| {
        const text = line.text(content);
        if (parseGroupHeader(text)) |hdr| {
            cur_group = hdr;
            try out.appendSlice(gpa, line.raw(content));
            continue;
        }
        if (std.mem.eql(u8, cur_group, want_group)) {
            if (parseKeyValue(text)) |kv| {
                if (std.mem.eql(u8, kv.key, key)) continue;
            }
        }
        try out.appendSlice(gpa, line.raw(content));
    }
    return out.toOwnedSlice(gpa);
}

pub fn readFile(gpa: Allocator, path: [:0]const u8) Error!?[]u8 {
    const fd = while (true) {
        const r = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (r >= 0) break r;
        const err = c.__errno_location().*;
        if (err == c.EINTR) continue;
        if (err == c.ENOENT) return null;
        return error.IoFailed;
    };
    defer _ = c.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            return error.IoFailed;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (out.items.len + count > max_file_bytes) return error.IoFailed;
        try out.appendSlice(gpa, buf[0..count]);
    }
    return try out.toOwnedSlice(gpa);
}

pub fn ensureParentDir(path: []const u8) Error!void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    if (slash == 0) return;
    const dir = path[0..slash];
    if (dir.len >= 4096) return error.PathTooLong;
    var buf: [4096]u8 = undefined;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;

    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i < dir.len and buf[i] != '/') continue;
        const saved = buf[i];
        buf[i] = 0;
        if (c.mkdir(@ptrCast(&buf), 0o700) != 0) {
            const err = c.__errno_location().*;
            if (err != c.EEXIST) {
                buf[i] = saved;
                return error.IoFailed;
            }
        }
        buf[i] = saved;
    }
}

pub fn writeAtomic(path: [:0]const u8, data: []const u8) Error!void {
    try ensureParentDir(path);

    var mode: c.mode_t = 0o600;
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) == 0) {
        mode = st.st_mode & 0o777;
    }

    var tmp_buf: [4096]u8 = undefined;
    const pid = c.getpid();
    var fd: c_int = -1;
    var tmp_z: [:0]const u8 = undefined;
    var attempt: u32 = 0;
    while (attempt < 16) : (attempt += 1) {
        const seq = tmp_seq.fetchAdd(1, .monotonic);
        tmp_z = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp.{d}.{d}", .{ path, pid, seq }, 0) catch return error.PathTooLong;
        const r = c.open(tmp_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, mode);
        if (r >= 0) {
            fd = r;
            break;
        }
        const err = c.__errno_location().*;
        if (err == c.EINTR or err == c.EEXIST) continue;
        return error.IoFailed;
    }
    if (fd < 0) return error.IoFailed;

    var unlink_tmp = true;
    defer if (unlink_tmp) {
        _ = c.unlink(tmp_z.ptr);
    };

    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            _ = c.close(fd);
            return error.IoFailed;
        }
        off += @intCast(n);
    }
    _ = c.fsync(fd);
    if (c.close(fd) != 0) return error.IoFailed;

    if (c.rename(tmp_z.ptr, path.ptr) != 0) return error.IoFailed;
    unlink_tmp = false;
}

pub fn saveBackup(gpa: Allocator, backup_path: [:0]const u8, target_path: [:0]const u8) Error!void {
    const existing = try readFile(gpa, target_path);
    if (existing) |bytes| {
        defer gpa.free(bytes);
        const payload = try gpa.alloc(u8, present_prefix.len + bytes.len);
        defer gpa.free(payload);
        @memcpy(payload[0..present_prefix.len], present_prefix);
        @memcpy(payload[present_prefix.len..], bytes);
        try writeAtomic(backup_path, payload);
    } else {
        try writeAtomic(backup_path, absent_sentinel);
    }
}

pub fn hasBackup(backup_path: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.stat(backup_path.ptr, &st) == 0;
}

pub fn restoreBackup(gpa: Allocator, backup_path: [:0]const u8, target_path: [:0]const u8) Error!bool {
    const raw = (try readFile(gpa, backup_path)) orelse return false;
    defer gpa.free(raw);

    if (std.mem.eql(u8, raw, absent_sentinel)) {
        if (c.unlink(target_path.ptr) != 0) {
            const err = c.__errno_location().*;
            if (err != c.ENOENT) return error.IoFailed;
        }
    } else if (std.mem.startsWith(u8, raw, present_prefix)) {
        try writeAtomic(target_path, raw[present_prefix.len..]);
    } else {
        return error.InvalidBackup;
    }

    _ = c.unlink(backup_path.ptr);
    return true;
}

const testing = std.testing;

fn makeTempDir(buf: *[128]u8, tag: []const u8) ![:0]const u8 {
    const seq = tmp_seq.fetchAdd(1, .monotonic);
    const p = try std.fmt.bufPrintSentinel(buf, "/tmp/omastation-ini-test-{d}-{d}-{s}", .{ c.getpid(), seq, tag }, 0);
    if (c.mkdir(p.ptr, 0o700) != 0) return error.IoFailed;
    return p;
}

fn removeTree(dir: [:0]const u8) void {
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

test "ini: empty content get returns null and set creates section" {
    try testing.expectEqual(@as(?[]const u8, null), get("", "MouseBindings", "CommandAllKey"));
    const out = try set(testing.allocator, "", "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("[MouseBindings]\nCommandAllKey=Alt\n", out);
    try testing.expectEqualStrings("Alt", get(out, "MouseBindings", "CommandAllKey").?);
}

test "ini: missing file readFile returns null" {
    const data = try readFile(testing.allocator, "/tmp/omastation-nonexistent-ini-999999");
    try testing.expectEqual(@as(?[]const u8, null), data);
}

test "ini: preserves comments, blank lines, and unrelated groups/keys verbatim" {
    const src =
        \\# KWin configuration
        \\; semicolon comment
        \\
        \\[Compositing]
        \\Backend=OpenGL
        \\
        \\[MouseBindings]
        \\# Keep this comment
        \\CommandActiveTitlebar1=Raise
        \\CommandAllKey=Meta
        \\CommandAll1=Move
        \\
        \\[Windows]
        \\FocusPolicy=ClickToFocus
        \\
    ;
    const out = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    const expected =
        \\# KWin configuration
        \\; semicolon comment
        \\
        \\[Compositing]
        \\Backend=OpenGL
        \\
        \\[MouseBindings]
        \\# Keep this comment
        \\CommandActiveTitlebar1=Raise
        \\CommandAllKey=Alt
        \\CommandAll1=Move
        \\
        \\[Windows]
        \\FocusPolicy=ClickToFocus
        \\
    ;
    try testing.expectEqualStrings(expected, out);
}

test "ini: preserves CRLF line endings when updating and appending" {
    const src = "[MouseBindings]\r\nCommandAll1=Move\r\n";
    const s1 = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(s1);
    try testing.expectEqualStrings("[MouseBindings]\r\nCommandAll1=Move\r\nCommandAllKey=Alt\r\n", s1);

    const s2 = try set(testing.allocator, s1, "Layout", "Use", "true");
    defer testing.allocator.free(s2);
    try testing.expectEqualStrings("[MouseBindings]\r\nCommandAll1=Move\r\nCommandAllKey=Alt\r\n\r\n[Layout]\r\nUse=true\r\n", s2);
    try testing.expectEqualStrings("Alt", get(s2, "MouseBindings", "CommandAllKey").?);
    try testing.expectEqualStrings("true", get(s2, "Layout", "Use").?);
}

test "ini: nested KDE group syntax [Group][SubGroup] works with or without outer brackets" {
    const src =
        \\[Libinput][1234][5678][Virtual Touch]
        \\Enabled=true
        \\
        \\[Plugins][kwin4_effect_blur]
        \\BlurStrength=5
        \\
    ;
    try testing.expectEqualStrings("true", get(src, "Libinput][1234][5678][Virtual Touch", "Enabled").?);
    try testing.expectEqualStrings("true", get(src, "[Libinput][1234][5678][Virtual Touch]", "Enabled").?);

    const out = try set(testing.allocator, src, "Plugins][kwin4_effect_blur", "BlurStrength", "8");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("8", get(out, "Plugins][kwin4_effect_blur", "BlurStrength").?);

    const out2 = try set(testing.allocator, out, "Containments][1][General", "immutability", "1");
    defer testing.allocator.free(out2);
    try testing.expect(std.mem.indexOf(u8, out2, "[Containments][1][General]\nimmutability=1\n") != null);
    try testing.expectEqualStrings("1", get(out2, "[Containments][1][General]", "immutability").?);
}

test "ini: duplicate keys: get returns last, set updates and deduplicates" {
    const src =
        \\[MouseBindings]
        \\CommandAllKey=Meta
        \\CommandAll1=Move
        \\CommandAllKey=Super
        \\
    ;
    try testing.expectEqualStrings("Super", get(src, "MouseBindings", "CommandAllKey").?);
    const out = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\[MouseBindings]
        \\CommandAll1=Move
        \\CommandAllKey=Alt
        \\
    , out);
}

test "ini: adding key to existing group places it before trailing comments/blank lines" {
    const src =
        \\[MouseBindings]
        \\CommandAll1=Move
        \\# comment for next group
        \\
        \\[Windows]
        \\FocusPolicy=ClickToFocus
        \\
    ;
    const out = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\[MouseBindings]
        \\CommandAll1=Move
        \\CommandAllKey=Alt
        \\# comment for next group
        \\
        \\[Windows]
        \\FocusPolicy=ClickToFocus
        \\
    , out);
}

test "ini: adding key to file without trailing newline inserts newline cleanly" {
    const src = "[MouseBindings]\nCommandAll1=Move";
    const out = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("[MouseBindings]\nCommandAll1=Move\nCommandAllKey=Alt\n", out);

    const out2 = try set(testing.allocator, src, "Layout", "LayoutList", "us,de");
    defer testing.allocator.free(out2);
    try testing.expectEqualStrings("[MouseBindings]\nCommandAll1=Move\n\n[Layout]\nLayoutList=us,de\n", out2);
}

test "ini: adding new group to existing file" {
    const src = "[Windows]\nFocusPolicy=ClickToFocus\n";
    const out = try set(testing.allocator, src, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("[Windows]\nFocusPolicy=ClickToFocus\n\n[MouseBindings]\nCommandAllKey=Alt\n", out);
}

test "ini: remove deletes key only from target group and handles duplicates" {
    const src =
        \\[Other]
        \\CommandAllKey=KeepMe
        \\
        \\[MouseBindings]
        \\CommandAllKey=Meta
        \\CommandAll1=Move
        \\CommandAllKey=Alt
        \\
    ;
    const out = try remove(testing.allocator, src, "MouseBindings", "CommandAllKey");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\[Other]
        \\CommandAllKey=KeepMe
        \\
        \\[MouseBindings]
        \\CommandAll1=Move
        \\
    , out);
    try testing.expectEqual(@as(?[]const u8, null), get(out, "MouseBindings", "CommandAllKey"));
    try testing.expectEqualStrings("KeepMe", get(out, "Other", "CommandAllKey").?);
}

test "ini: remove of absent key or absent group is lossless no-op" {
    const src = "# header\n[Layout]\nUse=true\n";
    const out = try remove(testing.allocator, src, "MouseBindings", "CommandAllKey");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "ini: backup and restore of existing file restores exact bytes" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "existing");
    defer removeTree(dir);

    var tbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&tbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kwinrc.bak", .{dir}, 0);

    const original = "# exact bytes\n[MouseBindings]\nCommandAllKey=Meta\n";
    try writeAtomic(target, original);
    try testing.expect(!hasBackup(backup));

    try saveBackup(testing.allocator, backup, target);
    try testing.expect(hasBackup(backup));

    const modified = try set(testing.allocator, original, "MouseBindings", "CommandAllKey", "Alt");
    defer testing.allocator.free(modified);
    try writeAtomic(target, modified);

    const mid = (try readFile(testing.allocator, target)).?;
    defer testing.allocator.free(mid);
    try testing.expectEqualStrings("Alt", get(mid, "MouseBindings", "CommandAllKey").?);

    try testing.expect(try restoreBackup(testing.allocator, backup, target));
    try testing.expect(!hasBackup(backup));
    try testing.expect(!try restoreBackup(testing.allocator, backup, target));

    const restored = (try readFile(testing.allocator, target)).?;
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(original, restored);
}

test "ini: backup and restore of initially-absent file deletes created file" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "absent");
    defer removeTree(dir);

    var tbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&tbuf, "{s}/kwinrc", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/kwinrc.bak", .{dir}, 0);

    try saveBackup(testing.allocator, backup, target);
    const bak_bytes = (try readFile(testing.allocator, backup)).?;
    defer testing.allocator.free(bak_bytes);
    try testing.expectEqualStrings(absent_sentinel, bak_bytes);

    try writeAtomic(target, "[MouseBindings]\nCommandAllKey=Alt\n");
    const created = try readFile(testing.allocator, target);
    try testing.expect(created != null);
    testing.allocator.free(created.?);

    try testing.expect(try restoreBackup(testing.allocator, backup, target));
    try testing.expect(!hasBackup(backup));
    try testing.expectEqual(@as(?[]u8, null), try readFile(testing.allocator, target));
}

test "ini: existing file literally containing ABSENT sentinel is still restored verbatim" {
    var dbuf: [128]u8 = undefined;
    const dir = try makeTempDir(&dbuf, "literal");
    defer removeTree(dir);

    var tbuf: [256]u8 = undefined;
    var bbuf: [256]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&tbuf, "{s}/file", .{dir}, 0);
    const backup = try std.fmt.bufPrintSentinel(&bbuf, "{s}/file.bak", .{dir}, 0);

    try writeAtomic(target, absent_sentinel);
    try saveBackup(testing.allocator, backup, target);
    try writeAtomic(target, "changed\n");
    try testing.expect(try restoreBackup(testing.allocator, backup, target));

    const restored = (try readFile(testing.allocator, target)).?;
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(absent_sentinel, restored);
}
