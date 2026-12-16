//! UTF-8 小工具：按码位遍历、数字数、判断汉字。

const std = @import("std");

/// 码位迭代器；遇到非法字节时把它当作单字节的替换字符跳过。
pub const Iter = struct {
    s: []const u8,
    i: usize = 0,

    pub const Item = struct { cp: u21, start: usize, end: usize };

    pub fn next(it: *Iter) ?Item {
        if (it.i >= it.s.len) return null;
        const start = it.i;
        const n = std.unicode.utf8ByteSequenceLength(it.s[start]) catch {
            it.i += 1;
            return .{ .cp = 0xFFFD, .start = start, .end = it.i };
        };
        if (start + n > it.s.len) {
            it.i = it.s.len;
            return .{ .cp = 0xFFFD, .start = start, .end = it.i };
        }
        const cp = std.unicode.utf8Decode(it.s[start .. start + n]) catch {
            it.i += 1;
            return .{ .cp = 0xFFFD, .start = start, .end = it.i };
        };
        it.i += n;
        return .{ .cp = cp, .start = start, .end = it.i };
    }
};

pub fn iter(s: []const u8) Iter {
    return .{ .s = s };
}

/// 码位个数。
pub fn count(s: []const u8) usize {
    var it = iter(s);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

pub fn isHan(cp: u21) bool {
    return (cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x20000 and cp <= 0x2A6DF) or (cp >= 0xF900 and cp <= 0xFAFF) or cp == 0x3007;
}

pub fn isSpace(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x3000 or cp == 0xA0 or cp == 0x200B;
}

/// 显示宽度意义上的“字数”：汉字与全角符号算 1，ASCII 算 0.5（字幕与标题长度用）。
pub fn displayLen(s: []const u8) f64 {
    var it = iter(s);
    var n: f64 = 0;
    while (it.next()) |c| n += if (c.cp < 0x80) 0.5 else 1.0;
    return n;
}

/// 播音时长估计用的字数：汉字算 1，连续的拉丁字母或数字按音节粗估。
/// 拼音标注 `[行](hang2)` 里圆括号部分的结束位置（`](` 的 `]` 在 i 处时）。
fn markEnd(s: []const u8, i: usize) ?usize {
    if (i + 1 >= s.len or s[i] != ']' or s[i + 1] != '(') return null;
    const close = std.mem.indexOfScalarPos(u8, s, i + 2, ')') orelse return null;
    for (s[i + 2 .. close]) |b| if (!(std.ascii.isAlphanumeric(b) or b == ' ' or b == ':')) return null;
    return close + 1;
}

/// 拼音标注的记号落在哪些字节上（`[行](hang2)` 里的“[”与“](hang2)”）：stripMarks 去掉的就是这些。
pub fn markMask(arena: std.mem.Allocator, s: []const u8) ![]bool {
    const mask = try arena.alloc(bool, s.len);
    @memset(mask, false);
    var i: usize = 0;
    while (i < s.len) {
        if (markEnd(s, i)) |e| {
            @memset(mask[i..e], true);
            i = e;
            continue;
        }
        if (s[i] == '[') {
            // 只有后面跟着标注的方括号才算。
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ']')) |close| {
                if (markEnd(s, close) != null) mask[i] = true;
            }
        }
        i += 1;
    }
    return mask;
}

/// 去掉拼音标注，只留汉字：`[行](hang2)长` → `行长`。
pub fn stripMarks(arena: std.mem.Allocator, s: []const u8) []const u8 {
    if (std.mem.indexOf(u8, s, "](") == null) return s;
    const mask = markMask(arena, s) catch return s;
    var out: std.ArrayList(u8) = .empty;
    for (s, mask) |b, m| {
        if (!m) out.append(arena, b) catch return s;
    }
    return out.items;
}

/// 非空白码位的个数（逐字时间戳与配音文字一一对应时用）。
pub fn nonSpaceCount(s: []const u8) usize {
    var it = iter(s);
    var n: usize = 0;
    while (it.next()) |c| {
        if (!isSpace(c.cp)) n += 1;
    }
    return n;
}

pub fn spokenLen(s: []const u8) f64 {
    var it = iter(s);
    var n: f64 = 0;
    var ascii_run: usize = 0;
    while (it.next()) |c| {
        if (c.cp == ']') if (markEnd(s, c.start)) |e| {
            it.i = e;
            continue;
        };
        if (c.cp < 0x80 and std.ascii.isAlphanumeric(@intCast(c.cp))) {
            ascii_run += 1;
            continue;
        }
        if (ascii_run > 0) {
            n += asciiSyllables(ascii_run);
            ascii_run = 0;
        }
        if (isHan(c.cp)) n += 1;
    }
    if (ascii_run > 0) n += asciiSyllables(ascii_run);
    return n;
}

fn asciiSyllables(run: usize) f64 {
    // 缩写逐个字母读，约每字母 1 个音节；长词约每 3 个字母 1 个音节。
    if (run <= 4) return @floatFromInt(run);
    return @as(f64, @floatFromInt(run)) / 3.0 + 1.0;
}

pub fn encode(buf: *[4]u8, cp: u21) []const u8 {
    const n = std.unicode.utf8Encode(cp, buf) catch return "?";
    return buf[0..n];
}

test "码位与字数" {
    try std.testing.expectEqual(@as(usize, 4), count("日本ab"));
    try std.testing.expectEqual(@as(f64, 3.0), displayLen("日本ab"));
    try std.testing.expect(isHan('中'));
    try std.testing.expectEqual(@as(f64, 5.0), spokenLen("日本GDP"));
}

test "拼音标注不算字数" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(f64, 2), spokenLen("[行](hang2)长"));
    try std.testing.expectEqualStrings("银行行长", stripMarks(arena.allocator(), "银[行](hang2)[行](hang2)长"));
    try std.testing.expectEqualStrings("[注]不是标注", stripMarks(arena.allocator(), "[注]不是标注"));
}
