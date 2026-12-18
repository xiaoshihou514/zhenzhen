//! 与 Python 的数值、字符串写法保持一致的小件：生成的 JSON 要与原先 Python 脚本的输出对得上
//! （data/places.json 逐字节相同，视野 JSON 里的数字也用同样的写法）。
//!
//! - repr：Python 的 float.__repr__（最短能读回的十进制，整数位后补 .0，指数形式同 Python）
//! - round：Python 的 round(x, n)（按二进制精确值做十进制取整，正好一半时取偶数）
//! - strip：Python 的 str.strip() 认的那一组空白
//! - nfkdAscii：NFKD 分解后只留 ASCII（build_places 的 slug 用）

const std = @import("std");
const nfkd = @import("nfkd.zig");
const Allocator = std.mem.Allocator;

/// Python 认为是空白的码位。
pub fn isSpace(cp: u21) bool {
    return (cp >= 0x09 and cp <= 0x0D) or (cp >= 0x1C and cp <= 0x1F) or cp == 0x20 or cp == 0x85 or cp == 0xA0 or
        cp == 0x1680 or (cp >= 0x2000 and cp <= 0x200A) or cp == 0x2028 or cp == 0x2029 or cp == 0x202F or
        cp == 0x205F or cp == 0x3000;
}

/// 去掉开头（leading_only 为假时也去掉末尾）的 Python 空白。文字应当是合法的 UTF-8。
pub fn stripUnicode(s: []const u8, leading_only: bool) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
        if (start + n > s.len) break;
        const cp = std.unicode.utf8Decode(s[start .. start + n]) catch break;
        if (!isSpace(cp)) break;
        start += n;
    }
    if (leading_only) return s[start..];
    var end = s.len;
    while (end > start) {
        // 往前找到最后一个码位的开头。
        var k = end - 1;
        while (k > start and (s[k] & 0xC0) == 0x80) k -= 1;
        const cp = std.unicode.utf8Decode(s[k..end]) catch break;
        if (!isSpace(cp)) break;
        end = k;
    }
    return s[start..end];
}

pub fn strip(s: []const u8) []const u8 {
    return stripUnicode(s, false);
}

// ───────────────────────────── 数字 ─────────────────────────────

/// Python 的 float.__repr__。
pub fn repr(arena: Allocator, x: f64) ![]const u8 {
    if (std.math.isNan(x)) return "NaN";
    if (std.math.isInf(x)) return if (x < 0) "-Infinity" else "Infinity";
    var buf: [512]u8 = undefined;
    const s = std.fmt.float.render(&buf, x, .{ .mode = .decimal }) catch return error.FormatFailed;
    return reprFromDecimal(arena, s);
}

/// 把一个十进制定点写法（如 "100"、"0.000015"、"12.5"）按 Python 的 repr 规则重写。
fn reprFromDecimal(arena: Allocator, s: []const u8) ![]const u8 {
    var neg = false;
    var t = s;
    if (t.len > 0 and t[0] == '-') {
        neg = true;
        t = t[1..];
    }
    const dot = std.mem.indexOfScalar(u8, t, '.');
    const int_part = if (dot) |d| t[0..d] else t;
    const frac_part = if (dot) |d| t[d + 1 ..] else "";
    var digits: [520]u8 = undefined;
    var n: usize = 0;
    @memcpy(digits[0..int_part.len], int_part);
    n += int_part.len;
    @memcpy(digits[n .. n + frac_part.len], frac_part);
    n += frac_part.len;
    var point: i32 = @intCast(int_part.len);
    var lead: usize = 0;
    while (lead < n and digits[lead] == '0') : (lead += 1) point -= 1;
    while (n > lead and digits[n - 1] == '0') n -= 1;
    const dg = digits[lead..n];
    if (dg.len == 0) return arena.dupe(u8, if (neg) "-0.0" else "0.0");
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, if (neg) "-" else "");
    const dlen: i32 = @intCast(dg.len);
    if (point <= -4 or point > 16) {
        // 指数形式：d[.ddd]e±XX
        try out.append(arena, dg[0]);
        if (dg.len > 1) {
            try out.append(arena, '.');
            try out.appendSlice(arena, dg[1..]);
        }
        const exp = point - 1;
        var ebuf: [16]u8 = undefined;
        const es = try std.fmt.bufPrint(&ebuf, "e{c}{d:0>2}", .{ @as(u8, if (exp < 0) '-' else '+'), @as(u32, @intCast(if (exp < 0) -exp else exp)) });
        try out.appendSlice(arena, es);
    } else if (point <= 0) {
        try out.appendSlice(arena, "0.");
        var i: i32 = 0;
        while (i < -point) : (i += 1) try out.append(arena, '0');
        try out.appendSlice(arena, dg);
    } else if (point >= dlen) {
        try out.appendSlice(arena, dg);
        var i: i32 = dlen;
        while (i < point) : (i += 1) try out.append(arena, '0');
        try out.appendSlice(arena, ".0");
    } else {
        try out.appendSlice(arena, dg[0..@intCast(point)]);
        try out.append(arena, '.');
        try out.appendSlice(arena, dg[@intCast(point)..]);
    }
    return out.items;
}

