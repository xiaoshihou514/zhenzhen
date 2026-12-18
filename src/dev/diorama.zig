//! 三维风格样张（纸模沙盘）：生成 docs/三维风格/ 下的七张 SVG 与 index.html。
//! 原先由同目录的 make.py 生成，这里逐句移植，输出与 Python 版逐字节相同——所以浮点的写法、取整、求和、
//! 开方都按 Python 的做法实现（见下面“与 Python 一致的浮点小件”），运算次序也与 Python 一一对应，改动时留意。
//!
//!   zzdev diorama-samples [输出目录]      默认写回仓库的 docs/三维风格/
//!
//! 只用多边形、线、渐变和透明度，不用滤镜、模糊和蒙版，Typst 能一笔一笔照着画（templates/video/lib/iso.typ）。
//! 样张里的数据都是示例；地图是示意，没有经过审定。

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const sys = @import("../sys.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

extern "c" fn pow(x: f64, y: f64) f64;
extern "c" fn tan(x: f64) f64;
extern "c" fn sin(x: f64) f64;
extern "c" fn cos(x: f64) f64;

// ───────────────────────────── 与 Python 一致的浮点小件 ─────────────────────────────
// Python 的 format(x, '.1f')、format(x, 'g')、repr(x)、round()、sum()、math.hypot() 都按双精度的精确值来，
// Zig 自带的格式化与 math.hypot 在末位上会差一点；样张要逐字节相同，所以自己实现。

const p10 = blk: {
    var t: [39]u128 = undefined;
    var v: u128 = 1;
    for (&t, 0..) |*x, i| {
        x.* = v;
        if (i < 38) v *= 10;
    }
    break :blk t;
};

const p5 = blk: {
    var t: [32]u128 = undefined;
    var v: u128 = 1;
    for (&t, 0..) |*x, i| {
        x.* = v;
        if (i < 31) v *= 5;
    }
    break :blk t;
};

/// |v| = m × 2^e（v 有限、非零）。
fn parts(v: f64) struct { m: u64, e: i32 } {
    const bits: u64 = @bitCast(v);
    const eb: u64 = (bits >> 52) & 0x7ff;
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    if (eb == 0) return .{ .m = frac, .e = -1074 };
    return .{ .m = frac | (@as(u64, 1) << 52), .e = @as(i32, @intCast(eb)) - 1075 };
}

/// num/den 取整：四舍六入，恰好一半时取偶数。
fn divRound(num: u128, den: u128) u128 {
    const q = num / den;
    const r = num % den;
    const half = den / 2;
    const up = if (r > half) true else if (r < half) false else if (den % 2 == 1) true else q % 2 == 1;
    return q + @intFromBool(up);
}

/// |v| × 10^p 取整（四舍六入五取偶），按双精度的精确值算。超出 u128 能表示的范围时返回 null。
fn scaledRound(v: f64, p: i32) ?u128 {
    const pt = parts(v);
    if (p >= 0) {
        const pi: usize = @intCast(p);
        if (pi > 38) return null;
        const pr = @mulWithOverflow(@as(u128, pt.m), p10[pi]);
        if (pr[1] != 0) return null;
        var num: u128 = pr[0];
        if (pt.e >= 0) {
            const e: usize = @intCast(pt.e);
            if (e >= 128) return null;
            if (e > 0) {
                if (num >> @intCast(128 - e) != 0) return null;
                num <<= @intCast(e);
            }
            return num;
        }
        const s: usize = @intCast(-pt.e);
        if (s >= 128) return 0;
        if (s == 0) return num;
        return divRound(num, @as(u128, 1) << @intCast(s));
    }
    const k: usize = @intCast(-p);
    if (pt.e >= 0) {
        if (k > 38 or pt.e > 75) return null;
        const num = @as(u128, pt.m) << @intCast(pt.e);
        return divRound(num, p10[k]);
    }
    // |v| × 10^-k = m / (2^(-e) × 10^k) = m / (2^(s+k) × 5^k)。
    if (k > 31) return null;
    const shift: usize = @as(usize, @intCast(-pt.e)) + k;
    if (shift >= 128) return 0;
    const dr = @mulWithOverflow(@as(u128, 1) << @intCast(shift), p5[k]);
    if (dr[1] != 0) return null;
    if (dr[0] == 1) return pt.m;
    return divRound(pt.m, dr[0]);
}

/// 与 scaledRound 相同，但用多字长整数算，很小的数（m × 10^p 放不进 u128）也能算；只管 p ≥ 0。
/// 结果放不进 u128 时返回 null。
fn scaledRoundLimbs(v: f64, p: i32) ?u128 {
    if (p < 0) return null;
    const pt = parts(v);
    var limbs: [22]u64 = .{0} ** 22;
    limbs[0] = pt.m;
    for (0..@as(usize, @intCast(p))) |_| {
        var carry: u64 = 0;
        for (&limbs) |*x| {
            const cur: u128 = @as(u128, x.*) * 10 + carry;
            x.* = @truncate(cur);
            carry = @intCast(cur >> 64);
        }
        if (carry != 0) return null;
    }
    if (pt.e < 0) {
        // 右移：移出去的位比一半大就进位，恰好一半时取偶数。最高一位决定是否到一半，其余位决定是否超过。
        const s: usize = @intCast(-pt.e);
        const whole: usize = s / 64;
        const bit: u6 = @intCast(s % 64);
        if (whole >= limbs.len) return 0;
        const top_limb = (s - 1) / 64;
        const top_pos: u6 = @intCast((s - 1) % 64);
        const top_set = (limbs[top_limb] >> top_pos) & 1 == 1;
        var lower_nonzero = false;
        if (top_pos > 0 and (limbs[top_limb] & ((@as(u64, 1) << top_pos) - 1)) != 0) lower_nonzero = true;
        for (limbs[0..top_limb]) |x| if (x != 0) {
            lower_nonzero = true;
        };
        var k: usize = 0;
        while (k < limbs.len) : (k += 1) {
            const lo: u64 = if (k + whole < limbs.len) limbs[k + whole] else 0;
            const hi: u64 = if (k + whole + 1 < limbs.len) limbs[k + whole + 1] else 0;
            limbs[k] = if (bit == 0) lo else (lo >> bit) | (hi << @intCast(64 - @as(u7, bit)));
        }
        const up = top_set and lower_nonzero;
        const at_half = top_set and !lower_nonzero;
        if (up or (at_half and limbs[0] % 2 == 1)) {
            var j: usize = 0;
            while (j < limbs.len) : (j += 1) {
                limbs[j] +%= 1;
                if (limbs[j] != 0) break;
            }
        }
    }
    if (pt.e > 0) {
        const e: usize = @intCast(pt.e);
        const whole: usize = e / 64;
        const bit: u6 = @intCast(e % 64);
        if (whole >= limbs.len) return null;
        var t: usize = limbs.len - whole;
        while (t < limbs.len) : (t += 1) if (limbs[t] != 0) return null;
        if (bit != 0 and limbs[limbs.len - whole - 1] >> @intCast(64 - @as(u7, bit)) != 0) return null;
        var i: usize = limbs.len;
        while (i > 0) {
            i -= 1;
            const hi: u64 = if (i >= whole) limbs[i - whole] else 0;
            const lo: u64 = if (i >= whole + 1) limbs[i - whole - 1] else 0;
            limbs[i] = if (bit == 0) hi else (hi << bit) | (lo >> @intCast(64 - @as(u7, bit)));
        }
    }
    if (limbs[2] != 0) return null;
    return @as(u128, limbs[1]) << 64 | limbs[0];
}

/// 整数值的双精度数（|v| ≥ 2^52 时没有小数部分）的精确十进制数字。
fn intDigits(a: Allocator, pt: anytype) ![]const u8 {
    var limbs: [18]u64 = .{0} ** 18;
    limbs[0] = pt.m;
    if (pt.e > 0) {
        const whole: usize = @as(usize, @intCast(pt.e)) / 64;
        const bit: u6 = @intCast(@mod(pt.e, 64));
        if (whole >= limbs.len) return error.TooLarge;
        var i: usize = limbs.len;
        while (i > 0) {
            i -= 1;
            const hi: u64 = if (i >= whole) limbs[i - whole] else 0;
            const lo: u64 = if (i >= whole + 1) limbs[i - whole - 1] else 0;
            limbs[i] = if (bit == 0) hi else (hi << bit) | (lo >> @intCast(64 - @as(u7, bit)));
        }
    }
    const d10: u64 = 10000000000000000000;
    var chunks: [20][]const u8 = undefined;
    var n: usize = 0;
    while (true) {
        var rem: u128 = 0;
        var i: usize = limbs.len;
        while (i > 0) {
            i -= 1;
            const cur: u128 = (rem << 64) | limbs[i];
            limbs[i] = @intCast(cur / d10);
            rem = cur % d10;
        }
        chunks[n] = try std.fmt.allocPrint(a, "{d}", .{@as(u64, @intCast(rem))});
        n += 1;
        var zero = true;
        for (limbs) |x| if (x != 0) {
            zero = false;
        };
        if (zero) break;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    var k = n;
    while (k > 0) {
        k -= 1;
        if (k + 1 < n) {
            try w.print("{d:0>19}", .{try std.fmt.parseInt(u64, chunks[k], 10)});
        } else try w.writeAll(chunks[k]);
    }
    return out.written();
}

fn u128Digits(buf: []u8, q: u128) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{q}) catch unreachable;
}

/// Python 的 format(v, '.pf')。
fn fixed(a: Allocator, v: f64, p: usize) ![]const u8 {
    if (std.math.isNan(v)) return if (std.math.signbit(v)) "-nan" else "nan";
    if (std.math.isInf(v)) return if (v < 0) "-inf" else "inf";
    const neg = std.math.signbit(v);
    const av = @abs(v);
    var s = std.Io.Writer.Allocating.init(a);
    const w = &s.writer;
    if (neg) try w.writeByte('-');
    if (av == 0) {
        try w.writeAll("0");
        if (p > 0) {
            try w.writeByte('.');
            try w.splatByteAll('0', p);
        }
        return s.written();
    }
    if (scaledRound(av, @intCast(p))) |q| {
        var db: [64]u8 = undefined;
        const d = u128Digits(&db, q);
        if (p == 0) {
            try w.writeAll(d);
        } else if (d.len > p) {
            try w.writeAll(d[0 .. d.len - p]);
            try w.writeByte('.');
            try w.writeAll(d[d.len - p ..]);
        } else {
            try w.writeAll("0.");
            try w.splatByteAll('0', p - d.len);
            try w.writeAll(d);
        }
    } else {
        // 很大的整数（放不进 u128）：小数部分全是零，整数部分逐位精确写出。
        try w.writeAll(try intDigits(a, parts(av)));
        if (p > 0) {
            try w.writeByte('.');
            try w.splatByteAll('0', p);
        }
    }
    return s.written();
}

const Short = struct {
    /// 有效数字（最短、能唯一还原的写法），不带小数点与前后的零。
    digits: []const u8,
    /// 十进制指数：值 = d.ddd × 10^exp。
    exp: i32,
    neg: bool,
};

/// 最短的有效数字（Zig 的科学记数法输出就是最短写法）。
fn shortest(a: Allocator, v: f64) !Short {
    var buf: [64]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{e}", .{v});
    var i: usize = 0;
    var neg = false;
    if (s[i] == '-') {
        neg = true;
        i += 1;
    }
    const e_at = std.mem.indexOfScalar(u8, s, 'e').?;
    const mant = s[i..e_at];
    const exp = try std.fmt.parseInt(i32, s[e_at + 1 ..], 10);
    const digits = try a.alloc(u8, mant.len);
    var n: usize = 0;
    for (mant) |c| {
        if (c != '.') {
            digits[n] = c;
            n += 1;
        }
    }
    return .{ .digits = digits[0..n], .exp = exp, .neg = neg };
}

fn writeSci(w: *std.Io.Writer, digits: []const u8, exp: i32) !void {
    try w.writeByte(digits[0]);
    if (digits.len > 1) {
        try w.writeByte('.');
        try w.writeAll(digits[1..]);
    }
    try w.writeByte('e');
    if (exp < 0) try w.writeByte('-') else try w.writeByte('+');
    const ae: u32 = @abs(exp);
    if (ae < 10) try w.writeByte('0');
    try w.print("{d}", .{ae});
}

fn writeFixed(w: *std.Io.Writer, digits: []const u8, exp: i32) !void {
    if (exp >= 0) {
        const e: usize = @intCast(exp);
        if (e + 1 >= digits.len) {
            try w.writeAll(digits);
            try w.splatByteAll('0', e + 1 - digits.len);
        } else {
            try w.writeAll(digits[0 .. e + 1]);
            try w.writeByte('.');
            try w.writeAll(digits[e + 1 ..]);
        }
    } else {
        try w.writeAll("0.");
        try w.splatByteAll('0', @as(usize, @intCast(-exp)) - 1);
        try w.writeAll(digits);
    }
}

fn stripZeros(d: []const u8) []const u8 {
    var n = d.len;
    while (n > 1 and d[n - 1] == '0') n -= 1;
    return d[0..n];
}