/// 一个浮点数的精确十进制展开：值 = 0.d × 10^p，d 没有开头的 0，末尾的 0 也去掉了（d 为空就是 0）。
const Digits = struct { d: []const u8, p: i32 };

fn mulSmall(arena: Allocator, dig: *std.ArrayList(u8), m: u32) !void {
    var carry: u32 = 0;
    for (dig.items) |*c| {
        const v = @as(u32, c.*) * m + carry;
        c.* = @intCast(v % 10);
        carry = v / 10;
    }
    while (carry > 0) : (carry /= 10) try dig.append(arena, @intCast(carry % 10));
}

/// 标准库的定点写法只把最短数字补 0，不是精确展开，所以自己算：尾数乘 2 或乘 5 的幂。
fn exactDigits(arena: Allocator, x: f64) !Digits {
    const bits: u64 = @bitCast(@abs(x));
    const exp_bits: u32 = @intCast((bits >> 52) & 0x7FF);
    const frac = bits & ((@as(u64, 1) << 52) - 1);
    var m: u64 = frac;
    var e: i32 = -1075;
    if (exp_bits != 0) {
        m = frac | (@as(u64, 1) << 52);
        e = @as(i32, @intCast(exp_bits)) - 1075;
    }
    if (m == 0) return .{ .d = "", .p = 0 };
    var dig: std.ArrayList(u8) = .empty;
    var t = m;
    while (t > 0) : (t /= 10) try dig.append(arena, @intCast(t % 10));
    var point: i32 = @intCast(dig.items.len);
    if (e >= 0) {
        var i: i32 = 0;
        while (i < e) : (i += 1) try mulSmall(arena, &dig, 2);
        point = @intCast(dig.items.len);
    } else {
        const k: i32 = -e;
        var i: i32 = 0;
        while (i < k) : (i += 1) try mulSmall(arena, &dig, 5);
        point = @as(i32, @intCast(dig.items.len)) - k;
    }
    // 末尾的 0（在整数部分时）去掉。
    var n = dig.items.len;
    while (n > 1 and dig.items[n - 1] == 0) n -= 1;
    const out = try arena.alloc(u8, n);
    for (0..n) |i| out[i] = '0' + dig.items[n - 1 - i];
    return .{ .d = out, .p = point };
}