/// 取到六位有效数字后的数字与十进制指数（值 = d.ddddd × 10^exp），末尾的零已去掉。
fn rounded6(a: Allocator, av: f64) !struct { digits: []const u8, exp: i32 } {
    const sh = try shortest(a, av);
    const p: i32 = 5 - sh.exp;
    if (scaledRound(av, p) orelse scaledRoundLimbs(av, p)) |q| {
        var db: [64]u8 = undefined;
        const full = u128Digits(&db, q);
        return .{ .digits = stripZeros(try a.dupe(u8, full)), .exp = @as(i32, @intCast(full.len)) - 1 - p };
    }
    // 很大的整数：按精确的十进制数字取到六位。
    const all = try intDigits(a, parts(av));
    var d = try a.dupe(u8, all[0..6]);
    const rest = all[6..];
    var nonzero = false;
    for (rest[1..]) |c| if (c != '0') {
        nonzero = true;
    };
    var exp = sh.exp;
    if (rest[0] > '5' or (rest[0] == '5' and (nonzero or d[5] % 2 == 1))) {
        var i: usize = 6;
        while (i > 0) {
            i -= 1;
            if (d[i] == '9') d[i] = '0' else {
                d[i] += 1;
                break;
            }
        }
        if (i == 0 and d[0] == '0') {
            d = try a.dupe(u8, "1");
            exp += 1;
        }
    }
    return .{ .digits = stripZeros(d), .exp = exp };
}

/// Python 的 format(v, 'g')：六位有效数字，去掉末尾的零；指数小于 -4 或不小于 6 时用科学记数法。
fn g6(a: Allocator, v: f64) ![]const u8 {
    if (std.math.isNan(v)) return if (std.math.signbit(v)) "-nan" else "nan";
    if (std.math.isInf(v)) return if (v < 0) "-inf" else "inf";
    var s = std.Io.Writer.Allocating.init(a);
    const w = &s.writer;
    if (std.math.signbit(v)) try w.writeByte('-');
    if (v == 0) {
        try w.writeByte('0');
        return s.written();
    }
    const r = try rounded6(a, @abs(v));
    if (r.exp < -4 or r.exp >= 6) try writeSci(w, r.digits, r.exp) else try writeFixed(w, r.digits, r.exp);
    return s.written();
}

/// Python 的 repr(v)。
fn repr(a: Allocator, v: f64) ![]const u8 {
    if (std.math.isNan(v)) return if (std.math.signbit(v)) "-nan" else "nan";
    if (std.math.isInf(v)) return if (v < 0) "-inf" else "inf";
    var s = std.Io.Writer.Allocating.init(a);
    const w = &s.writer;
    if (std.math.signbit(v)) try w.writeByte('-');
    if (v == 0) {
        try w.writeAll("0.0");
        return s.written();
    }
    const sh = try shortest(a, @abs(v));
    if (sh.exp < -4 or sh.exp >= 16) {
        try writeSci(w, sh.digits, sh.exp);
    } else {
        try writeFixed(w, sh.digits, sh.exp);
        if (sh.exp >= @as(i32, @intCast(sh.digits.len)) - 1) try w.writeAll(".0");
    }
    return s.written();
}

/// Python 的 round(v)：最近的整数，恰好一半时取偶数。
fn roundInt(v: f64) f64 {
    if (@abs(v) >= 9007199254740992.0) return v;
    const q = scaledRound(@abs(v), 0) orelse return v;
    const r: f64 = @floatFromInt(q);
    return if (v < 0) -r else r;
}

/// Python 的 round(v, n)。10^-n 比相邻两个双精度数的间距的一半还小时，取整不会改变这个数。
fn roundDigits(v: f64, n: u5) f64 {
    if (@abs(v) * @as(f64, @floatFromInt(p10[n])) >= 9007199254740992.0) return v;
    const q = scaledRound(@abs(v), n) orelse return v;
    const r = @as(f64, @floatFromInt(q)) / @as(f64, @floatFromInt(p10[n]));
    return if (v < 0) -r else r;
}

/// Python 3.12 起 sum() 对浮点数用诺伊迈尔补偿求和（全是浮点数的情形）。
fn sumFloats(xs: []const f64) f64 {
    var total: f64 = 0;
    var c: f64 = 0;
    for (xs) |x| {
        const t = total + x;
        if (@abs(total) >= @abs(x)) c += (total - t) + x else c += (x - t) + total;
        total = t;
    }
    return total + c;
}

const SumItem = union(enum) { int: i64, float: f64 };

/// 混合了整数与浮点数的 sum()：开头的整数按整数精确累加，加上第一个浮点数时不记补偿，
/// 之后的每一项（整数也化成浮点数）都记补偿。
fn sumMixed(items: []const SumItem) f64 {
    var ints: i64 = 0;
    var i: usize = 0;
    while (i < items.len and items[i] == .int) : (i += 1) ints += items[i].int;
    if (i == items.len) return @floatFromInt(ints);
    var total: f64 = @as(f64, @floatFromInt(ints)) + items[i].float;
    var c: f64 = 0;
    i += 1;
    while (i < items.len) : (i += 1) {
        const x: f64 = switch (items[i]) {
            .int => |v| @floatFromInt(v),
            .float => |v| v,
        };
        const t = total + x;
        if (@abs(total) >= @abs(x)) c += (total - t) + x else c += (x - t) + total;
        total = t;
    }
    return total + c;
}

fn twoSum(a: f64, b: f64) struct { s: f64, e: f64 } {
    const s = a + b;
    const bb = s - a;
    return .{ .s = s, .e = (a - (s - bb)) + (b - bb) };
}

fn split(a: f64) struct { hi: f64, lo: f64 } {
    const c = 134217729.0 * a;
    const hi = c - (c - a);
    return .{ .hi = hi, .lo = a - hi };
}

fn twoProd(a: f64, b: f64) struct { p: f64, e: f64 } {
    const p = a * b;
    const x = split(a);
    const y = split(b);
    return .{ .p = p, .e = ((x.hi * y.hi - p) + x.hi * y.lo + x.lo * y.hi) + x.lo * y.lo };
}

/// 正确取整的 sqrt(x² + y²)，与 Python 3.12 起的 math.hypot、math.dist 相同：x² + y² 用双倍精度精确累加，
/// 开方后再做两步牛顿修正，结果按精确值取整。
fn hypot(x0: f64, y0: f64) f64 {
    var x = @abs(x0);
    var y = @abs(y0);
    if (x < y) std.mem.swap(f64, &x, &y);
    if (y == 0) return x;
    var scale: f64 = 1.0;
    if (x > 1e150) {
        scale = std.math.ldexp(@as(f64, 1.0), -600);
    } else if (x < 1e-150) {
        scale = std.math.ldexp(@as(f64, 1.0), 600);
    }
    x *= scale;
    y *= scale;
    const xx = twoProd(x, x);
    const yy = twoProd(y, y);
    const ts = twoSum(xx.p, yy.p);
    const l0 = ts.e + xx.e + yy.e;
    const h = ts.s + l0;
    const l = l0 - (h - ts.s);
    var r = @sqrt(h);
    for (0..2) |_| {
        const q = twoProd(r, r);
        const res = (h - q.p - q.e) + l;
        r += res / (r + r);
    }
    return r / scale;
}

fn isInt(v: std.json.Value) bool {
    return v == .integer;
}

// ───────────────────────────── 颜色：沿用报纸配色，加水、赭、石板、橄榄 ─────────────────────────────

const PAPER = "#f6f1e6";
const PAPER_DEEP = "#ece4d2";
const BOARD = "#eadfc8"; // 沙盘底板
const RED = "#a3141c";
const INK = "#1d1a17";
const MUTED = "#6b6359";
const FAINT = "#b9ae9b";
const CARD = "#fbf8f1";
const WATER = "#7fa9ba";
const OCHRE = "#c8923a";
const SLATE = "#5d6b74";
const OLIVE = "#8f9a62";
const SHADE = "#2b2119"; // 暗面和影子都往这个深褐里混，不用纯黑

const SERIF = "Noto Serif, Source Han Serif SC, Source Han Serif CN, Noto Serif CJK SC, serif";
const SANS = "Noto Sans, Noto Sans CJK SC, Source Han Sans SC, Microsoft YaHei, sans-serif";

const W: f64 = 1920;
/// cos(radians(30))。
const C30: f64 = 0.8660254037844387;

// 光从画面左上来。立面按朝向混入深褐：朝左前（轴测 +y）最亮，朝右前（+x）最暗。
const LIGHT_DIR = [2]f64{ -0.25, 1.0 };

fn rgb(h: []const u8) [3]i64 {
    const t = h[1..];
    return .{ std.fmt.parseInt(i64, t[0..2], 16) catch 0, std.fmt.parseInt(i64, t[2..4], 16) catch 0, std.fmt.parseInt(i64, t[4..6], 16) catch 0 };
}

fn hexs(a: Allocator, c: [3]f64) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('#');
    for (c) |v| {
        const q: u64 = @intFromFloat(std.math.clamp(roundInt(v), 0, 255));
        try w.print("{x:0>2}", .{q});
    }
    return out.written();
}

fn mix(a: Allocator, ca: []const u8, t: f64, cb: []const u8) ![]const u8 {
    const A = rgb(ca);
    const B = rgb(cb);
    var c: [3]f64 = undefined;
    for (0..3) |i| {
        const ai: f64 = @floatFromInt(A[i]);
        const bi: f64 = @floatFromInt(B[i]);
        c[i] = ai + (bi - ai) * t;
    }
    return hexs(a, c);
}

fn lift(a: Allocator, ca: []const u8, t: f64) ![]const u8 {
    return mix(a, ca, t, "#ffffff");
}

fn tone(nx: f64, ny: f64) f64 {
    const h = hypot(nx, ny);
    const m = if (h == 0) 1.0 else h;
    const d = (nx * LIGHT_DIR[0] + ny * LIGHT_DIR[1]) / (m * hypot(LIGHT_DIR[0], LIGHT_DIR[1]));
    return 0.06 + 0.26 * (1 - d) / 2; // 左前约 6%，右前约 22%
}

// ───────────────────────────── SVG ─────────────────────────────

const Pt = struct { x: f64, y: f64 };

fn f1(a: Allocator, v: f64) ![]const u8 {
    return fixed(a, v, 1);
}

/// xml.sax.saxutils.escape：只转义 & < >。
fn escape(a: Allocator, s: []const u8) ![]const u8 {
    var need = false;
    for (s) |c| if (c == '&' or c == '<' or c == '>') {
        need = true;
    };
    if (!need) return s;
    var out: std.Io.Writer.Allocating = .init(a);
    for (s) |c| switch (c) {
        '&' => try out.writer.writeAll("&amp;"),
        '<' => try out.writer.writeAll("&lt;"),
        '>' => try out.writer.writeAll("&gt;"),
        else => try out.writer.writeByte(c),
    };
    return out.written();
}

const Svg = struct {
    a: Allocator,
    body: std.ArrayList([]const u8) = .empty,

    fn init(a: Allocator) !Svg {
        var s: Svg = .{ .a = a };
        s.add("<rect width=\"1920\" height=\"1080\" fill=\"url(#bg)\"/>");
        return s;
    }

    fn add(s: *Svg, t: []const u8) void {
        s.body.append(s.a, t) catch {};
    }

    /// 多边形。
    fn poly(s: *Svg, pts: []const Pt, fill: []const u8, stroke: ?[]const u8, sw: f64, op: ?f64) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.writeAll("<polygon points=\"");
        for (pts, 0..) |p, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s},{s}", .{ try f1(s.a, p.x), try f1(s.a, p.y) });
        }
        try w.writeAll("\" fill=\"");
        try w.writeAll(fill);
        try w.writeByte('"');
        try s.attrs(w, stroke, sw, "fill-opacity", op);
        try w.writeAll("/>");
        s.add(b.written());
    }

    /// stroke 为空时不写描边；op 为空时不写不透明度。which 是不透明度的属性名（fill-opacity 或 stroke-opacity）。
    fn attrs(s: *Svg, w: *std.Io.Writer, stroke: ?[]const u8, sw: f64, which: []const u8, op: ?f64) !void {
        if (stroke) |st| try w.print(" stroke=\"{s}\" stroke-width=\"{s}\" stroke-linejoin=\"round\"", .{ st, try g6(s.a, sw) });
        if (op) |o| try w.print(" {s}=\"{s}\"", .{ which, try g6(s.a, o) });
    }

    fn dashAttr(_: *Svg, w: *std.Io.Writer, dash: ?[]const u8) !void {
        if (dash) |d| try w.print(" stroke-dasharray=\"{s}\"", .{d});
    }

    /// 带洞的面：外环加洞环，奇偶规则填充。
    fn rings(s: *Svg, rs: []const []const Pt, fill: []const u8, stroke: ?[]const u8, sw: f64, op: ?f64) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.writeAll("<path d=\"");
        for (rs, 0..) |r, i| {
            if (i > 0) try w.writeByte(' ');
            try w.writeByte('M');
            for (r, 0..) |p, j| {
                if (j > 0) try w.writeAll(" L");
                try w.print("{s},{s}", .{ try f1(s.a, p.x), try f1(s.a, p.y) });
            }
            try w.writeAll(" Z");
        }
        try w.writeAll("\" fill=\"");
        try w.writeAll(fill);
        try w.writeAll("\" fill-rule=\"evenodd\"");
        try s.attrs(w, stroke, sw, "fill-opacity", op);
        try w.writeAll("/>");
        s.add(b.written());
    }

    fn line(s: *Svg, p: Pt, q: Pt, stroke: []const u8, sw: f64, dash: ?[]const u8, op: ?f64) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.print("<line x1=\"{s}\" y1=\"{s}\" x2=\"{s}\" y2=\"{s}\" stroke=\"{s}\" stroke-width=\"{s}\" stroke-linecap=\"round\"", .{
            try f1(s.a, p.x), try f1(s.a, p.y), try f1(s.a, q.x), try f1(s.a, q.y), stroke, try g6(s.a, sw),
        });
        try s.dashAttr(w, dash);
        try s.attrs(w, null, 0, "stroke-opacity", op);
        try w.writeAll("/>");
        s.add(b.written());
    }

    fn pline(s: *Svg, pts: []const Pt, stroke: []const u8, sw: f64, dash: ?[]const u8, op: ?f64) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.writeAll("<polyline points=\"");
        for (pts, 0..) |p, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s},{s}", .{ try f1(s.a, p.x), try f1(s.a, p.y) });
        }
        try w.print("\" fill=\"none\" stroke=\"{s}\" stroke-width=\"{s}\" stroke-linecap=\"round\" stroke-linejoin=\"round\"", .{ stroke, try g6(s.a, sw) });
        try s.dashAttr(w, dash);
        try s.attrs(w, null, 0, "stroke-opacity", op);
        try w.writeAll("/>");
        s.add(b.written());
    }

    const TextOpts = struct {
        fill: []const u8 = INK,
        fam: []const u8 = SANS,
        weight: i64 = 400,
        anchor: []const u8 = "start",
        halo: ?[]const u8 = null,
        /// 已经是标记（立体字的 tspan），不再转义。
        raw: bool = false,
    };

    fn text(s: *Svg, x: f64, y: f64, str: []const u8, size: f64, o: TextOpts) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.print("<text x=\"{s}\" y=\"{s}\" font-family=\"{s}\" font-size=\"{s}\" font-weight=\"{d}\" fill=\"{s}\" text-anchor=\"{s}\"", .{
            try f1(s.a, x), try f1(s.a, y), o.fam, try g6(s.a, size), o.weight, o.fill, o.anchor,
        });
        if (o.halo) |hh| try w.print(" stroke=\"{s}\" stroke-width=\"{s}\" stroke-linejoin=\"round\" paint-order=\"stroke\"", .{ hh, try f1(s.a, size * 0.2) });
        try w.writeByte('>');
        try w.writeAll(if (o.raw) str else try escape(s.a, str));
        try w.writeAll("</text>");
        s.add(b.written());
    }

    fn save(s: *Svg, io: Io, out_dir: []const u8, name: []const u8) !void {
        var b: std.Io.Writer.Allocating = .init(s.a);
        const w = &b.writer;
        try w.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"1920\" height=\"1080\" viewBox=\"0 0 1920 1080\">\n");
        try w.print("<defs><radialGradient id=\"bg\" cx=\"50%\" cy=\"38%\" r=\"78%\"><stop offset=\"0\" stop-color=\"#fbf8f1\"/><stop offset=\"1\" stop-color=\"#e3d7c0\"/></radialGradient><radialGradient id=\"soft\"><stop offset=\"0\" stop-color=\"{s}\" stop-opacity=\"0.30\"/><stop offset=\"1\" stop-color=\"{s}\" stop-opacity=\"0\"/></radialGradient></defs>\n", .{ SHADE, SHADE });
        for (s.body.items, 0..) |t, i| {
            if (i > 0) try w.writeByte('\n');
            try w.writeAll(t);
        }
        try w.writeAll("\n</svg>\n");
        try sys.writeAtomic(io, s.a, try std.fs.path.join(s.a, &.{ out_dir, name }), b.written());
    }
};

/// 粗估文字宽度：汉字一个字号宽，西文半个（size 是整数）。
fn tw(str: []const u8, size: i64) f64 {
    var items: [64]SumItem = undefined;
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(str) catch unreachable).iterator();
    while (it.nextCodepoint()) |cp| {
        items[n] = if (cp > 0x2e80) .{ .int = size } else .{ .float = @as(f64, @floatFromInt(size)) * 0.56 };
        n += 1;
    }
    return sumMixed(items[0..n]);
}

fn tag(s: *Svg, x: i64, y: i64, t: []const u8, fill: []const u8) !void {
    const w = tw(t, 28) + 32;
    s.add(try std.fmt.allocPrint(s.a, "<rect x=\"{d}\" y=\"{d}\" width=\"{s}\" height=\"46\" rx=\"3\" fill=\"{s}\"/>", .{ x, y, try fixed(s.a, w, 0), fill }));
    try s.text(@floatFromInt(x + 16), @floatFromInt(y + 33), t, 28, .{ .fill = "#ffffff", .weight = 700 });
}

fn header(s: *Svg, chapter: []const u8, title: ?[]const u8) !void {
    try tag(s, 96, 54, chapter, RED);
    try s.text(W - 96, 86, "纸模沙盘 · 风格样张", 26, .{ .fill = MUTED, .anchor = "end" });
    if (title) |t| try s.text(96, 196, t, 58, .{ .fam = SERIF, .weight = 700 });
}

fn subtitle(s: *Svg, t: []const u8) !void {
    const w = tw(t, 40) + 64;
    s.add(try std.fmt.allocPrint(s.a, "<rect x=\"{s}\" y=\"968\" width=\"{s}\" height=\"66\" rx=\"6\" fill=\"{s}\" fill-opacity=\"0.7\"/>", .{ try fixed(s.a, (W - w) / 2, 0), try fixed(s.a, w, 0), INK }));
    try s.text(W / 2, 1014, t, 40, .{ .fill = "#ffffff", .weight = 500, .anchor = "middle" });
}

fn note(s: *Svg, t: []const u8, x: f64, y: f64) !void {
    try s.text(x, y, t, 22, .{ .fill = MUTED });
}

// ───────────────────────────── 轴测 ─────────────────────────────

/// 等轴测：x 轴朝右下，y 轴朝左下，z 轴朝上，都是 30°。
const Iso = struct {
    ox: f64,
    oy: f64,
    u: f64,

    fn p(self: Iso, x: f64, y: f64, z: f64) Pt {
        return .{ .x = self.ox + (x - y) * C30 * self.u, .y = self.oy + (x + y) * 0.5 * self.u - z * self.u };
    }

    fn p0(self: Iso, x: f64, y: f64) Pt {
        return self.p(x, y, 0);
    }
};

const BoxOpts = struct {
    top: ?[]const u8 = null,
    edge: bool = true,
    hl: bool = true,
    notop: bool = false,
    layers: u32 = 0,
};

/// 长方体。layers > 0 时在两个立面上画纸层线，像一叠卡纸裱出来的底板。
fn box(s: *Svg, iso: Iso, x: f64, y: f64, z: f64, dx: f64, dy: f64, dz: f64, color: []const u8, o: BoxOpts) !void {
    const x1 = x + dx;
    const y1 = y + dy;
    const z1 = z + dz;
    const ec: ?[]const u8 = if (o.edge) try mix(s.a, color, 0.5, SHADE) else null;
    try s.poly(&.{ iso.p(x1, y, z), iso.p(x1, y1, z), iso.p(x1, y1, z1), iso.p(x1, y, z1) }, try mix(s.a, color, tone(1, 0), SHADE), ec, 1, null);
    try s.poly(&.{ iso.p(x, y1, z), iso.p(x1, y1, z), iso.p(x1, y1, z1), iso.p(x, y1, z1) }, try mix(s.a, color, tone(0, 1), SHADE), ec, 1, null);
    var i: u32 = 1;
    while (i <= o.layers) : (i += 1) {
        const zz = z + dz * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(o.layers + 1));
        try s.pline(&.{ iso.p(x, y1, zz), iso.p(x1, y1, zz), iso.p(x1, y, zz) }, try mix(s.a, color, 0.3, SHADE), 1.1, null, 0.7);
    }
    if (o.notop) return;
    const tc = o.top orelse color;
    try s.poly(&.{ iso.p(x, y, z1), iso.p(x1, y, z1), iso.p(x1, y1, z1), iso.p(x, y1, z1) }, tc, ec, 1, null);
    if (o.hl) {
        // 纸边：顶面两条前棱提亮
        const c = try lift(s.a, tc, 0.5);
        try s.line(iso.p(x, y1, z1), iso.p(x1, y1, z1), c, 1.6, null, null);
        try s.line(iso.p(x1, y, z1), iso.p(x1, y1, z1), c, 1.6, null, null);
    }
}

fn cross(o: Pt, a: Pt, b: Pt) f64 {
    return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
}

fn ptLess(_: void, a: Pt, b: Pt) bool {
    return a.x < b.x or (a.x == b.x and a.y < b.y);
}

/// 凸包（安德鲁算法）：点先取到四位小数、去重、排序。
fn hull(a: Allocator, pts: []const Pt) ![]Pt {
    var list: std.ArrayList(Pt) = .empty;
    for (pts) |p| try list.append(a, .{ .x = roundDigits(p.x, 4), .y = roundDigits(p.y, 4) });
    std.sort.block(Pt, list.items, {}, ptLess);
    var n: usize = 0;
    for (list.items) |p| {
        if (n == 0 or p.x != list.items[n - 1].x or p.y != list.items[n - 1].y) {
            list.items[n] = p;
            n += 1;
        }
    }
    const u = list.items[0..n];
    if (u.len < 3) return a.dupe(Pt, u);
    var lo: std.ArrayList(Pt) = .empty;
    var up: std.ArrayList(Pt) = .empty;
    for (u) |p| {
        while (lo.items.len >= 2 and cross(lo.items[lo.items.len - 2], lo.items[lo.items.len - 1], p) <= 0) _ = lo.pop();
        try lo.append(a, p);
    }
    var i = u.len;
    while (i > 0) {
        i -= 1;
        const p = u[i];
        while (up.items.len >= 2 and cross(up.items[up.items.len - 2], up.items[up.items.len - 1], p) <= 0) _ = up.pop();
        try up.append(a, p);
    }
    var out: std.ArrayList(Pt) = .empty;
    try out.appendSlice(a, lo.items[0 .. lo.items.len - 1]);
    try out.appendSlice(a, up.items[0 .. up.items.len - 1]);
    return out.items;
}

/// 高 1 的物体在地面上落影的位移：朝画面右下。
const CAST = [2]f64{ 0.62, 0.18 };

fn shadow(a: Allocator, s: *Svg, iso: Iso, foot: []const Pt, z: f64, h: f64, op: f64) !void {
    const pts = try a.alloc(Pt, foot.len * 2);
    for (foot, 0..) |p, i| {
        pts[i] = p;
        pts[foot.len + i] = .{ .x = p.x + CAST[0] * h, .y = p.y + CAST[1] * h };
    }
    const hp = try hull(a, pts);
    const out = try a.alloc(Pt, hp.len);
    for (hp, 0..) |p, i| out[i] = iso.p(p.x, p.y, z);
    try s.poly(out, SHADE, null, 1, op);
}

fn boxShadow(a: Allocator, s: *Svg, iso: Iso, x: f64, y: f64, z: f64, dx: f64, dy: f64, dz: f64, op: f64) !void {
    try shadow(a, s, iso, &.{ .{ .x = x, .y = y }, .{ .x = x + dx, .y = y }, .{ .x = x + dx, .y = y + dy }, .{ .x = x, .y = y + dy } }, z, dz, op);
}

/// 多边形的有向面积（鞋带公式）。
fn area(a: Allocator, pts: []const Pt) f64 {
    const n = pts.len;
    const terms = a.alloc(f64, n) catch return 0;
    for (pts, 0..) |p, i| {
        const q = pts[(i + 1) % n];
        terms[i] = p.x * q.y - q.x * p.y;
    }
    return 0.5 * sumFloats(terms);
}

const Edge = struct { a: Pt, b: Pt, nx: f64, ny: f64 };

/// 逐边外法线（不归一）。
fn outward(a: Allocator, pts: []const Pt) ![]Edge {
    const A = area(a, pts);
    const n = pts.len;
    const out = try a.alloc(Edge, n);
    for (pts, 0..) |p, i| {
        const b = pts[(i + 1) % n];
        const ex = b.x - p.x;
        const ey = b.y - p.y;
        const nx, const ny = if (A > 0) .{ ey, -ex } else .{ -ey, ex };
        out[i] = .{ .a = p, .b = b, .nx = nx, .ny = ny };
    }
    return out;
}

const Wall = struct { depth: f64, a: Pt, b: Pt, nx: f64, ny: f64 };

fn wallLess(_: void, p: Wall, q: Wall) bool {
    return p.depth < q.depth;
}

/// 任意底面的柱体：只画朝向镜头的立面，由远到近，最后盖顶。
fn prism(a: Allocator, s: *Svg, iso: Iso, pts: []const Pt, z0: f64, z1: f64, color: []const u8, top: ?[]const u8, seams: bool) !void {
    var walls: std.ArrayList(Wall) = .empty;
    for (try outward(a, pts)) |e| {
        if (e.nx + e.ny > 1e-9) try walls.append(a, .{ .depth = (e.a.x + e.b.x + e.a.y + e.b.y) / 2, .a = e.a, .b = e.b, .nx = e.nx, .ny = e.ny });
    }
    std.sort.block(Wall, walls.items, {}, wallLess);
    const ec = try mix(a, (top orelse color), 0.5, SHADE);
    for (walls.items) |w| {
        const c = try mix(a, color, tone(w.nx, w.ny), SHADE);
        try s.poly(&.{ iso.p(w.a.x, w.a.y, z0), iso.p(w.b.x, w.b.y, z0), iso.p(w.b.x, w.b.y, z1), iso.p(w.a.x, w.a.y, z1) }, c, if (seams) ec else c, if (seams) 1 else 0.7, null);
    }
    const top_pts = try a.alloc(Pt, pts.len);
    for (pts, 0..) |p, i| top_pts[i] = iso.p(p.x, p.y, z1);
    try s.poly(top_pts, top orelse color, ec, 1.2, null);
}