/// Python 的 round(x, n)：按二进制精确值的十进制展开取到 n 位小数（n 为负时取到 10^(-n) 的整数倍），
/// 正好一半时取偶数，结果是与取整后的十进制数最近的那个浮点数。
pub fn round(arena: Allocator, x: f64, nd: i32) !f64 {
    if (!std.math.isFinite(x) or x == 0) return x;
    const dg = try exactDigits(arena, x);
    if (dg.d.len == 0) return x;
    // dg.d[i] 的位值是 10^(p-1-i)；保留位值不低于 10^(-n) 的数字，即下标小于 cut 的。
    const cut: i64 = @as(i64, dg.p) + nd;
    if (cut >= @as(i64, @intCast(dg.d.len))) return x;

    const k: usize = @intCast(@max(cut, 0));
    const first = dg.d[k];
    var rest_nonzero = false;
    for (dg.d[k + 1 ..]) |c| {
        if (c != '0') {
            rest_nonzero = true;
            break;
        }
    }
    const kept: []const u8 = if (cut > 0) dg.d[0..@intCast(cut)] else dg.d[0..0];
    var up = first > '5' or (first == '5' and rest_nonzero);
    // 正好一半：取偶数（没有保留的位时是 0，也是偶数）。
    if (first == '5' and !rest_nonzero and kept.len > 0 and (kept[kept.len - 1] - '0') % 2 == 1) up = true;

    // 结果等于 mantissa × 10^(-n)：保留的数字（需要时带进位加一）。
    var mbuf: [1200]u8 = undefined;
    var mantissa: []const u8 = kept;
    if (up) {
        if (kept.len == 0) {
            mbuf[0] = '1';
            mantissa = mbuf[0..1];
        } else {
            @memcpy(mbuf[0..kept.len], kept);
            var i = kept.len;
            var carry = true;
            while (i > 0 and carry) {
                i -= 1;
                if (mbuf[i] == '9') {
                    mbuf[i] = '0';
                } else {
                    mbuf[i] += 1;
                    carry = false;
                }
            }
            if (carry) {
                std.mem.copyBackwards(u8, mbuf[1 .. kept.len + 1], mbuf[0..kept.len]);
                mbuf[0] = '1';
                mantissa = mbuf[0 .. kept.len + 1];
            } else mantissa = mbuf[0..kept.len];
        }
    }
    if (mantissa.len == 0) return std.math.copysign(@as(f64, 0.0), x);

    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(arena, '-');
    if (nd >= 0) {
        if (mantissa.len > @as(usize, @intCast(nd))) {
            const split = mantissa.len - @as(usize, @intCast(nd));
            try out.appendSlice(arena, mantissa[0..split]);
            try out.append(arena, '.');
            try out.appendSlice(arena, mantissa[split..]);
        } else {
            try out.appendSlice(arena, "0.");
            var i: usize = mantissa.len;
            while (i < @as(usize, @intCast(nd))) : (i += 1) try out.append(arena, '0');
            try out.appendSlice(arena, mantissa);
        }
    } else {
        try out.appendSlice(arena, mantissa);
        var i: i32 = 0;
        while (i < -nd) : (i += 1) try out.append(arena, '0');
    }
    return std.fmt.parseFloat(f64, out.items) catch error.FormatFailed;
}

/// Python 的 round(x)（不带位数）：取最近整数，正好一半时取偶数。
pub fn roundInt(x: f64) i64 {
    const r = @round(x);
    if (@abs(x - r) == 0.5) {
        const h = @round(x / 2.0);
        return @intFromFloat(2.0 * h);
    }
    return @intFromFloat(r);
}

// ───────────────────────────── 文字 ─────────────────────────────

fn nfkdLookup(cp: u21) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = nfkd.table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = nfkd.table[mid][0];
        if (e == cp) return nfkd.table[mid][1];
        if (e < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// NFKD 分解后忽略非 ASCII 字符（原先的写法是 unicodedata.normalize("NFKD", s).encode("ascii", "ignore")）。
pub fn nfkdAscii(arena: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == 1 or i + n > s.len) {
            if (s[i] < 0x80) try out.append(arena, s[i]);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            i += n;
            continue;
        };
        if (nfkdLookup(cp)) |a| try out.appendSlice(arena, a);
        i += n;
    }
    return out.items;
}

/// build_places 的 slug()：NFKD 后只留 ASCII，小写，非字母数字连成一串的换成 "-"，去掉首尾的 "-"。
pub fn slug(arena: Allocator, s: []const u8) ![]const u8 {
    const a = try nfkdAscii(arena, s);
    var out: std.ArrayList(u8) = .empty;
    var in_run = false;
    for (a) |c| {
        const alnum = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
        if (alnum) {
            try out.append(arena, std.ascii.toLower(c));
            in_run = false;
        } else if (!in_run) {
            try out.append(arena, '-');
            in_run = true;
        }
    }
    var t = out.items;
    while (t.len > 0 and t[0] == '-') t = t[1..];
    while (t.len > 0 and t[t.len - 1] == '-') t = t[0 .. t.len - 1];
    return t;
}

// ───────────────────────────── JSON ─────────────────────────────

/// 按 Python json.dumps（ensure_ascii=False）的写法写一个字符串。
pub fn jsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0x08 => try w.writeAll("\\b"),
            0x0C => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

/// 写一个浮点数（Python 的 repr）。
pub fn jsonFloat(arena: Allocator, w: *std.Io.Writer, x: f64) !void {
    try w.writeAll(try repr(arena, x));
}

// ───────────────────────────── 测试 ─────────────────────────────