/// 坑：只看得见远侧的内壁。
fn pit(a: Allocator, s: *Svg, iso: Iso, ring: []const Pt, z_top: f64, z_bot: f64, color: []const u8) !void {
    var walls: std.ArrayList(Wall) = .empty;
    for (try outward(a, ring)) |e| {
        if (e.nx + e.ny < -1e-9) try walls.append(a, .{ .depth = (e.a.x + e.b.x + e.a.y + e.b.y) / 2, .a = e.a, .b = e.b, .nx = e.nx, .ny = e.ny });
    }
    std.sort.block(Wall, walls.items, {}, wallLess);
    for (walls.items) |w| {
        const c = try mix(a, color, tone(-w.nx, -w.ny), SHADE);
        try s.poly(&.{ iso.p(w.a.x, w.a.y, z_bot), iso.p(w.b.x, w.b.y, z_bot), iso.p(w.b.x, w.b.y, z_top), iso.p(w.a.x, w.a.y, z_top) }, c, c, 0.7, null);
    }
}

const Wob = [3]f64{ 0.09, 0.05, 0.03 };

fn blob(a: Allocator, cx: f64, cy: f64, r: f64, seed: f64) ![]Pt {
    const n = 72;
    const pts = try a.alloc(Pt, n);
    for (pts, 0..) |*p, i| {
        const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        const k = 1 + Wob[0] * sin(3 * t + seed) + Wob[1] * sin(5 * t + 2 * seed) + Wob[2] * sin(7 * t + 3 * seed);
        p.* = .{ .x = cx + r * k * cos(t), .y = cy + r * k * sin(t) };
    }
    return pts;
}

/// 点是否在多边形里（奇偶规则）。
fn pip(pt: Pt, poly: []const Pt) bool {
    var inside = false;
    const n = poly.len;
    var j = n - 1;
    for (poly, 0..) |p, i| {
        const q = poly[j];
        if ((p.y > pt.y) != (q.y > pt.y) and pt.x < (q.x - p.x) * (pt.y - p.y) / (q.y - p.y) + p.x) inside = !inside;
        j = i;
    }
    return inside;
}

/// 沿折线走，碰到 ring 就停：河画到旧湖岸为止。
fn untilInside(a: Allocator, line: []const Pt, ring: []const Pt, step: f64) ![]Pt {
    var out: std.ArrayList(Pt) = .empty;
    try out.append(a, line[0]);
    for (line[0 .. line.len - 1], line[1..]) |p, q| {
        const n: usize = @max(1, @as(usize, @intFromFloat(hypot(q.x - p.x, q.y - p.y) / step)));
        const fn_ = @as(f64, @floatFromInt(n));
        var i: usize = 1;
        while (i <= n) : (i += 1) {
            const fi = @as(f64, @floatFromInt(i));
            const r = Pt{ .x = p.x + (q.x - p.x) * fi / fn_, .y = p.y + (q.y - p.y) * fi / fn_ };
            if (pip(r, ring)) return out.items;
            try out.append(a, r);
        }
    }
    return out.items;
}

/// 折线加宽成带子（地面坐标）。
fn ribbon(a: Allocator, line: []const Pt, w: f64) ![]Pt {
    var out: std.ArrayList(Pt) = .empty;
    for (line, 0..) |p, i| {
        const p0 = line[if (i == 0) 0 else i - 1];
        const p1 = line[@min(line.len - 1, i + 1)];
        const dx = p1.x - p0.x;
        const dy = p1.y - p0.y;
        const h = hypot(dx, dy);
        const m = if (h == 0) 1 else h;
        const nx = -dy / m * w / 2;
        const ny = dx / m * w / 2;
        try out.append(a, .{ .x = p.x + nx, .y = p.y + ny });
    }
    var i = line.len;
    while (i > 0) {
        i -= 1;
        const p = line[i];
        const p0 = line[if (i == 0) 0 else i - 1];
        const p1 = line[@min(line.len - 1, i + 1)];
        const dx = p1.x - p0.x;
        const dy = p1.y - p0.y;
        const h = hypot(dx, dy);
        const m = if (h == 0) 1 else h;
        const nx = -dy / m * w / 2;
        const ny = dx / m * w / 2;
        try out.append(a, .{ .x = p.x - nx, .y = p.y - ny });
    }
    return out.items;
}

fn cone(a: Allocator, s: *Svg, iso: Iso, x: f64, y: f64, z: f64, r: f64, h: f64, color: []const u8) !void {
    const c = iso.p(x, y, z);
    const ap = iso.p(x, y, z + h);
    const rx = 1.2247 * r * iso.u;
    const ry = 0.7071 * r * iso.u;
    s.add(try std.fmt.allocPrint(a, "<ellipse cx=\"{s}\" cy=\"{s}\" rx=\"{s}\" ry=\"{s}\" fill=\"{s}\" fill-opacity=\"0.13\"/>", .{ try f1(a, c.x + rx * 0.5), try f1(a, c.y + ry * 0.4), try f1(a, rx * 1.1), try f1(a, ry * 0.9), SHADE }));
    s.add(try std.fmt.allocPrint(a, "<path d=\"M{s},{s} L{s},{s} L{s},{s} A{s},{s} 0 0 1 {s},{s} Z\" fill=\"{s}\"/>", .{
        try f1(a, c.x - rx), try f1(a, c.y), try f1(a, ap.x),     try f1(a, ap.y), try f1(a, c.x),                 try f1(a, c.y + ry),
        try f1(a, rx),       try f1(a, ry),  try f1(a, c.x - rx), try f1(a, c.y),  try mix(a, color, 0.04, SHADE),
    }));
    s.add(try std.fmt.allocPrint(a, "<path d=\"M{s},{s} L{s},{s} L{s},{s} A{s},{s} 0 0 0 {s},{s} Z\" fill=\"{s}\"/>", .{
        try f1(a, c.x + rx), try f1(a, c.y), try f1(a, ap.x),     try f1(a, ap.y), try f1(a, c.x),                 try f1(a, c.y + ry),
        try f1(a, rx),       try f1(a, ry),  try f1(a, c.x + rx), try f1(a, c.y),  try mix(a, color, 0.26, SHADE),
    }));
}

fn tree(a: Allocator, s: *Svg, iso: Iso, x: f64, y: f64, z: f64, k: f64) !void {
    try box(s, iso, x - 0.04 * k, y - 0.04 * k, z, 0.08 * k, 0.08 * k, 0.18 * k, "#7a5a3a", .{ .edge = false, .hl = false });
    try cone(a, s, iso, x, y, z + 0.15 * k, 0.28 * k, 0.55 * k, OLIVE);
    try cone(a, s, iso, x, y, z + 0.42 * k, 0.2 * k, 0.45 * k, try lift(a, OLIVE, 0.12));
}

fn house(a: Allocator, s: *Svg, iso: Iso, x: f64, y: f64, w: f64, d: f64, h: f64, rh: f64, wall: []const u8, roof: []const u8) !void {
    try boxShadow(a, s, iso, x, y, 0, w, d, h + rh * 0.6, 0.15);
    try box(s, iso, x, y, 0, w, d, h, wall, .{ .hl = false, .notop = true });
    const ym = y + d / 2;
    try s.poly(&.{ iso.p(x, y, h), iso.p(x + w, y, h), iso.p(x + w, ym, h + rh), iso.p(x, ym, h + rh) }, try lift(a, roof, 0.12), try mix(a, roof, 0.5, SHADE), 1, null);
    try s.poly(&.{ iso.p(x + w, y, h), iso.p(x + w, y + d, h), iso.p(x + w, ym, h + rh) }, try mix(a, wall, tone(1, 0), SHADE), try mix(a, wall, 0.5, SHADE), 1, null);
    try s.poly(&.{ iso.p(x, ym, h + rh), iso.p(x + w, ym, h + rh), iso.p(x + w, y + d, h), iso.p(x, y + d, h) }, try mix(a, roof, 0.1, SHADE), try mix(a, roof, 0.5, SHADE), 1, null);
}

fn ship(a: Allocator, s: *Svg, iso: Iso, x: f64, y: f64, z: f64, k: f64) !void {
    const hull_pts = [_]Pt{ .{ .x = x, .y = y }, .{ .x = x + 0.75 * k, .y = y }, .{ .x = x + 1.0 * k, .y = y + 0.17 * k }, .{ .x = x + 0.75 * k, .y = y + 0.34 * k }, .{ .x = x, .y = y + 0.34 * k } };
    try shadow(a, s, iso, &hull_pts, z, 0.25 * k, 0.15);
    try prism(a, s, iso, &hull_pts, z, z + 0.22 * k, "#8a4a2c", "#a86a48", true);
    try box(s, iso, x + 0.1 * k, y + 0.07 * k, z + 0.22 * k, 0.32 * k, 0.2 * k, 0.2 * k, CARD, .{});
    try box(s, iso, x + 0.2 * k, y + 0.13 * k, z + 0.42 * k, 0.06 * k, 0.06 * k, 0.3 * k, SLATE, .{ .hl = false });
}

/// 注记：字留在屏幕平面，用细引线连到物体上。
fn leader(s: *Svg, a: Allocator, p: Pt, q: Pt, label: []const u8, size: f64, anchor: []const u8, fill: []const u8, dot: bool) !void {
    try s.line(p, q, INK, 1.6, null, null);
    if (dot) s.add(try std.fmt.allocPrint(a, "<circle cx=\"{s}\" cy=\"{s}\" r=\"5\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"2\"/>", .{ try f1(a, p.x), try f1(a, p.y), CARD, INK }));
    const dx: f64 = if (std.mem.eql(u8, anchor, "start")) 10 else -10;
    try s.text(q.x + dx, q.y + size * 0.35, label, size, .{ .fill = fill, .weight = 700, .anchor = anchor, .halo = PAPER });
}

const Span = struct { text: []const u8, size: i64, dx: ?i64 = null };

/// 立体字：同一行字沿轴测 −y 方向（右上 30°）叠若干层做厚度，最后盖正面。
fn extruded(a: Allocator, s: *Svg, x: f64, y: f64, spans: []const Span, face: []const u8, side: []const u8, depth: f64, fam: []const u8, weight: i64, anchor: []const u8) !void {
    var rb: std.Io.Writer.Allocating = .init(a);
    for (spans) |p| {
        try rb.writer.print("<tspan font-size=\"{d}\"", .{p.size});
        if (p.dx) |d| try rb.writer.print(" dx=\"{d}\"", .{d});
        try rb.writer.print(">{s}</tspan>", .{try escape(a, p.text)});
    }
    const raw = rb.written();
    var size: f64 = 0;
    for (spans) |p| size = @max(size, @as(f64, @floatFromInt(p.size)));
    const steps: usize = @max(2, @as(usize, @intFromFloat(depth / 1.2)));
    var i = steps;
    while (i > 0) : (i -= 1) {
        const k = depth * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        const c = if (i < steps) side else try mix(a, side, 0.3, SHADE);
        try s.text(x + C30 * k, y - 0.5 * k, raw, size, .{ .fill = c, .fam = fam, .weight = weight, .anchor = anchor, .raw = true });
    }
    try s.text(x, y, raw, size, .{ .fill = face, .fam = fam, .weight = weight, .anchor = anchor, .raw = true });
}

/// 立着的厚卡片：正面朝镜头，厚度沿右上 30° 退后；lift_z 是悬空高度，决定地面影子的偏移和虚实。
fn slabCard(a: Allocator, s: *Svg, x: f64, y: f64, w: f64, h: f64, depth: f64, color: []const u8, lift_z: f64) !void {
    const dx = C30 * depth;
    const dy = -0.5 * depth;
    if (lift_z != 0) {
        // 软影子：几层逐渐收小的半透明圆角矩形叠出来，不用模糊
        const ox = 0.5 * lift_z;
        const oy = 0.7 * lift_z;
        const n = 7;
        for (0..n) |i| {
            const g = @as(f64, @floatFromInt(n - 1 - i)) / @as(f64, @floatFromInt(n - 1)) * 0.45 * lift_z - 4;
            const op = 0.028 + 0.012 * 25 / (lift_z + 5);
            s.add(try std.fmt.allocPrint(a, "<rect x=\"{s}\" y=\"{s}\" width=\"{s}\" height=\"{s}\" rx=\"{s}\" fill=\"{s}\" fill-opacity=\"{s}\"/>", .{
                try f1(a, x + ox - g), try f1(a, y + oy - g), try f1(a, w + 2 * g), try f1(a, h + 2 * g), try f1(a, @max(4, 8 + g)), SHADE, try fixed(a, op, 3),
            }));
        }
    }
    try s.poly(&.{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w + dx, .y = y + dy }, .{ .x = x + dx, .y = y + dy } }, try lift(a, color, 0.6), try mix(a, color, 0.35, SHADE), 1, null);
    try s.poly(&.{ .{ .x = x + w, .y = y }, .{ .x = x + w + dx, .y = y + dy }, .{ .x = x + w + dx, .y = y + h + dy }, .{ .x = x + w, .y = y + h } }, try mix(a, color, 0.2, SHADE), try mix(a, color, 0.35, SHADE), 1, null);
    try s.poly(&.{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } }, color, try mix(a, color, 0.3, SHADE), 1.2, null);
}

// ───────────────────────────── 01 片头 ─────────────────────────────

fn sceneTitle(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try s.text(96, 100, "真真", 40, .{ .fill = RED, .fam = SERIF, .weight = 900 });
    try s.text(190, 100, "纸模沙盘 · 风格样张", 26, .{ .fill = MUTED });
    try tag(&s, 96, 330, "专题", RED);
    try s.text(90, 520, "中亚的水", 150, .{ .fam = SERIF, .weight = 900 });
    s.add(try std.fmt.allocPrint(a, "<rect x=\"98\" y=\"560\" width=\"120\" height=\"8\" fill=\"{s}\"/>", .{RED}));
    try s.text(98, 630, "两条河、五个国家，和一片正在消失的海", 40, .{ .fill = MUTED });
    try s.text(98, 690, "2026 年 12 月", 30, .{ .fill = MUTED });

    const iso = Iso{ .ox = 1400, .oy = 290, .u = 50 };
    const N: f64 = 10;
    s.add("<ellipse cx=\"1400\" cy=\"880\" rx=\"520\" ry=\"70\" fill=\"url(#soft)\"/>");
    try box(&s, iso, 0, 0, -1, N, N, 1, BOARD, .{ .notop = true, .layers = 3 });

    const S0 = try blob(a, 4.3, 4.6, 3.2, 0.6);
    const S1 = try blob(a, 4.05, 4.3, 2.35, 1.7);
    const S2 = try blob(a, 3.75, 3.95, 1.55, 2.9);
    const ring_cols = [3][]const u8{ "#e6dac0", "#dccfb2", "#d3c3a2" };
    // 由深到浅：坑底、内壁、台地、内壁……最后是带洞的板面。台地就是一圈圈旧湖岸。
    try s.poly(try atZ(a, iso, S2, -0.75), ring_cols[2], null, 1, null);
    const lakes = [_][]Pt{ try blob(a, 3.05, 3.2, 0.62, 4.0), try blob(a, 4.35, 4.5, 0.8, 5.1) };
    for (lakes) |lk| try s.poly(try atZ(a, iso, lk, -0.74), WATER, try mix(a, WATER, 0.3, SHADE), 1.2, null);
    try pit(a, &s, iso, S2, -0.5, -0.75, ring_cols[2]);
    try s.rings(&.{ try atZ(a, iso, S1, -0.5), try atZ(a, iso, S2, -0.5) }, ring_cols[1], null, 1, null);
    try pit(a, &s, iso, S1, -0.25, -0.5, ring_cols[1]);
    try s.rings(&.{ try atZ(a, iso, S0, -0.25), try atZ(a, iso, S1, -0.25) }, ring_cols[0], null, 1, null);
    try pit(a, &s, iso, S0, 0, -0.25, ring_cols[0]);
    // 搁浅的船：在最外一圈台地上找个靠前、放得下的位置
    const k: f64 = 0.95;
    const Fits = struct {
        fn f(x: f64, y: f64, kk: f64, s0: []const Pt, s1: []const Pt) bool {
            const foot = [_]Pt{ .{ .x = x - 0.1, .y = y - 0.1 }, .{ .x = x + 1.1 * kk, .y = y - 0.1 }, .{ .x = x + 1.1 * kk, .y = y + 0.44 * kk }, .{ .x = x - 0.1, .y = y + 0.44 * kk } };
            for (foot) |p| if (!(pip(p, s0) and !pip(p, s1))) return false;
            return true;
        }
    };
    var bx: f64 = 0;
    var by: f64 = 0;
    var best: ?f64 = null;
    for (0..80) |i| for (0..80) |j| {
        const cx: f64 = 4 + @as(f64, @floatFromInt(i)) * 0.05;
        const cy: f64 = 4 + @as(f64, @floatFromInt(j)) * 0.05;
        if (!Fits.f(cx, cy, k, S0, S1)) continue;
        const key = (cx - 5.6) * (cx - 5.6) + (cy - 6.6) * (cy - 6.6);
        if (best == null or key < best.?) {
            best = key;
            bx = cx;
            by = cy;
        }
    };
    try ship(a, &s, iso, bx, by, -0.25, k);
    const sq = [_]Pt{ iso.p0(0, 0), iso.p0(N, 0), iso.p0(N, N), iso.p0(0, N) };
    try s.rings(&.{ &sq, try atZ(a, iso, S0, 0) }, BOARD, try mix(a, BOARD, 0.45, SHADE), 1.2, null);
    try s.line(iso.p0(0, N), iso.p0(N, N), try lift(a, BOARD, 0.6), 1.6, null, null);
    try s.line(iso.p0(N, 0), iso.p0(N, N), try lift(a, BOARD, 0.6), 1.6, null, null);

    // 田
    const fields = [_][4]f64{ .{ 6.3, 7.3, 2.9, 2.1 }, .{ 0.6, 7.4, 2.2, 1.9 } };
    for (fields) |f| {
        const fx = f[0];
        const fy = f[1];
        const fw = f[2];
        const fd = f[3];
        try s.poly(&.{ iso.p0(fx, fy), iso.p0(fx + fw, fy), iso.p0(fx + fw, fy + fd), iso.p0(fx, fy + fd) }, "#d7d3a6", try mix(a, "#d7d3a6", 0.3, SHADE), 1, null);
        var r = fy + 0.25;
        while (r < fy + fd) : (r += 0.3) {
            try s.line(iso.p0(fx + 0.1, r), iso.p0(fx + fw - 0.1, r), try mix(a, "#d7d3a6", 0.22, SHADE), 2, null, null);
        }
    }
    // 河：地面上的窄槽，流到旧湖岸就断了
    const rivers = [_][]const Pt{
        &.{ .{ .x = 10, .y = 6.2 }, .{ .x = 8.9, .y = 6.0 }, .{ .x = 8.1, .y = 5.3 }, .{ .x = 6.6, .y = 5.0 } },
        &.{ .{ .x = 3.4, .y = 10 }, .{ .x = 3.7, .y = 8.9 }, .{ .x = 4.5, .y = 8.5 }, .{ .x = 4.6, .y = 7.0 } },
    };
    for (rivers) |rv| {
        const r = try untilInside(a, rv, S0, 0.02);
        try s.poly(try ground(a, iso, try ribbon(a, r, 0.36), 0, 0), try mix(a, BOARD, 0.32, SHADE), null, 1, null);
        try s.poly(try ground(a, iso, try ribbon(a, r, 0.24), 0.03, 0.03), WATER, null, 1, null);
    }
    // 坝
    try boxShadow(a, &s, iso, 8.65, 5.55, 0, 0.22, 1.0, 0.35, 0.15);
    try box(&s, iso, 8.65, 5.55, 0, 0.22, 1.0, 0.35, RED, .{});
    // 房、树
    try house(a, &s, iso, 7.6, 2.0, 0.8, 0.6, 0.42, 0.3, CARD, RED);
    try house(a, &s, iso, 8.7, 2.9, 0.7, 0.55, 0.38, 0.28, CARD, RED);
    try house(a, &s, iso, 1.6, 6.0, 0.75, 0.6, 0.4, 0.28, CARD, RED);
    const trees = [_][3]f64{ .{ 1.0, 1.4, 1.0 }, .{ 1.8, 0.8, 0.85 }, .{ 0.8, 2.4, 0.9 }, .{ 9.1, 1.0, 0.9 }, .{ 9.3, 4.4, 1.0 }, .{ 0.7, 5.2, 0.8 }, .{ 5.9, 9.3, 0.9 }, .{ 2.6, 9.4, 0.8 } };
    for (trees) |t| try tree(a, &s, iso, t[0], t[1], 0, t[2]);

    const l = iso.p(4.35, 4.5, -0.74);
    try s.text(l.x + 62, l.y + 12, "咸海", 30, .{ .weight = 700, .halo = ring_cols[2] });
    try leader(&s, a, iso.p(9.75, 6.17, 0), .{ .x = 1640, .y = 790 }, "锡尔河", 28, "start", INK, true);
    try leader(&s, a, iso.p(3.45, 9.8, 0), .{ .x = 1080, .y = 720 }, "阿姆河", 28, "end", INK, true);
    try s.save(io, out, "01-片头.svg");
}

fn atZ(a: Allocator, iso: Iso, pts: []const Pt, z: f64) ![]Pt {
    const out = try a.alloc(Pt, pts.len);
    for (pts, 0..) |p, i| out[i] = iso.p(p.x, p.y, z);
    return out;
}

/// 地面坐标先整体平移 (ox, oy) 再投影。
fn ground(a: Allocator, iso: Iso, pts: []const Pt, ox: f64, oy: f64) ![]Pt {
    const out = try a.alloc(Pt, pts.len);
    for (pts, 0..) |p, i| out[i] = iso.p0(p.x + ox, p.y + oy);
    return out;
}

// ───────────────────────────── 02 大数字 ─────────────────────────────

fn sceneNumber(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try header(&s, "第一部分 · 消失的海", null);
    try s.text(104, 360, "1960 → 2014", 38, .{ .fill = MUTED, .fam = SERIF, .weight = 700 });
    try extruded(a, &s, 96, 640, &.{ .{ .text = "约", .size = 96 }, .{ .text = "90", .size = 330, .dx = 12 }, .{ .text = "%", .size = 170, .dx = 8 } }, RED, try mix(a, RED, 0.45, SHADE), 26, SERIF, 900, "start");
    try s.text(104, 740, "咸海水面缩小的比例", 48, .{ .fam = SERIF, .weight = 700 });
    try s.text(104, 796, "以 1960 年的水面为准", 30, .{ .fill = MUTED });

    const iso = Iso{ .ox = 1330, .oy = 345, .u = 64 };
    s.add("<ellipse cx=\"1335\" cy=\"745\" rx=\"470\" ry=\"80\" fill=\"url(#soft)\"/>");
    try box(&s, iso, -0.3, -0.3, -0.55, 6.1, 6.1, 0.55, BOARD, .{ .layers = 2 });
    const g0: f64 = 0.3; // 1960 年的水体：只留虚线轮廓
    const g1: f64 = 5.2;
    const gh: f64 = 0.9;
    const k = @sqrt(0.1) * (g1 - g0); // 一成面积
    const sx = g0 + 0.15; // 剩下的水靠后角
    const sy = g0 + 0.15;
    const P = iso;
    // 虚体的后面三个面
    try s.poly(&.{ P.p(g0, g0, 0), P.p(g1, g0, 0), P.p(g1, g0, gh), P.p(g0, g0, gh) }, WATER, null, 1, 0.08);
    try s.poly(&.{ P.p(g0, g0, 0), P.p(g0, g1, 0), P.p(g0, g1, gh), P.p(g0, g0, gh) }, WATER, null, 1, 0.08);
    try s.poly(&.{ P.p(g0, g0, 0), P.p(g1, g0, 0), P.p(g1, g1, 0), P.p(g0, g1, 0) }, WATER, null, 1, 0.18);
    const back = [3][2]Pt{
        .{ P.p(g0, g0, 0), P.p(g1, g0, 0) },
        .{ P.p(g0, g0, 0), P.p(g0, g1, 0) },
        .{ P.p(g0, g0, 0), P.p(g0, g0, gh) },
    };
    const water_dark = try mix(a, WATER, 0.4, SHADE);
    for (back) |l| try s.line(l[0], l[1], water_dark, 1.6, "6 7", 0.6);
    try ship(a, &s, iso, 3.3, 3.6, 0, 1.1);
    try ship(a, &s, iso, 1.6, 4.2, 0, 0.8);
    try boxShadow(a, &s, iso, sx, sy, 0, k, k, gh, 0.15);
    try box(&s, iso, sx, sy, 0, k, k, gh, WATER, .{ .top = try lift(a, WATER, 0.15) });
    // 虚体前面三个面
    try s.poly(&.{ P.p(g1, g0, 0), P.p(g1, g1, 0), P.p(g1, g1, gh), P.p(g1, g0, gh) }, WATER, null, 1, 0.10);
    try s.poly(&.{ P.p(g0, g1, 0), P.p(g1, g1, 0), P.p(g1, g1, gh), P.p(g0, g1, gh) }, WATER, null, 1, 0.10);
    try s.poly(&.{ P.p(g0, g0, gh), P.p(g1, g0, gh), P.p(g1, g1, gh), P.p(g0, g1, gh) }, WATER, null, 1, 0.06);
    const dark = try mix(a, WATER, 0.45, SHADE);
    const front = [9][2]Pt{
        .{ P.p(g0, g0, gh), P.p(g1, g0, gh) },
        .{ P.p(g1, g0, gh), P.p(g1, g1, gh) },
        .{ P.p(g1, g1, gh), P.p(g0, g1, gh) },
        .{ P.p(g0, g1, gh), P.p(g0, g0, gh) },
        .{ P.p(g1, g0, 0), P.p(g1, g1, 0) },
        .{ P.p(g0, g1, 0), P.p(g1, g1, 0) },
        .{ P.p(g1, g0, 0), P.p(g1, g0, gh) },
        .{ P.p(g1, g1, 0), P.p(g1, g1, gh) },
        .{ P.p(g0, g1, 0), P.p(g0, g1, gh) },
    };
    for (front) |l| try s.line(l[0], l[1], dark, 2, "8 7", null);
    try leader(&s, a, P.p(g1, g0 + 0.8, gh), .{ .x = 1770, .y = 300 }, "1960 年的水面", 30, "end", INK, true);
    try leader(&s, a, P.p(sx + k * 0.5, sy + k * 0.5, gh), .{ .x = 1090, .y = 290 }, "如今剩下的", 30, "end", INK, true);
    try note(&s, "示例数据", 96, 930);
    try subtitle(&s, "半个多世纪里，咸海的水面缩小了大约九成");
    try s.save(io, out, "02-大数字.svg");
}

// ───────────────────────────── 03 柱状图 ─────────────────────────────