test "repr 与 Python 一致" {
    const f1: f64 = 0.1;
    const f2: f64 = 0.2;
    const sum01 = f1 + f2;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { x: f64, want: []const u8 }{
        .{ .x = 960.0, .want = "960.0" },                                .{ .x = 0.1, .want = "0.1" },
        .{ .x = 123.4567, .want = "123.4567" },                          .{ .x = -0.0, .want = "-0.0" },
        .{ .x = 1e-5, .want = "1e-05" },                                 .{ .x = 1.5e-5, .want = "1.5e-05" },
        .{ .x = 1e16, .want = "1e+16" },                                 .{ .x = 1234567890123456.0, .want = "1234567890123456.0" },
        .{ .x = 12345678901234567.0, .want = "1.2345678901234568e+16" }, .{ .x = 0.15, .want = "0.15" },
        .{ .x = 116.977, .want = "116.977" },                            .{ .x = 1120.6854, .want = "1120.6854" },
        .{ .x = 0.0001, .want = "0.0001" },                              .{ .x = 15499360.0, .want = "15499360.0" },
        .{ .x = 0.602907902417, .want = "0.602907902417" },              .{ .x = sum01, .want = "0.30000000000000004" },
        .{ .x = 5e-324, .want = "5e-324" },                              .{ .x = 2.5e-10, .want = "2.5e-10" },
        .{ .x = 9999999999999998.0, .want = "9999999999999998.0" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.want, try repr(a, c.x));
}

test "round 与 Python 一致" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqual(@as(f64, 0.1), try round(a, 0.15, 1));
    try std.testing.expectEqual(@as(f64, 2.67), try round(a, 2.675, 2));
    try std.testing.expectEqual(@as(f64, 0.12), try round(a, 0.125, 2));
    try std.testing.expectEqual(@as(f64, 0.38), try round(a, 0.375, 2));
    try std.testing.expectEqual(@as(f64, 123.5), try round(a, 123.45, 1));
    try std.testing.expectEqual(@as(f64, 116.9771), try round(a, 116.9771234, 4));
    try std.testing.expectEqual(@as(f64, 1048.4959), try round(a, 1048.49589, 4));
    try std.testing.expectEqual(@as(f64, 0.0), try round(a, 0.00001, 4));
    try std.testing.expectEqual(@as(f64, -0.0), try round(a, -0.00001, 4));
    try std.testing.expectEqual(@as(f64, 15500000.0), try round(a, 15499360.123, -5));
    try std.testing.expectEqual(@as(f64, 15400000.0), try round(a, 15449360.123, -5));
    try std.testing.expectEqual(@as(f64, 15400000.0), try round(a, 15450000.0, -5));
    try std.testing.expectEqual(@as(f64, 15500000.0), try round(a, 15495000.0, -5));
    try std.testing.expectEqual(@as(f64, 600000.0), try round(a, 600000.0, -5));
    try std.testing.expectEqual(@as(f64, 0.0), try round(a, 100.0, -5));
    try std.testing.expectEqual(@as(f64, 600000.0), try round(a, 600000.4, -5));
    try std.testing.expectEqual(@as(f64, 100000.0), try round(a, 60000.0, -5));
    try std.testing.expectEqual(@as(f64, 0.0), try round(a, 40000.0, -5));
    try std.testing.expectEqual(@as(f64, 2454.557868), try round(a, 2454.5578678, 6));
    try std.testing.expectEqual(@as(i64, 2), roundInt(2.5));
    try std.testing.expectEqual(@as(i64, 4), roundInt(3.5));
    try std.testing.expectEqual(@as(i64, -2), roundInt(-2.5));
    try std.testing.expectEqual(@as(i64, 281), roundInt(280.6));
}

test "strip、NFKD 与 slug" {
    try std.testing.expectEqualStrings("abc", strip(" \t\u{00a0}abc \u{3000}"));
    try std.testing.expectEqualStrings("abc  ", stripUnicode(" abc  ", true));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("Osaka", try nfkdAscii(a, "Ōsaka"));
    try std.testing.expectEqualStrings("Sao Paulo", try nfkdAscii(a, "São Paulo"));
    try std.testing.expectEqualStrings("Washington,  D.C.", try nfkdAscii(a, "Washington,  D.C."));
    try std.testing.expectEqualStrings("NDjamena", try nfkdAscii(a, "N’Djamena"));
    try std.testing.expectEqualStrings("osaka", try slug(a, "Ōsaka"));
    try std.testing.expectEqualStrings("sao-paulo", try slug(a, "São Paulo"));
    try std.testing.expectEqualStrings("washington-d-c", try slug(a, "Washington,  D.C."));
    try std.testing.expectEqualStrings("ndjamena", try slug(a, "N’Djamena"));
    try std.testing.expectEqualStrings("urumqi", try slug(a, "Ürümqi"));
    try std.testing.expectEqualStrings("sri-jayawardenepura-kotte", try slug(a, "Sri Jayawardenepura Kotte"));
}