const Named = struct { name: []const u8, v: i64 };
const POP = [_]Named{
    .{ .name = "乌兹别克斯坦", .v = 3700 },
    .{ .name = "哈萨克斯坦", .v = 2030 },
    .{ .name = "塔吉克斯坦", .v = 1060 },
    .{ .name = "吉尔吉斯斯坦", .v = 720 },
    .{ .name = "土库曼斯坦", .v = 700 },
};

const Bar = struct { x: f64, y: f64, w: f64, h: f64, name: []const u8, v: i64, hi: bool };

fn sceneBars(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try header(&s, "第二部分 · 谁在用水", "中亚五国人口");
    try s.text(104, 330, "五国合计约", 36, .{ .fill = MUTED });
    try extruded(a, &s, 96, 480, &.{ .{ .text = "8200", .size = 150 }, .{ .text = "万", .size = 64, .dx = 10 } }, RED, try mix(a, RED, 0.45, SHADE), 14, SERIF, 900, "start");
    try s.text(104, 570, "乌兹别克斯坦一国", 36, .{});
    try s.text(104, 622, "占了四成多", 36, .{});
    try s.text(104, 700, "单位：万人", 26, .{ .fill = MUTED });

    const iso = Iso{ .ox = 1235, .oy = 515, .u = 60 };
    const L: f64 = 9.6;
    const D: f64 = 3.2;
    const HW: f64 = 4.6;
    const per: f64 = @as(f64, 1.05) / 1000.0;
    s.add("<ellipse cx=\"1330\" cy=\"880\" rx=\"430\" ry=\"60\" fill=\"url(#soft)\"/>");
    try box(&s, iso, -0.25, -0.25, -0.35, L + 0.25, D + 0.25, 0.35, BOARD, .{ .layers = 1 });
    try box(&s, iso, -0.25, -0.25, 0, L + 0.25, 0.25, HW, PAPER, .{ .hl = false });
    try box(&s, iso, -0.25, 0, 0, 0.25, D, HW, PAPER, .{ .hl = false });
    for ([_]i64{ 1000, 2000, 3000, 4000 }) |v| {
        const z = @as(f64, @floatFromInt(v)) * per;
        try s.line(iso.p(0, 0, z), iso.p(L, 0, z), FAINT, 1.4, "5 6", null);
        try s.line(iso.p(0, 0, z), iso.p(0, D, z), FAINT, 1.4, "5 6", null);
        const t = iso.p(-0.25, D, z);
        try s.text(t.x - 12, t.y + 9, try std.fmt.allocPrint(a, "{d}", .{v}), 24, .{ .fill = MUTED, .anchor = "end" });
    }
    var bars: [POP.len]Bar = undefined;
    for (POP, 0..) |p, i| {
        const fv: f64 = @floatFromInt(p.v);
        bars[i] = .{ .x = 0.55 + 1.8 * @as(f64, @floatFromInt(i)), .y = 1.0, .w = 1.1, .h = fv * per, .name = p.name, .v = p.v, .hi = i == 0 };
    }
    for (bars) |b| try boxShadow(a, &s, iso, b.x, b.y, 0, b.w, b.w, b.h, 0.13);
    const byDepth = try a.dupe(Bar, &bars);
    const BarLess = struct {
        fn f(_: void, p: Bar, q: Bar) bool {
            return p.x + p.y < q.x + q.y;
        }
    };
    std.sort.block(Bar, byDepth, {}, BarLess.f);
    for (byDepth) |b| try box(&s, iso, b.x, b.y, 0, b.w, b.w, b.h, if (b.hi) RED else "#d9c39a", .{});
    for (bars) |b| {
        const t = iso.p(b.x + b.w / 2, b.y + b.w / 2, b.h);
        try s.text(t.x, t.y - 26, try std.fmt.allocPrint(a, "{d}", .{b.v}), 40, .{ .fill = if (b.hi) RED else INK, .fam = SERIF, .weight = 700, .anchor = "middle", .halo = PAPER });
        const n = iso.p(b.x, D + 0.1, 0);
        try s.text(n.x - 6, n.y + 30, b.name, 28, .{ .fill = if (b.hi) INK else MUTED, .weight = if (b.hi) 700 else 400, .anchor = "end" });
    }
    try note(&s, "示例数据，取近年估计", 96, 930);
    try subtitle(&s, "五个国家里，乌兹别克斯坦人口最多");
    try s.save(io, out, "03-柱状图.svg");
}

// ───────────────────────────── 04 地图：五国板块，高度表示人口 ─────────────────────────────

/// 道格拉斯—普克抽稀（闭合环）：先找出离起点最远的点，从那里分成两段各抽稀。
fn simplify(a: Allocator, pts: []const Pt, eps: f64) ![]Pt {
    var best: usize = 0;
    var best_d: f64 = -1;
    for (pts, 0..) |p, i| {
        const d = hypot(p.x - pts[0].x, p.y - pts[0].y);
        if (d > best_d) {
            best_d = d;
            best = i;
        }
    }
    const k = best;
    const first = try rdp(a, pts[0 .. k + 1], eps);
    const second_in = try a.alloc(Pt, pts.len - k + 1);
    @memcpy(second_in[0 .. pts.len - k], pts[k..]);
    second_in[pts.len - k] = pts[0];
    const second = try rdp(a, second_in, eps);
    var out: std.ArrayList(Pt) = .empty;
    try out.appendSlice(a, first[0 .. first.len - 1]);
    try out.appendSlice(a, second[0 .. second.len - 1]);
    return out.items;
}

fn rdp(a: Allocator, seq: []const Pt, eps: f64) ![]Pt {
    if (seq.len < 3) return a.dupe(Pt, seq);
    const p0 = seq[0];
    const p1 = seq[seq.len - 1];
    const dx = p1.x - p0.x;
    const dy = p1.y - p0.y;
    const h = hypot(dx, dy);
    const m = if (h == 0) 1e-9 else h;
    var best: f64 = -1;
    var idx: usize = 0;
    for (seq[1 .. seq.len - 1], 1..) |p, i| {
        const d = @abs(dy * (p.x - p0.x) - dx * (p.y - p0.y)) / m;
        if (d > best) {
            best = d;
            idx = i;
        }
    }
    if (best <= eps) {
        const out = try a.alloc(Pt, 2);
        out[0] = p0;
        out[1] = p1;
        return out;
    }
    const left = try rdp(a, seq[0 .. idx + 1], eps);
    const right = try rdp(a, seq[idx..], eps);
    var out: std.ArrayList(Pt) = .empty;
    try out.appendSlice(a, left[0 .. left.len - 1]);
    try out.appendSlice(a, right);
    return out.items;
}

fn jnum(v: std.json.Value) f64 {
    return switch (v) {
        .float => |x| x,
        .integer => |x| @floatFromInt(x),
        .number_string => |x| std.fmt.parseFloat(f64, x) catch 0,
        else => 0,
    };
}

const Poly = struct { rid: []const u8, pts: []const Pt, bbox: [4]f64 };

fn radians(d: f64) f64 {
    return d * (std.math.pi / 180.0);
}

const MapCtx = struct {
    const V0: f64 = 40;
    const V1: f64 = 920;
    const U0: f64 = 330;
    const U1: f64 = 1480;
    const UC: f64 = (U0 + U1) / 2;
    const SC: f64 = 1.3;
    const TILT: f64 = 0.5;
    const Y0: f64 = 340;

    fn f(v: f64) f64 {
        return 0.86 + 0.14 * (v - V0) / (V1 - V0);
    }

    fn P(u: f64, v: f64, z: f64) Pt {
        const k = SC * f(v);
        return .{ .x = 960 + (u - UC) * k, .y = Y0 + (v - V0) * SC * TILT - z * k };
    }

    fn inside(u: f64, v: f64) bool {
        return U0 - 60 <= u and u <= U1 + 60 and V0 - 30 <= v and v <= V1 + 10;
    }
};

const Proj = struct { n: f64, F: f64, rho0: f64, k: f64, lon0: f64, x0: f64, y0: f64 };

fn lonlat(pr: Proj, lon: f64, lat: f64) Pt {
    const rho = pr.F / pow(tan(std.math.pi / 4.0 + radians(lat) / 2), pr.n);
    const th = pr.n * radians(lon - pr.lon0);
    return .{ .x = pr.x0 + pr.k * rho * sin(th), .y = pr.y0 - pr.k * (pr.rho0 - rho * cos(th)) };
}

const RunKey = struct { zl: f64, q: i64 };
const Run = struct { key: RunKey, chain: []const Pt };

fn sceneMap(a: Allocator, io: Io, root: []const u8, out: []const u8) !void {
    var s = try Svg.init(a);
    try header(&s, "第二部分 · 谁在用水", "五国人口，乌兹别克斯坦最多");
    const path = try std.fs.path.join(a, &.{ root, "data/map/views/zhongya.json" });
    const text = try sys.readFile(io, a, path, 64 << 20);
    const view = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    const pj = view.object.get("projection").?.object;
    const pr: Proj = .{ .n = jnum(pj.get("n").?), .F = jnum(pj.get("F").?), .rho0 = jnum(pj.get("rho0").?), .k = jnum(pj.get("k").?), .lon0 = jnum(pj.get("lon0").?), .x0 = jnum(pj.get("x0").?), .y0 = jnum(pj.get("y0").?) };

    // 五国（按视野里的顺序）与各自的高度
    var polys: std.ArrayList(Poly) = .empty;
    var hgt = std.StringHashMap(f64).init(a);
    var names = std.StringHashMap([]const u8).init(a);
    var pops = std.StringHashMap(i64).init(a);
    for (view.object.get("regions").?.array.items) |rv| {
        const r = rv.object;
        const name = r.get("name").?.string;
        const pop = for (POP) |p| {
            if (std.mem.eql(u8, p.name, name)) break p.v;
        } else continue;
        const rid = r.get("id").?.string;
        try hgt.put(rid, 10 + @as(f64, @floatFromInt(pop)) * 0.017);
        try names.put(rid, name);
        try pops.put(rid, pop);
        for (r.get("polygons").?.array.items) |ring| {
            const pts = try a.alloc(Pt, ring.array.items.len);
            for (ring.array.items, 0..) |pv, i| pts[i] = .{ .x = jnum(pv.array.items[0]), .y = jnum(pv.array.items[1]) };
            const sp = try simplify(a, pts, 1.6);
            if (sp.len < 3) continue;
            var bb = [4]f64{ sp[0].x, sp[0].y, sp[0].x, sp[0].y };
            for (sp) |p| {
                bb[0] = @min(bb[0], p.x);
                bb[1] = @min(bb[1], p.y);
                bb[2] = @max(bb[2], p.x);
                bb[3] = @max(bb[3], p.y);
            }
            try polys.append(a, .{ .rid = rid, .pts = sp, .bbox = bb });
        }
    }

    // 经纬网画在桌面上
    const lats = [_]f64{ 40, 45, 50 };
    for (lats) |lat| {
        var pts: std.ArrayList(Pt) = .empty;
        var lon: i64 = 90;
        while (lon < 190) : (lon += 1) {
            const q = lonlat(pr, @as(f64, @floatFromInt(lon)) / 2, lat);
            if (MapCtx.inside(q.x, q.y)) try pts.append(a, MapCtx.P(q.x, q.y, 0));
        }
        try s.pline(pts.items, FAINT, 1.3, "4 7", null);
    }
    var lon: i64 = 55;
    while (lon < 90) : (lon += 5) {
        var pts: std.ArrayList(Pt) = .empty;
        var lat: i64 = 70;
        while (lat < 112) : (lat += 1) {
            const q = lonlat(pr, @floatFromInt(lon), @as(f64, @floatFromInt(lat)) / 2);
            if (MapCtx.inside(q.x, q.y)) try pts.append(a, MapCtx.P(q.x, q.y, 0));
        }
        try s.pline(pts.items, FAINT, 1.3, "4 7", null);
    }

    const Owner = struct {
        fn of(ps: []const Poly, pt: Pt, me: []const u8) ?[]const u8 {
            for (ps) |p| {
                if (std.mem.eql(u8, p.rid, me)) continue;
                if (p.bbox[0] <= pt.x and pt.x <= p.bbox[2] and p.bbox[1] <= pt.y and pt.y <= p.bbox[3] and pip(pt, p.pts)) return p.rid;
            }
            return null;
        }
    };

    // 桌面上的影子：底面整体往右下挪，挪多少看高度
    for (polys.items) |p| {
        const h = hgt.get(p.rid).?;
        const pts = try a.alloc(Pt, p.pts.len);
        for (p.pts, 0..) |q, i| pts[i] = MapCtx.P(q.x + 0.45 * h, q.y + 0.4 * h, 0);
        try s.poly(pts, SHADE, null, 1, 0.12);
    }

    const sorted = try a.dupe(Poly, polys.items);
    const ByH = struct {
        fn less(m: *std.StringHashMap(f64), x: Poly, y: Poly) bool {
            return m.get(x.rid).? < m.get(y.rid).?;
        }
    };
    std.sort.insertion(Poly, sorted, &hgt, ByH.less);
    for (sorted) |p| {
        const rid = p.rid;
        const h = hgt.get(rid).?;
        const col: []const u8 = if (std.mem.eql(u8, rid, "UZB")) RED else "#efe3cc";
        // 立面：逐边看朝向和邻居高度，再把相邻、同明暗、同底高的边连成一条带子画，免得一段一段起缝
        var runs: std.ArrayList(Run) = .empty;
        var cur: std.ArrayList(Pt) = .empty;
        var key0: ?RunKey = null;
        const sg: f64 = if (area(a, p.pts) > 0) 1 else -1;
        const L = p.pts.len;
        for (try outward(a, p.pts), 0..) |e, i| {
            const hm = hypot(e.nx, e.ny);
            const m = if (hm == 0) 1 else hm;
            const nx = e.nx / m;
            const ny = e.ny / m;
            // 明暗按前后各 4 个点连成的弦的朝向算：锯齿状的边界不会一段亮一段暗
            const c0 = p.pts[(i + L - 4 % L) % L];
            const c1 = p.pts[(i + 5) % L];
            const ex = c1.x - c0.x;
            const ey = c1.y - c0.y;
            const he = hypot(ex, ey);
            const em = if (he == 0) 1 else he;
            const sx = ey / em * sg;
            const sy = -ex / em * sg;
            var key: ?RunKey = null;
            if (ny >= 0.05) {
                const mid = Pt{ .x = (e.a.x + e.b.x) / 2 + nx * 1.6, .y = (e.a.y + e.b.y) / 2 + ny * 1.6 };
                const o = Owner.of(polys.items, mid, rid);
                const zl: f64 = if (o) |oo| hgt.get(oo).? else 0.0;
                if (zl < h) key = .{ .zl = zl, .q = @intFromFloat(roundInt((1 - (sx * -0.5 + sy * 0.87)) / 2 * 3)) };
            }
            const differ = if (key == null and key0 == null) false else if (key == null or key0 == null) true else (key.?.zl != key0.?.zl or key.?.q != key0.?.q);
            if (differ and cur.items.len > 0) {
                try runs.append(a, .{ .key = key0.?, .chain = cur.items });
                cur = .empty;
            }
            if (key != null) {
                if (cur.items.len == 0) try cur.append(a, e.a);
                try cur.append(a, e.b);
            }
            key0 = key;
        }
        if (cur.items.len > 0) try runs.append(a, .{ .key = key0.?, .chain = cur.items });
        const RunMean = struct {
            fn mean(a2: Allocator, r: Run) f64 {
                const ys = a2.alloc(f64, r.chain.len) catch return 0;
                for (r.chain, 0..) |q, i| ys[i] = q.y;
                return sumFloats(ys) / @as(f64, @floatFromInt(r.chain.len));
            }
            fn less(a2: Allocator, x: Run, y: Run) bool {
                return mean(a2, x) < mean(a2, y);
            }
        };
        std.sort.insertion(Run, runs.items, a, RunMean.less);
        for (runs.items) |r| {
            const c = try mix(a, col, 0.08 + 0.3 * @as(f64, @floatFromInt(r.key.q)) / 3, SHADE);
            const pts = try a.alloc(Pt, r.chain.len * 2);
            for (r.chain, 0..) |q, i| {
                pts[i] = MapCtx.P(q.x, q.y, h);
                pts[r.chain.len * 2 - 1 - i] = MapCtx.P(q.x, q.y, r.key.zl);
            }
            try s.poly(pts, c, c, 0.6, null);
        }
        const top = try a.alloc(Pt, p.pts.len);
        for (p.pts, 0..) |q, i| top[i] = MapCtx.P(q.x, q.y, h);
        try s.poly(top, col, try mix(a, col, 0.45, SHADE), 1.3, null);
    }

    const Anchor = struct { rid: []const u8, u: f64, v: f64 };
    const anchors = [_]Anchor{ .{ .rid = "KAZ", .u = 930, .v = 330 }, .{ .rid = "UZB", .u = 720, .v = 590 }, .{ .rid = "TKM", .u = 640, .v = 760 }, .{ .rid = "KGZ", .u = 1235, .v = 610 }, .{ .rid = "TJK", .u = 1075, .v = 765 } };
    for (anchors) |an| {
        const q = MapCtx.P(an.u, an.v, hgt.get(an.rid).?);
        const hi = std.mem.eql(u8, an.rid, "UZB");
        const halo: []const u8 = if (hi) RED else "#efe3cc";
        try s.text(q.x, q.y - 6, names.get(an.rid).?, 28, .{ .fill = if (hi) "#ffffff" else INK, .weight = 700, .anchor = "middle", .halo = halo });
        try s.text(q.x, q.y + 34, try std.fmt.allocPrint(a, "{d} 万", .{pops.get(an.rid).?}), 32, .{ .fill = if (hi) "#ffffff" else RED, .fam = SERIF, .weight = 700, .anchor = "middle", .halo = halo });
    }
    try note(&s, "示意图，未经审定；板块高度表示人口（示例数据）", 96, 940);
    try subtitle(&s, "板块越高，人口越多");
    try s.save(io, out, "04-地图.svg");
}

// ───────────────────────────── 05 时间线：四个水槽 ─────────────────────────────

const Slab = struct { x: f64, y: f64, w: f64, d: f64, h: f64 };
const Station = struct { yr: []const u8, txt: []const u8, waters: []const Slab, dams: []const Slab };

fn sceneTimeline(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try header(&s, "第一部分 · 消失的海", "咸海的半个世纪");
    const iso = Iso{ .ox = 600, .oy = 300, .u = 62 };
    const step: f64 = 3.9;
    const size: f64 = 2.2;
    const L = 3 * step + size + 0.6;
    s.add("<ellipse cx=\"1040\" cy=\"930\" rx=\"560\" ry=\"50\" fill=\"url(#soft)\"/>");
    try box(&s, iso, 0, 0, -0.35, L, size + 0.6, 0.35, BOARD, .{ .layers = 1 });
    var xs: [4]f64 = undefined;
    for (&xs, 0..) |*x, i| x.* = 0.3 + @as(f64, @floatFromInt(i)) * step;
    for (0..3) |i| {
        try s.line(iso.p0(xs[i] + size + 0.15, 0.3 + size / 2), iso.p0(xs[i + 1] - 0.15, 0.3 + size / 2), try mix(a, BOARD, 0.35, SHADE), 3, "2 9", null);
    }
    const y0: f64 = 0.3;
    const stations = [_]Station{
        .{ .yr = "1960", .txt = "大规模引水种棉开始", .waters = &.{.{ .x = 0, .y = 0, .w = 2.0, .d = 2.0, .h = 1.0 }}, .dams = &.{} },
        .{ .yr = "1987", .txt = "湖面退缩，分成南北两片", .waters = &.{ .{ .x = 0, .y = 0, .w = 0.75, .d = 2.0, .h = 0.45 }, .{ .x = 1.15, .y = 0.35, .w = 0.85, .d = 1.65, .h = 0.32 } }, .dams = &.{} },
        .{ .yr = "2005", .txt = "北面筑坝，北咸海回升", .waters = &.{ .{ .x = 0, .y = 0, .w = 0.75, .d = 2.0, .h = 0.62 }, .{ .x = 1.25, .y = 0.6, .w = 0.75, .d = 1.4, .h = 0.2 } }, .dams = &.{.{ .x = 0.8, .y = 0, .w = 0.18, .d = 2.0, .h = 0.7 }} },
        .{ .yr = "2014", .txt = "南咸海东盆地第一次干涸", .waters = &.{ .{ .x = 0, .y = 0, .w = 0.75, .d = 2.0, .h = 0.62 }, .{ .x = 1.6, .y = 1.35, .w = 0.4, .d = 0.65, .h = 0.1 } }, .dams = &.{.{ .x = 0.8, .y = 0, .w = 0.18, .d = 2.0, .h = 0.7 }} },
    };
    const Item = struct { sl: Slab, c: []const u8 };
    const ItemLess = struct {
        fn less(_: void, p: Item, q: Item) bool {
            return p.sl.x + p.sl.y < q.sl.x + q.sl.y;
        }
    };
    for (stations, 0..) |st, i| {
        const x0 = xs[i];
        try boxShadow(a, &s, iso, x0, y0, 0, size, size, 1.2, 0.15);
        // 水槽：底板、盐壳、后两面槽壁
        try box(&s, iso, x0, y0, 0, size, size, 0.12, PAPER_DEEP, .{});
        try s.poly(&.{ iso.p(x0 + 0.1, y0 + 0.1, 0.121), iso.p(x0 + 2.1, y0 + 0.1, 0.121), iso.p(x0 + 2.1, y0 + 2.1, 0.121), iso.p(x0 + 0.1, y0 + 2.1, 0.121) }, "#ebe6da", "#d6cfbf", 1, null);
        try box(&s, iso, x0, y0, 0.12, size, 0.1, 1.15, CARD, .{ .hl = false });
        try box(&s, iso, x0, y0 + 0.1, 0.12, 0.1, size - 0.1, 1.15, CARD, .{ .hl = false });
        var items: std.ArrayList(Item) = .empty;
        for (st.waters) |w| try items.append(a, .{ .sl = w, .c = WATER });
        for (st.dams) |d| try items.append(a, .{ .sl = d, .c = RED });
        std.sort.insertion(Item, items.items, {}, ItemLess.less);
        for (items.items) |it| {
            const top: ?[]const u8 = if (std.mem.eql(u8, it.c, WATER)) try lift(a, it.c, 0.15) else null;
            try box(&s, iso, x0 + 0.1 + it.sl.x, y0 + 0.1 + it.sl.y, 0.12, it.sl.w, it.sl.d, it.sl.h, it.c, .{ .top = top });
        }
        // 前两面槽壁画成半透明，看得见水
        const xa = x0;
        const xb = x0 + size;
        const ya = y0;
        const yb = y0 + size;
        const za: f64 = 0.12;
        const zb: f64 = 1.27;
        const edge = try mix(a, CARD, 0.45, SHADE);
        try s.poly(&.{ iso.p(xb, ya, za), iso.p(xb, yb, za), iso.p(xb, yb, zb), iso.p(xb, ya, zb) }, "#ffffff", edge, 1.2, 0.18);
        try s.poly(&.{ iso.p(xa, yb, za), iso.p(xb, yb, za), iso.p(xb, yb, zb), iso.p(xa, yb, zb) }, "#ffffff", edge, 1.2, 0.24);
        try s.pline(&.{ iso.p(xa, ya, zb), iso.p(xb, ya, zb), iso.p(xb, yb, zb), iso.p(xa, yb, zb), iso.p(xa, ya, zb) }, edge, 1.4, null, null);
        const t = iso.p(x0 + size, y0, zb);
        try s.line(.{ .x = t.x + 6, .y = t.y - 4 }, .{ .x = t.x + 46, .y = t.y - 40 }, INK, 1.6, null, null);
        try s.text(t.x + 52, t.y - 72, st.yr, 50, .{ .fill = RED, .fam = SERIF, .weight = 700 });
        try s.text(t.x + 52, t.y - 32, st.txt, 28, .{ .weight = 500, .halo = PAPER });
    }
    try note(&s, "示例：年份与事件按公开报道整理，样张未逐项核对", 96, 930);
    try subtitle(&s, "从开始大规模引水，到东盆地第一次见底，用了五十多年");
    try s.save(io, out, "05-时间线.svg");
}

// ───────────────────────────── 06 要点：悬在不同高度的厚卡片 ─────────────────────────────

fn sceneCards(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try header(&s, "第一部分 · 消失的海", "海是怎么干的");
    const Card = struct { num: []const u8, head: []const u8, body: [2][]const u8, lz: f64 };
    const cards = [_]Card{
        .{ .num = "1", .head = "上游引水", .body = .{ "两条河的水大量", "引去浇棉花和稻田" }, .lz = 70 },
        .{ .num = "2", .head = "入湖锐减", .body = .{ "流到湖里的水", "一年比一年少" }, .lz = 45 },
        .{ .num = "3", .head = "越干越咸", .body = .{ "蒸发多于补给", "湖面退缩、盐分变浓" }, .lz = 22 },
    };
    const x: i64 = 130;
    const y: i64 = 300;
    const w: i64 = 500;
    const h: i64 = 410;
    for (cards, 0..) |c, ii| {
        const i: i64 = @intCast(ii);
        const cx = x + i * 580;
        const cy = y + i * 70;
        const fx: f64 = @floatFromInt(cx);
        const fy: f64 = @floatFromInt(cy);
        try slabCard(a, &s, fx, fy, @floatFromInt(w), @floatFromInt(h), 18, CARD, c.lz);
        try extruded(a, &s, fx + 44, fy + 150, &.{.{ .text = c.num, .size = 130 }}, RED, try mix(a, RED, 0.45, SHADE), 12, SERIF, 900, "start");
        try s.text(fx + 150, fy + 128, c.head, 52, .{ .fam = SERIF, .weight = 700 });
        s.add(try std.fmt.allocPrint(a, "<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"2\" fill=\"{s}\"/>", .{ cx + 44, cy + 190, w - 88, FAINT }));
        for (c.body, 0..) |line, j| try s.text(fx + 44, fy + 260 + @as(f64, @floatFromInt(j)) * 52, line, 34, .{ .fill = MUTED });
    }
    try note(&s, "卡片离桌面越高，影子越远越淡；镜头平移时高的卡片移得多（视差）", 96, 900);
    try subtitle(&s, "棉田越开越多，湖就越来越小");
    try s.save(io, out, "06-要点卡片.svg");
}

// ───────────────────────────── 00 规范 ─────────────────────────────

fn panel(a: Allocator, s: *Svg, x: i64, y: i64, w: i64, h: i64, title: []const u8) !void {
    s.add(try std.fmt.allocPrint(a, "<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\" rx=\"10\" fill=\"{s}\" fill-opacity=\"0.55\" stroke=\"{s}\" stroke-width=\"1.2\"/>", .{ x, y, w, h, CARD, FAINT }));
    try s.text(@floatFromInt(x + 28), @floatFromInt(y + 50), title, 34, .{ .fam = SERIF, .weight = 700 });
}

fn sceneSpec(a: Allocator, io: Io, out: []const u8) !void {
    var s = try Svg.init(a);
    try s.text(96, 120, "纸模沙盘 · 风格规范", 60, .{ .fam = SERIF, .weight = 900 });
    try s.text(100, 172, "所有物件像桌上的纸板模型；同一台轴测相机、同一盏灯；字留在屏幕平面。", 30, .{ .fill = MUTED });

    // A 相机与光
    try panel(a, &s, 96, 220, 860, 380, "① 相机与光");
    var iso = Iso{ .ox = 330, .oy = 440, .u = 80 };
    try boxShadow(a, &s, iso, 0, 0, 0, 1.2, 1.2, 1.2, 0.16);
    try box(&s, iso, 0, 0, 0, 1.2, 1.2, 1.2, RED, .{});
    const gx: f64 = 470;
    const gy: f64 = 540; // 坐标轴小图
    const Axis = struct { ex: f64, ey: f64, lab: []const u8, ox: f64, oy: f64 };
    const axes = [_]Axis{ .{ .ex = C30, .ey = 0.5, .lab = "x", .ox = 10, .oy = 10 }, .{ .ex = -C30, .ey = 0.5, .lab = "y", .ox = -24, .oy = 10 }, .{ .ex = 0, .ey = -1, .lab = "z", .ox = -8, .oy = -10 } };
    for (axes) |ax| {
        const e = Pt{ .x = gx + ax.ex * 56, .y = gy + ax.ey * 56 };
        try s.line(.{ .x = gx, .y = gy }, e, SLATE, 2.4, null, null);
        try s.text(e.x + ax.ox, e.y + ax.oy, ax.lab, 24, .{ .fill = SLATE, .weight = 700 });
    }
    try s.line(.{ .x = 150, .y = 300 }, .{ .x = 205, .y = 345 }, OCHRE, 4, null, null);
    s.add(try std.fmt.allocPrint(a, "<polygon points=\"212,351 194,346 203,333\" fill=\"{s}\"/>", .{OCHRE}));
    try s.text(128, 310, "光", 26, .{ .fill = OCHRE, .weight = 700 });
    const Row = struct { k: []const u8, c: []const u8, v: []const u8 };
    const rows = [_]Row{
        .{ .k = "顶面", .c = RED, .v = "本色" },
        .{ .k = "左前面", .c = try mix(a, RED, tone(0, 1), SHADE), .v = "混 6% 深褐" },
        .{ .k = "右前面", .c = try mix(a, RED, tone(1, 0), SHADE), .v = "混 22% 深褐" },
        .{ .k = "影子", .c = SHADE, .v = "深褐 15%，落右下" },
    };
    for (rows, 0..) |r, ii| {
        const yy: i64 = 320 + @as(i64, @intCast(ii)) * 58;
        const op: []const u8 = if (std.mem.eql(u8, r.k, "影子")) " fill-opacity=\"0.3\"" else "";
        s.add(try std.fmt.allocPrint(a, "<rect x=\"560\" y=\"{d}\" width=\"34\" height=\"34\" rx=\"4\" fill=\"{s}\"{s}/>", .{ yy - 28, r.c, op }));
        try s.text(610, @floatFromInt(yy), r.k, 28, .{ .weight = 700 });
        try s.text(720, @floatFromInt(yy), r.v, 26, .{ .fill = MUTED });
    }
    try s.text(560, 565, "等轴测，x、y 轴各偏 30°，无透视", 24, .{ .fill = MUTED });

    // B 色板
    try panel(a, &s, 980, 220, 844, 380, "② 色板（沿用报纸配色）");
    iso = .{ .ox = 0, .oy = 0, .u = 46 };
    const Sw = struct { n: []const u8, c: []const u8 };
    const sw = [_]Sw{ .{ .n = "报纸红", .c = RED }, .{ .n = "纸", .c = PAPER }, .{ .n = "底板", .c = BOARD }, .{ .n = "水", .c = WATER }, .{ .n = "赭", .c = OCHRE }, .{ .n = "石板", .c = SLATE }, .{ .n = "橄榄", .c = OLIVE } };
    for (sw, 0..) |c, ii| {
        const cx: f64 = 1050 + @as(f64, @floatFromInt(ii)) * 108;
        iso.ox = cx + 20;
        iso.oy = 330;
        try box(&s, iso, 0, 0, 0, 1, 1, 1.2, c.c, .{});
        try s.text(cx + 20, 450, c.n, 24, .{ .weight = 700, .anchor = "middle" });
        try s.text(cx + 20, 480, c.c, 18, .{ .fill = MUTED, .anchor = "middle" });
    }
    try s.text(1008, 560, "暗面不加黑，往深褐 #2b2119 里混；高光只给顶面两条前棱。", 24, .{ .fill = MUTED });

    // C 文字
    try panel(a, &s, 96, 630, 860, 300, "③ 字留在屏幕平面");
    iso = .{ .ox = 250, .oy = 770, .u = 50 };
    try boxShadow(a, &s, iso, 0, 0, 0, 1.6, 1.6, 1.4, 0.15);
    try box(&s, iso, 0, 0, 0, 1.6, 1.6, 1.4, WATER, .{});
    try leader(&s, a, iso.p(0.8, 0.8, 1.4), .{ .x = 380, .y = 705 }, "平放，引线连过去", 26, "start", INK, true);
    try s.text(110, 905, "✓ 读得清，版式检查照旧", 26, .{ .fill = "#2f6b3a", .weight = 700 });
    const iso2 = Iso{ .ox = 760, .oy = 770, .u = 50 };
    try box(&s, iso2, 0, 0, 0, 1.6, 1.6, 1.4, WATER, .{});
    const q = iso2.p(0.15, 1.6, 0.75);
    s.add(try std.fmt.allocPrint(a, "<text font-family=\"{s}\" font-size=\"24\" font-weight=\"700\" fill=\"{s}\" transform=\"matrix({s},0.5,0,1,{s},{s})\">贴斜面</text>", .{ SANS, INK, try fixed(a, C30, 3), try f1(a, q.x), try f1(a, q.y) }));
    try s.text(660, 905, "✗ 歪斜难读", 26, .{ .fill = RED, .weight = 700 });

    // D 动作
    try panel(a, &s, 980, 630, 844, 300, "④ 动作");
    iso = .{ .ox = 1110, .oy = 770, .u = 50 };
    try s.poly(&.{ iso.p(0, 0, 0), iso.p(1, 0, 0), iso.p(1, 1, 0), iso.p(0, 1, 0) }, SHADE, null, 1, 0.1);
    try box(&s, iso, 0, 0, 0, 1, 1, 0.9, RED, .{});
    const segs = [_][2]Pt{ .{ iso.p(0, 1, 0.9), iso.p(0, 1, 2.0) }, .{ iso.p(1, 1, 0.9), iso.p(1, 1, 2.0) }, .{ iso.p(1, 0, 0.9), iso.p(1, 0, 2.0) } };
    for (segs) |sg| try s.line(sg[0], sg[1], RED, 1.6, "5 6", null);
    try s.pline(&.{ iso.p(0, 1, 2.0), iso.p(1, 1, 2.0), iso.p(1, 0, 2.0), iso.p(0, 0, 2.0), iso.p(0, 1, 2.0) }, RED, 1.6, "5 6", null);
    try s.text(1110, 900, "长出：自下而上", 24, .{ .weight = 700, .anchor = "middle" });
    iso = .{ .ox = 1380, .oy = 800, .u = 50 };
    s.add(try std.fmt.allocPrint(a, "<ellipse cx=\"1380\" cy=\"838\" rx=\"55\" ry=\"20\" fill=\"{s}\" fill-opacity=\"0.16\"/>", .{SHADE}));
    try box(&s, iso, 0, 0, 2.0, 1, 1, 0.7, OCHRE, .{});
    for ([_]f64{ -30, 0, 30 }) |dx| try s.line(.{ .x = 1380 + dx, .y = 735 }, .{ .x = 1380 + dx, .y = 790 }, MUTED, 1.6, "3 6", null);
    try s.text(1380, 900, "落下：带影子，轻弹", 24, .{ .weight = 700, .anchor = "middle" });
    const Par = struct { lab: []const u8, op: f64, ln: i64 };
    const pars = [_]Par{ .{ .lab = "远", .op = 0.35, .ln = 30 }, .{ .lab = "中", .op = 0.6, .ln = 60 }, .{ .lab = "近", .op = 0.95, .ln = 95 } };
    for (pars, 0..) |pa, ii| {
        const i: i64 = @intCast(ii);
        const x0 = 1560 + i * 26;
        const y0 = 700 + i * 50;
        s.add(try std.fmt.allocPrint(a, "<rect x=\"{d}\" y=\"{d}\" width=\"120\" height=\"70\" rx=\"6\" fill=\"{s}\" fill-opacity=\"{s}\"/>", .{ x0, y0, SLATE, try repr(a, pa.op) }));
        try s.line(.{ .x = @floatFromInt(x0 + 135), .y = @floatFromInt(y0 + 35) }, .{ .x = @floatFromInt(x0 + 135 + pa.ln), .y = @floatFromInt(y0 + 35) }, INK, 2.4, null, null);
        s.add(try std.fmt.allocPrint(a, "<polygon points=\"{d},{d} {d},{d} {d},{d}\" fill=\"{s}\"/>", .{ x0 + 145 + pa.ln, y0 + 35, x0 + 133 + pa.ln, y0 + 28, x0 + 133 + pa.ln, y0 + 42, INK }));
        try s.text(@floatFromInt(x0 + 60), @floatFromInt(y0 + 46), pa.lab, 26, .{ .fill = "#ffffff", .weight = 700, .anchor = "middle" });
    }
    try s.text(1700, 900, "视差：近快远慢", 24, .{ .weight = 700, .anchor = "middle" });
    try s.text(96, 1010, "只用多边形、渐变、透明度；没有模糊和滤镜，Typst 能照画。数据为示例。", 26, .{ .fill = MUTED });
    try s.save(io, out, "00-规范.svg");
}

const INDEX_HEAD =
    \\<!DOCTYPE html>
    \\<html lang="zh-CN"><head><meta charset="utf-8"><title>纸模沙盘 · 三维风格样张</title>
    \\<style>
    \\body{margin:0;background:#2b2119;color:#f6f1e6;font-family:"Noto Sans CJK SC","Microsoft YaHei",sans-serif}
    \\main{max-width:1500px;margin:0 auto;padding:32px}
    \\h1{font-family:"Source Han Serif SC","Source Han Serif CN",serif;font-weight:900;margin:0 0 8px}
    \\p{color:#cfc4b0;margin:0 0 28px}
    \\figure{margin:0 0 40px}
    \\img{width:100%;display:block;border-radius:6px;box-shadow:0 10px 30px rgba(0,0,0,.35)}
    \\figcaption{margin-top:10px;color:#cfc4b0}
    \\</style></head><body><main>
    \\<h1>纸模沙盘 · 三维风格样张</h1>
    \\<p>每一张都是 1920×1080 的成片画面；字幕条和“示例数据”是为了看整体效果。</p>
    \\
;
const INDEX_TAIL = "\n</main></body></html>\n";

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    if (ctx.args.len > 1 or (ctx.args.len == 1 and (std.mem.eql(u8, ctx.args[0], "--help") or std.mem.eql(u8, ctx.args[0], "-h")))) {
        std.debug.print("用法：zzdev diorama-samples [输出目录]   默认写回仓库的 docs/三维风格/（仓库根取 ZZ_ROOT，否则当前目录）\n", .{});
        return if (ctx.args.len == 1) 0 else 2;
    }
    const root = ctx.env("ZZ_ROOT") orelse ".";
    const out = if (ctx.args.len == 1) ctx.args[0] else try std.fs.path.join(a, &.{ root, "docs/三维风格" });
    try sys.mkdirp(ctx.io, out);
    try sceneSpec(a, ctx.io, out);
    try sceneTitle(a, ctx.io, out);
    try sceneNumber(a, ctx.io, out);
    try sceneBars(a, ctx.io, out);
    try sceneMap(a, ctx.io, root, out);
    try sceneTimeline(a, ctx.io, out);
    try sceneCards(a, ctx.io, out);
    const caps = [_][2][]const u8{
        .{ "00-规范.svg", "规范：相机、光、色板、字、动作" },
        .{ "01-片头.svg", "片头：等高线纸层做的咸海沙盘" },
        .{ "02-大数字.svg", "大数字：立体字＋虚实水体对比" },
        .{ "03-柱状图.svg", "柱状图：带墙角的轴测柱" },
        .{ "04-地图.svg", "地图：五国板块按人口抬高，正北朝上" },
        .{ "05-时间线.svg", "时间线：四个水槽" },
        .{ "06-要点卡片.svg", "要点：悬在不同高度的厚卡片" },
    };
    var html: std.Io.Writer.Allocating = .init(a);
    try html.writer.writeAll(INDEX_HEAD);
    for (caps, 0..) |c, i| {
        if (i > 0) try html.writer.writeByte('\n');
        try html.writer.print("<figure><img src=\"{s}\" alt=\"{s}\"><figcaption>{s}</figcaption></figure>", .{ c[0], c[1], c[1] });
    }
    try html.writer.writeAll(INDEX_TAIL);
    try sys.writeAtomic(ctx.io, a, try std.fs.path.join(a, &.{ out, "index.html" }), html.written());
    std.debug.print("[样张] 7 张 SVG 与 index.html → {s}\n", .{out});
    return 0;
}
