//! 示例曲库（H1）：合成新闻类、节奏克制的片头曲、转场音效、铺底与片尾曲，写成 48 kHz 立体声 WAV，
//! 连同 music.json 放进音乐库目录（默认 $ZZ_HOME/music，不进仓库）。
//!
//!     zzdev make-music [--out 目录] [--variants 2] [--bed-seconds 64] [--no-measure]
//!
//! 听感：柔和的和弦铺垫（多个略微失谐的谐波合成音，高次谐波递减，没有纯正弦或方波）、慢起慢收、
//! 电钢琴似的短旋律、低音与很轻的拨弦律动；转场音效是一个短促上扬的过渡音；铺底很素、可以无缝循环
//! （音符与混响都按环形处理）。都是程序合成的示例，许可写“自制，CC0”，待人试听后替换。
//!
//! 有 ffmpeg 时顺便量出每首的响度（LUFS）写进 music.json；--no-measure 时不写，由 zz 混音前自己量并缓存。
//!
//! 算法照搬原先的 Python 脚本（numpy），文件名、music.json 的字段都不变。不同的两处：
//! - 随机数换成按曲名定种的 Zig 随机数（种子仍是曲名的 CRC-32），结果确定；
//! - 固定频率的正弦用单位向量逐步旋转生成，指数衰减用逐样本相乘生成，不逐点调用 libm，
//!   快一个数量级，误差在 1e-11 的量级。
//!
//! 频域带通与卷积混响要任意长度的 FFT，标准库里没有，写在下面：素因子只有 2、3、5、7 的长度（这里用到的
//! 几乎都是）直接做混合基数的库利－图基，其余长度用布卢斯坦算法。左右两个声道打包成一个复数序列，
//! 一次变换同时处理。

const std = @import("std");
const json = std.json;
const sys = @import("../sys.zig");
const wav = @import("../wav.zig");
const Ctx = @import("ctx.zig").Ctx;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const SR = 48000;
const license = "自制，CC0";
const author = "真真示例曲库";
const note_text = "程序合成的示例，待人试听替换";
const source_text = "zzdev make-music";

const tau = 2.0 * std.math.pi;

// ───────────────────────────── 快速傅里叶变换 ─────────────────────────────

pub const C = extern struct { re: f64, im: f64 };

fn mul(a: C, c: f64, s: f64) C {
    return .{ .re = a.re * c - a.im * s, .im = a.re * s + a.im * c };
}

pub fn nextPow2(x: usize) usize {
    var p: usize = 1;
    while (p < x) p <<= 1;
    return p;
}

pub const Fft = struct {
    arena: Allocator,
    /// 2 的幂的长度的三角函数表：cos[t] = cos(2πt/n)，各 2 的幂的长度共用，不够大时重建更大的。
    pow_tab: Table = .{ .n = 0, .cos = &.{}, .sin = &.{} },
    /// 别的长度的表，各按自己的长度建。
    others: std.ArrayList(Table) = .empty,
    /// 数字倒序时暂存输入，以及布卢斯坦算法的工作区。
    src: []C = &.{},
    work: []C = &.{},
    /// 布卢斯坦算法里啁啾信号的频谱，按（长度、方向）缓存。
    chirps: std.ArrayList(Chirp) = .empty,

    const Table = struct { n: usize, cos: []f64, sin: []f64 };
    const Chirp = struct { n: usize, inverse: bool, spec: []C };

    pub fn init(arena: Allocator) Fft {
        return .{ .arena = arena };
    }

    /// 建长度为 size 的三角函数表：每 64 点用 libm 算一个准确的起点，中间用复数乘法逐步旋转。
    fn build(arena: Allocator, size: usize) !Table {
        const cos = try arena.alloc(f64, size);
        const sin = try arena.alloc(f64, size);
        const c1 = @cos(tau / @as(f64, @floatFromInt(size)));
        const s1 = @sin(tau / @as(f64, @floatFromInt(size)));
        const block = 64;
        var b: usize = 0;
        while (b < size) : (b += block) {
            const ang = tau * @as(f64, @floatFromInt(b)) / @as(f64, @floatFromInt(size));
            var cb = @cos(ang);
            var sb = @sin(ang);
            var j: usize = 0;
            while (j < block and b + j < size) : (j += 1) {
                cos[b + j] = cb;
                sin[b + j] = sb;
                const cb2 = cb * c1 - sb * s1;
                const sb2 = sb * c1 + cb * s1;
                cb = cb2;
                sb = sb2;
            }
        }
        return .{ .n = size, .cos = cos, .sin = sin };
    }

    /// 长度 n 的变换要用的表：长度是 n 的倍数（2 的幂共用一张不断加大的表，其余各建一张）。
    fn tableFor(self: *Fft, n: usize) !*const Table {
        if (n == nextPow2(n)) {
            if (self.pow_tab.n < n) self.pow_tab = try build(self.arena, n);
            return &self.pow_tab;
        }
        for (self.others.items) |*t| if (t.n == n) return t;
        try self.others.append(self.arena, try build(self.arena, n));
        return &self.others.items[self.others.items.len - 1];
    }

    fn ensureWork(self: *Fft, m: usize) !void {
        if (self.src.len >= m and self.work.len >= m) return;
        self.src = try self.arena.alloc(C, m);
        self.work = try self.arena.alloc(C, m);
    }

    /// 把长度分解成基数（从最高位到最低位）：2 两两并成 4，多出来的一个 2 放在最前面，然后是 3、5、7。
    /// 有别的素因子时返回 null（那种长度走布卢斯坦算法）。
    fn factorize(n: usize, out: *[96]usize) ?[]const usize {
        var rest = n;
        var counts = [4]usize{ 0, 0, 0, 0 };
        for ([_]usize{ 2, 3, 5, 7 }, 0..) |p, i| {
            while (rest % p == 0) : (rest /= p) counts[i] += 1;
        }
        if (rest != 1) return null;
        var count: usize = 0;
        if (counts[0] % 2 == 1) {
            out[count] = 2;
            count += 1;
        }
        for ([_]usize{ 4, 3, 5, 7 }, 0..) |r, i| {
            const c = if (r == 4) counts[0] / 2 else counts[i];
            for (0..c) |_| {
                out[count] = r;
                count += 1;
            }
        }
        return out[0..count];
    }

    /// 原位的时分法库利－图基：输入按基数把数字倒序，再从最里面一级起逐级做（第一级的下标就是输入的最高位），
    /// 输出是自然顺序。基数 4、2 用专门的蝴蝶，3、5、7 用通用的写法。
    fn direct(self: *Fft, z: []C, inverse: bool, radices: []const usize, tab: *const Table) void {
        const n = z.len;
        if (n <= 1) return;
        const src = self.src[0..n];
        @memcpy(src, z);
        const nd = radices.len;
        var digits: [96]u8 = @splat(0);
        var q: [96]usize = undefined;
        var w: usize = 1;
        for (0..nd) |j| {
            q[j] = w;
            w *= radices[j];
        }
        var rev: usize = 0;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            var j: usize = nd - 1;
            while (digits[j] == radices[j] - 1) {
                rev -= (radices[j] - 1) * q[j];
                digits[j] = 0;
                j -= 1;
            }
            digits[j] += 1;
            rev += q[j];
            z[rev] = src[i];
        }
        // tab.n 是 n 的倍数：下标按 tab.n / m 放大。
        const step = tab.n / n;
        const sg: f64 = if (inverse) 1 else -1;
        var h: usize = 1;
        for (radices) |r| {
            const m = h * r;
            const scale = n / m;
            var base: usize = 0;
            while (base < n) : (base += m) {
                var k: usize = 0;
                while (k < h) : (k += 1) {
                    const p = base + k;
                    if (r == 4) {
                        const a0 = z[p];
                        var a1 = z[p + h];
                        var a2 = z[p + 2 * h];
                        var a3 = z[p + 3 * h];
                        if (h != 1) {
                            const t = k * scale * step;
                            a1 = mul(a1, tab.cos[t], sg * tab.sin[t]);
                            const t2 = (2 * t) % tab.n;
                            a2 = mul(a2, tab.cos[t2], sg * tab.sin[t2]);
                            const t3 = (3 * t) % tab.n;
                            a3 = mul(a3, tab.cos[t3], sg * tab.sin[t3]);
                        }
                        const s02 = C{ .re = a0.re + a2.re, .im = a0.im + a2.im };
                        const d02 = C{ .re = a0.re - a2.re, .im = a0.im - a2.im };
                        const s13 = C{ .re = a1.re + a3.re, .im = a1.im + a3.im };
                        // 四点变换的核：正变换乘 -i，逆变换乘 +i。
                        const d13 = if (inverse) C{ .re = a3.re - a1.re, .im = a3.im - a1.im } else C{ .re = a1.re - a3.re, .im = a1.im - a3.im };
                        z[p] = .{ .re = s02.re + s13.re, .im = s02.im + s13.im };
                        z[p + h] = .{ .re = d02.re + d13.im, .im = d02.im - d13.re };
                        z[p + 2 * h] = .{ .re = s02.re - s13.re, .im = s02.im - s13.im };
                        z[p + 3 * h] = .{ .re = d02.re - d13.im, .im = d02.im + d13.re };
                    } else if (r == 2) {
                        const a0 = z[p];
                        const a1 = z[p + h];
                        z[p] = .{ .re = a0.re + a1.re, .im = a0.im + a1.im };
                        z[p + h] = .{ .re = a0.re - a1.re, .im = a0.im - a1.im };
                    } else {
                        radixOther(z, tab, base, h, m, k, r, inverse);
                    }
                }
            }
            h = m;
        }
        if (inverse) {
            const f = 1.0 / @as(f64, @floatFromInt(n));
            for (z) |*c| {
                c.re *= f;
                c.im *= f;
            }
        }
    }

    /// 基数 r（3、5、7）的一只蝴蝶：输入在 base + k + l·h，先各乘 e^(∓2πi·lk/m)，再做 r 点变换。
    fn radixOther(z: []C, tab: *const Table, base: usize, h: usize, m: usize, k: usize, r: usize, inverse: bool) void {
        const sg: f64 = if (inverse) 1 else -1;
        const step = tab.n / m;
        var u: [7]C = undefined;
        for (0..r) |l| {
            const a = z[base + k + l * h];
            const t = ((l * k) % m) * step;
            u[l] = if (h == 1) a else mul(a, tab.cos[t], sg * tab.sin[t]);
        }
        const unit = tab.n / r;
        var out: [7]C = undefined;
        for (0..r) |lp| {
            var acc = C{ .re = 0, .im = 0 };
            for (0..r) |l| {
                const t = ((l * lp) % r) * unit;
                const c = tab.cos[t];
                const s = sg * tab.sin[t];
                acc.re += u[l].re * c - u[l].im * s;
                acc.im += u[l].re * s + u[l].im * c;
            }
            out[lp] = acc;
        }
        for (0..r) |lp| z[base + k + lp * h] = out[lp];
    }

    /// 啁啾 e^(-iπk²/n) 的辐角（折到 0～2π）。
    fn chirpAngle(k: usize, n: usize) f64 {
        const r = (k * k) % (2 * n);
        return std.math.pi * @as(f64, @floatFromInt(r)) / @as(f64, @floatFromInt(n));
    }

    fn chirpSpec(self: *Fft, n: usize, inverse: bool, m: usize) error{OutOfMemory}![]C {
        for (self.chirps.items) |c| if (c.n == n and c.inverse == inverse) return c.spec;
        try self.ensureWork(m);
        const w = self.work[0..m];
        @memset(w, .{ .re = 0, .im = 0 });
        const sign: f64 = if (inverse) 1 else -1;
        for (0..n) |k| {
            const ang = chirpAngle(k, n);
            const v = C{ .re = @cos(ang), .im = -sign * @sin(ang) };
            w[k] = v;
            if (k != 0) w[m - k] = v;
        }
        try self.powOfTwo(w, false);
        const spec = try self.arena.dupe(C, w);
        try self.chirps.append(self.arena, .{ .n = n, .inverse = inverse, .spec = spec });
        return spec;
    }

    /// 长度是 2 的幂时的直接变换。布卢斯坦算法内部的变换也走这里（错误集合写明了，两个函数不会互相推断）。
    fn powOfTwo(self: *Fft, z: []C, inverse: bool) error{OutOfMemory}!void {
        var buf: [96]usize = undefined;
        const radices = factorize(z.len, &buf).?;
        const tab = try self.tableFor(z.len);
        try self.ensureWork(z.len);
        self.direct(z, inverse, radices, tab);
    }

    /// 布卢斯坦算法：任意长度化成 2 的幂的循环卷积（乘一次、卷一次、再乘一次）。
    pub fn bluestein(self: *Fft, z: []C, inverse: bool) !void {
        const n = z.len;
        if (n <= 1) return;
        const m = nextPow2(2 * n - 1);
        try self.ensureWork(m);
        const spec = try self.chirpSpec(n, inverse, m);
        const w = self.work[0..m];
        @memset(w, .{ .re = 0, .im = 0 });
        const sign: f64 = if (inverse) 1 else -1;
        for (0..n) |k| {
            w[k] = mul(z[k], @cos(chirpAngle(k, n)), sign * @sin(chirpAngle(k, n)));
        }
        try self.powOfTwo(w, false);
        for (w, spec) |*a, b| {
            const r = a.re * b.re - a.im * b.im;
            a.im = a.re * b.im + a.im * b.re;
            a.re = r;
        }
        try self.powOfTwo(w, true);
        for (0..n) |k| {
            z[k] = mul(w[k], @cos(chirpAngle(k, n)), sign * @sin(chirpAngle(k, n)));
        }
        if (inverse) {
            const f = 1.0 / @as(f64, @floatFromInt(n));
            for (z) |*x| {
                x.re *= f;
                x.im *= f;
            }
        }
    }

    /// 任意长度的复数 FFT，原位；逆变换带 1/n。素因子只有 2、3、5、7 的长度直接做混合基数的库利－图基，
    /// 其余长度（例如 88800 = 2^5·3·5^2·37）用布卢斯坦算法。
    pub fn any(self: *Fft, z: []C, inverse: bool) !void {
        const n = z.len;
        if (n <= 1) return;
        var buf: [96]usize = undefined;
        const radices = factorize(n, &buf) orelse return self.bluestein(z, inverse);
        const tab = try self.tableFor(n);
        try self.ensureWork(n);
        self.direct(z, inverse, radices, tab);
    }
};

/// 立体声信号：左右声道分开存。
const Stereo = struct {
    l: []f64,
    r: []f64,

    fn count(s: Stereo) usize {
        return s.l.len;
    }

    fn zeros(a: Allocator, n: usize) !Stereo {
        const l = try a.alloc(f64, n);
        const r = try a.alloc(f64, n);
        @memset(l, 0);
        @memset(r, 0);
        return .{ .l = l, .r = r };
    }
};

/// 立体声信号上的频域处理。左右两个声道打包成一个复数序列（左为实部、右为虚部），
/// 一次复数变换同时得到两个声道的频谱，各自乘上增益后再打包、反变换。
const Dsp = struct {
    a: Allocator,
    fft: Fft,
    z: []C = &.{},
    h: []C = &.{},

    fn init(a: Allocator) Dsp {
        return .{ .a = a, .fft = Fft.init(a) };
    }

    fn ensure(self: *Dsp, m: usize) !void {
        if (self.z.len < m) {
            self.z = try self.a.alloc(C, m);
            self.h = try self.a.alloc(C, m);
        }
    }

    fn pack(z: []C, x: Stereo, n: usize) void {
        @memset(z, .{ .re = 0, .im = 0 });
        for (0..n) |k| z[k] = .{ .re = x.l[k], .im = x.r[k] };
    }

    /// 两个打包的频谱按左右声道各自相乘，结果仍打包放进 zx。第 k 项要用到第 m-k 项，所以成对地算、
    /// 算完两个再一起写回。
    fn combine(zx: []C, zh: []C) void {
        const m = zx.len;
        const mid = m / 2;
        zx[0] = combineAt(zx, zh, 0);
        var k: usize = 1;
        while (k < mid) : (k += 1) {
            const a = combineAt(zx, zh, k);
            const b = combineAt(zx, zh, m - k);
            zx[k] = a;
            zx[m - k] = b;
        }
        if (m % 2 == 0) zx[mid] = combineAt(zx, zh, mid);
    }

    /// 第 k 项在按声道相乘之后的新值（此时 zx 还没有被改过）。
    fn combineAt(zx: []const C, zh: []const C, k: usize) C {
        const k2 = if (k == 0) 0 else zx.len - k;
        const x0 = zx[k];
        const x1 = zx[k2];
        const h0 = zh[k];
        const h1 = zh[k2];
        // 左声道 = (Z[k] + 共轭(Z[m-k]))/2，右声道 = (Z[k] - 共轭(Z[m-k]))/(2i)。
        const xl = C{ .re = (x0.re + x1.re) / 2, .im = (x0.im - x1.im) / 2 };
        const xr = C{ .re = (x0.im + x1.im) / 2, .im = (x1.re - x0.re) / 2 };
        const hl = C{ .re = (h0.re + h1.re) / 2, .im = (h0.im - h1.im) / 2 };
        const hr = C{ .re = (h0.im + h1.im) / 2, .im = (h1.re - h0.re) / 2 };
        const yl = C{ .re = xl.re * hl.re - xl.im * hl.im, .im = xl.re * hl.im + xl.im * hl.re };
        const yr = C{ .re = xr.re * hr.re - xr.im * hr.im, .im = xr.re * hr.im + xr.im * hr.re };
        return .{ .re = yl.re - yr.im, .im = yl.im + yr.re };
    }

    fn unpack(z: []const C, out: Stereo, n: usize) void {
        for (z[0..n], out.l[0..n], out.r[0..n]) |c, *l, *r| {
            l.* = c.re;
            r.* = c.im;
        }
    }

    /// 频域里的带通（两头按四次方平滑过渡），整段一次做完；lo、hi 为 0 时那一头不截。
    /// 与原来一样是循环滤波：变换的长度就是信号的长度。
    pub fn bandPass(self: *Dsp, x: Stereo, lo: f64, hi: f64) !Stereo {
        const n = x.count();
        const out = try Stereo.zeros(self.a, n);
        if (n == 0) return out;
        try self.ensure(n);
        const z = self.z[0..n];
        pack(z, x, n);
        try self.fft.any(z, false);
        const half = n / 2;
        const nf = @as(f64, @floatFromInt(n));
        for (z, 0..) |*c, k| {
            const fk: usize = if (k <= half) k else n - k;
            const f = @as(f64, @floatFromInt(fk)) * 48000.0 / nf;
            var g: f64 = 1.0;
            if (lo > 0) g /= 1.0 + std.math.pow(f64, lo / @max(f, 1e-3), 4.0);
            if (hi > 0) g /= 1.0 + std.math.pow(f64, f / hi, 4.0);
            c.re *= g;
            c.im *= g;
        }
        try self.fft.any(z, true);
        unpack(z, out, n);
        return out;
    }

    /// 打包、正变换、按声道相乘、反变换，长度都是 m。
    fn convolvePacked(self: *Dsp, x: Stereo, xn: usize, h: Stereo, m: usize) !void {
        try self.ensure(m);
        const zx = self.z[0..m];
        const zh = self.h[0..m];
        pack(zx, x, xn);
        pack(zh, h, h.count());
        try self.fft.any(zx, false);
        try self.fft.any(zh, false);
        combine(zx, zh);
        try self.fft.any(zx, true);
    }

    /// 线性卷积的前 keep 个样本（keep 默认是 x 的长度）。补零到 2 的幂，结果与直接卷积相同。
    pub fn convolve(self: *Dsp, x: Stereo, h: Stereo, keep: usize) !Stereo {
        const take = @min(keep, x.count());
        const out = try Stereo.zeros(self.a, take);
        if (take == 0 or h.count() == 0) return out;
        try self.convolvePacked(x, take, h, nextPow2(take + h.count() - 1));
        unpack(self.z, out, take);
        return out;
    }

    /// 循环卷积，长度是 x 的长度（无缝循环的铺底用）；h 比 x 长时只用前一段。
    pub fn convolveCyclic(self: *Dsp, x: Stereo, h: Stereo) !Stereo {
        const n = x.count();
        const out = try Stereo.zeros(self.a, n);
        if (n == 0 or h.count() == 0) return out;
        const hh = if (h.count() > n) Stereo{ .l = h.l[0..n], .r = h.r[0..n] } else h;
        try self.convolvePacked(x, n, hh, n);
        unpack(self.z, out, n);
        return out;
    }
};

// ───────────────────────────── 小件 ─────────────────────────────

/// 秒换成采样数（整数部分），与 numpy 里 `int(秒 * 48000)` 相同：乘法在双精度里做。
/// 写成函数是为了不让编译期用更高的精度算这个乘积（那样个别值会差一个采样）。
fn frames(seconds: f64) usize {
    return @intFromFloat(seconds * 48000.0);
}

/// Python 的 `int(round(x))`：四舍六入五取偶。
fn roundEven(x: f64) usize {
    const r = @floor(x);
    const frac = x - r;
    if (frac > 0.5) return @intFromFloat(r + 1);
    if (frac < 0.5) return @intFromFloat(r);
    return @intFromFloat(if (@mod(r, 2) == 0) r else r + 1);
}

fn hz(midi: i32) f64 {
    return 440.0 * std.math.pow(f64, 2.0, @as(f64, @floatFromInt(midi - 69)) / 12.0);
}

/// 定种的随机数：均匀与标准正态。
const Rng = struct {
    prng: std.Random.DefaultPrng,

    fn init(seed: u64) Rng {
        return .{ .prng = std.Random.DefaultPrng.init(seed) };
    }

    fn uniform(self: *Rng, lo: f64, hi: f64) f64 {
        return lo + (hi - lo) * self.prng.random().float(f64);
    }

    fn normal(self: *Rng) f64 {
        return self.prng.random().floatNorm(f64);
    }
};

/// 曲名 → 随机数（种子是曲名的 CRC-32，与原来相同）。
fn rngFor(name: []const u8) Rng {
    return Rng.init(std.hash.Crc32.hash(name));
}

/// sin(相位 + 步数 × 增量)：单位向量逐步旋转。
const Osc = struct {
    c: f64,
    s: f64,
    dc: f64,
    ds: f64,

    fn init(phase: f64, inc: f64) Osc {
        return .{ .c = @cos(phase), .s = @sin(phase), .dc = @cos(inc), .ds = @sin(inc) };
    }

    fn next(o: *Osc) f64 {
        const v = o.s;
        const c = o.c * o.dc - o.s * o.ds;
        o.s = o.s * o.dc + o.c * o.ds;
        o.c = c;
        return v;
    }
};

/// exp(-t/τ)，t = 步数/48000：逐样本相乘。
const Decay = struct {
    v: f64 = 1.0,
    r: f64,

    fn init(tau_c: f64) Decay {
        return .{ .r = @exp(-1.0 / (48000.0 * tau_c)) };
    }

    fn next(d: *Decay) f64 {
        const v = d.v;
        d.v *= d.r;
        return v;
    }
};

// ───────────────────────────── 乐器 ─────────────────────────────

/// 升余弦起音、指数般的收尾；sustain_until 之后开始收（秒，默认到末尾前 release 秒）。
fn envelope(a: Allocator, n: usize, attack: f64, release: f64, sustain_until: ?f64) ![]f64 {
    const env = try a.alloc(f64, n);
    const total = @as(f64, @floatFromInt(n)) / 48000.0;
    const rel_start = if (sustain_until) |s| s else total - release;
    for (env, 0..) |*e, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        var v: f64 = 1.0;
        if (attack > 0) {
            const p = std.math.clamp(t / attack, 0.0, 1.0);
            v *= 0.5 - 0.5 * @cos(std.math.pi * p);
        }
        if (release > 0) {
            const p = std.math.clamp((t - rel_start) / release, 0.0, 1.0);
            const u = 1.0 - p;
            v *= u * u;
        }
        e.* = v;
    }
    return env;
}

/// 等功率声像：pan 0 左、0.5 中、1 右。
fn panGains(pan: f64) [2]f64 {
    return .{ @cos(pan * std.math.pi / 2.0), @sin(pan * std.math.pi / 2.0) };
}

/// 铺垫音：三个略微失谐的谐波合成音（谐波按 1/k^1.15 与指数递减），分在左中右，带很慢的起伏。
fn padNote(a: Allocator, rng: *Rng, midi: i32, dur: f64, amp: f64, attack: f64, release: f64, bright: f64, detune: f64) !Stereo {
    const n = frames(dur + release);
    const out = try Stereo.zeros(a, n);
    const f0 = hz(midi);
    const cents = [3]f64{ -detune, 0.0, detune };
    const pans = [3]f64{ 0.15, 0.5, 0.85 };
    for (cents, pans) |c, pan| {
        const f = f0 * std.math.pow(f64, 2.0, c / 1200.0);
        const g = panGains(pan);
        var k: usize = 1;
        while (k <= 14 and @as(f64, @floatFromInt(k)) * f < 9000.0) : (k += 1) {
            const kf = @as(f64, @floatFromInt(k));
            const w = std.math.pow(f64, kf, -1.15) * @exp(-@as(f64, @floatFromInt(k - 1)) / bright);
            var osc = Osc.init(rng.uniform(0, tau), tau * f * kf / 48000.0);
            for (out.l, out.r) |*l, *r| {
                const v = w * osc.next();
                l.* += v * g[0];
                r.* += v * g[1];
            }
        }
    }
    const lfo_rate = rng.uniform(0.12, 0.22);
    var lfo = Osc.init(rng.uniform(0, tau), tau * lfo_rate / 48000.0);
    const env = try envelope(a, n, attack, release, dur);
    const g = amp / 3.0;
    for (out.l, out.r, env) |*l, *r, e| {
        const m = e * (1.0 + 0.06 * lfo.next()) * g;
        l.* *= m;
        r.* *= m;
    }
    return out;
}

/// 电钢琴似的音（调频合成：调制深度随时间减小，另有一点钟声泛音）。
fn epNote(a: Allocator, midi: i32, dur: f64, amp: f64, decay: f64, pan: f64, index: f64) !Stereo {
    const n = frames(dur);
    const out = try Stereo.zeros(a, n);
    const f = hz(midi);
    var idx_decay = Decay.init(0.3);
    var bell_decay = Decay.init(0.15);
    var env_decay = Decay.init(decay);
    var inner = Osc.init(0, tau * f / 48000.0);
    const env = try envelope(a, n, 0, @min(0.3, dur / 3.0), null);
    const g = panGains(pan);
    for (out.l, out.r, env, 0..) |*l, *r, e, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        const phase = tau * f * t;
        const idx = index * idx_decay.next() + 0.25;
        var sig = @sin(phase + idx * inner.next());
        sig += 0.12 * bell_decay.next() * @sin(4.0 * phase + 0.6 * @sin(7.0 * phase));
        const v = sig * @min(t / 0.004, 1.0) * env_decay.next() * amp * e;
        l.* = v * g[0];
        r.* = v * g[1];
    }
    return out;
}

fn bassNote(a: Allocator, midi: i32, dur: f64, amp: f64, attack: f64, release: f64) !Stereo {
    const n = frames(dur + release);
    const out = try Stereo.zeros(a, n);
    const f = hz(midi);
    var o1 = Osc.init(0, tau * f / 48000.0);
    var o2 = Osc.init(0.3, tau * 2.0 * f / 48000.0);
    var o3 = Osc.init(0.7, tau * 3.0 * f / 48000.0);
    const env = try envelope(a, n, attack, release, dur);
    const g = panGains(0.5);
    for (out.l, out.r, env) |*l, *r, e| {
        const v = (o1.next() + 0.3 * o2.next() + 0.08 * o3.next()) * e * amp;
        l.* = v * g[0];
        r.* = v * g[1];
    }
    return out;
}

/// 短促上扬：频率按指数滑升的柔和谐波音，加一层滤过的噪声，越来越响，到头收住。
fn riser(a: Allocator, dsp: *Dsp, rng: *Rng, dur: f64, f0: f64, f1: f64, amp: f64) !Stereo {
    const n = frames(dur);
    const tone = try Stereo.zeros(a, n);
    var phase: f64 = 0;
    for (tone.l, 0..) |*l, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        const freq = f0 * std.math.pow(f64, f1 / f0, t / dur);
        phase += tau * freq / 48000.0;
        l.* = @sin(phase) + 0.35 * @sin(2.0 * phase + 0.4) + 0.12 * @sin(3.0 * phase + 1.1);
    }
    @memcpy(tone.r, tone.l);
    var noise = try Stereo.zeros(a, n);
    for (0..n) |i| {
        noise.l[i] = rng.normal();
        noise.r[i] = rng.normal();
    }
    noise = try dsp.bandPass(noise, 1500, 7000);
    var peak: f64 = 0;
    for (noise.l, noise.r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
    const inv = 1.0 / (peak + 1e-9);
    const g = panGains(0.5);
    const out = try Stereo.zeros(a, n);
    for (out.l, out.r, 0..) |*l, *r, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        const grow = std.math.pow(f64, t / dur, 2.2);
        const cut = std.math.clamp((dur - t) / 0.04, 0.0, 1.0);
        const e = grow * cut * amp;
        l.* = (tone.l[i] * 0.6 * g[0] + noise.l[i] * inv * 0.25) * e;
        r.* = (tone.r[i] * 0.6 * g[1] + noise.r[i] * inv * 0.25) * e;
    }
    return out;
}

/// 卷积混响：左右各一段按指数衰减、高频衰减更快的噪声。circular 时按环形卷积（循环的铺底用）；
/// 否则是线性卷积，只算前 keep 个样本（调用方之后只留这一段；混响是因果的，结果与算完再截相同）。
fn reverb(a: Allocator, dsp: *Dsp, rng: *Rng, x: Stereo, seconds: f64, wet: f64, circular: bool, keep: usize) !Stereo {
    const n_ir = frames(seconds);
    const ir = try Stereo.zeros(a, n_ir);
    for (0..n_ir) |i| {
        const e = @exp(-6.9 * @as(f64, @floatFromInt(i)) / 48000.0 / seconds);
        ir.l[i] = rng.normal() * e;
        ir.r[i] = rng.normal() * e;
    }
    const h = try dsp.bandPass(ir, 150, 6000);
    // 前 15 毫秒留空（预延迟）。
    const pre = @min(frames(0.015), h.count());
    @memset(h.l[0..pre], 0);
    @memset(h.r[0..pre], 0);
    var e_l: f64 = 0;
    var e_r: f64 = 0;
    for (h.l, h.r) |l, r| {
        e_l += l * l;
        e_r += r * r;
    }
    const g_l = 1.0 / (@sqrt(e_l) + 1e-12);
    const g_r = 1.0 / (@sqrt(e_r) + 1e-12);
    for (h.l, h.r) |*l, *r| {
        l.* *= g_l;
        r.* *= g_r;
    }
    const take = if (circular) x.count() else @min(x.count(), keep);
    const y = if (circular) try dsp.convolveCyclic(x, h) else try dsp.convolve(x, h, take);
    const out = try Stereo.zeros(a, take);
    for (out.l, out.r, 0..) |*l, *r, i| {
        l.* = x.l[i] + wet * y.l[i];
        r.* = x.r[i] + wet * y.r[i];
    }
    return out;
}

// ───────────────────────────── 缓冲与收尾 ─────────────────────────────

/// 按秒放音符的立体声缓冲；loop 时超出末尾的部分绕回开头（无缝循环）。
const Buffer = struct {
    n: usize,
    loop: bool,
    x: Stereo,

    fn init(a: Allocator, seconds: f64, loop: bool) !Buffer {
        const n = roundEven(seconds * 48000.0);
        const total = n + (if (loop) 0 else frames(10.0));
        return .{ .n = n, .loop = loop, .x = try Stereo.zeros(a, total) };
    }

    fn add(self: *Buffer, sig: Stereo, at: f64) void {
        var i = roundEven(at * 48000.0);
        const total = self.x.count();
        if (self.loop) {
            i %= self.n;
            var off: usize = 0;
            while (off < sig.count()) {
                const k = @min(sig.count() - off, self.n - i);
                for (0..k) |j| {
                    self.x.l[i + j] += sig.l[off + j];
                    self.x.r[i + j] += sig.r[off + j];
                }
                off += k;
                i = 0;
            }
        } else {
            if (i >= total) return;
            const k = @min(sig.count(), total - i);
            for (0..k) |j| {
                self.x.l[i + j] += sig.l[j];
                self.x.r[i + j] += sig.r[j];
            }
        }
    }

    fn take(self: *const Buffer) Stereo {
        if (!self.loop) return self.x;
        return .{ .l = self.x.l[0..self.n], .r = self.x.r[0..self.n] };
    }
};

/// 去掉直流与次声、淡入淡出、归一到 peak_db（相对满刻度）；trim 时去掉末尾几乎无声的部分。
fn finish(dsp: *Dsp, x_in: Stereo, peak_db: f64, fade_in: f64, fade_out: f64, trim: bool) !Stereo {
    var x = try dsp.bandPass(x_in, 30, 0);
    if (trim) {
        var peak: f64 = 0;
        for (x.l, x.r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
        var last: ?usize = null;
        const thr = std.math.pow(f64, 10.0, -70.0 / 20.0) * peak;
        for (0..x.count()) |i| {
            if (@max(@abs(x.l[i]), @abs(x.r[i])) > thr) last = i;
        }
        if (last) |e| x = .{ .l = x.l[0 .. e + 1], .r = x.r[0 .. e + 1] };
    }
    const n = x.count();
    if (fade_in > 0) {
        const k = @min(n, frames(fade_in));
        for (0..k) |i| {
            const g = 0.5 - 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(k)));
            x.l[i] *= g;
            x.r[i] *= g;
        }
    }
    if (fade_out > 0) {
        const k = @min(n, frames(fade_out));
        const start = n - k;
        for (0..k) |i| {
            const g = 0.5 + 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(k)));
            x.l[start + i] *= g;
            x.r[start + i] *= g;
        }
    }
    var peak: f64 = 0;
    for (x.l, x.r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
    const g = std.math.pow(f64, 10.0, peak_db / 20.0) / (peak + 1e-12);
    for (x.l, x.r) |*l, *r| {
        l.* *= g;
        r.* *= g;
    }
    return x;
}

// ───────────────────────────── 曲子 ─────────────────────────────
// 和弦按 D 大调写（MIDI 音高），别的调整体移调。

const Chord = struct { name: []const u8, notes: [4]i32, bass: i32 };

const chords = [_]Chord{
    .{ .name = "I", .notes = .{ 57, 62, 64, 66 }, .bass = 38 }, // D（加九）：A3 D4 E4 F#4
    .{ .name = "vi", .notes = .{ 59, 62, 66, 69 }, .bass = 35 }, // Bm7
    .{ .name = "IV", .notes = .{ 55, 59, 62, 66 }, .bass = 43 }, // Gmaj7
    .{ .name = "V", .notes = .{ 57, 62, 64, 67 }, .bass = 45 }, // A7sus4
    .{ .name = "Vs2", .notes = .{ 57, 59, 64, 69 }, .bass = 45 }, // A（挂二）
    .{ .name = "Iend", .notes = .{ 57, 62, 66, 69 }, .bass = 38 }, // D
};

fn chord(name: []const u8) Chord {
    for (chords) |c| if (std.mem.eql(u8, c.name, name)) return c;
    unreachable;
}

/// (调，移调，片头曲、转场音效、铺底、片尾曲的标题)
const Variant = struct { key: []const u8, shift: i32, theme: []const u8, sting: []const u8, bed: []const u8, outro: []const u8 };

const variants = [_]Variant{
    .{ .key = "d", .shift = 0, .theme = "晨光", .sting = "翻页", .bed = "静水", .outro = "归途" },
    .{ .key = "f", .shift = 3, .theme = "远帆", .sting = "启程", .bed = "长河", .outro = "晚钟" },
    .{ .key = "e", .shift = 2, .theme = "清晨", .sting = "掠影", .bed = "微风", .outro = "余晖" },
};

/// 片头曲（约 9 秒，最后 1.5 秒淡出）：和弦铺垫慢起，上扬的短旋律，很轻的拨弦律动，收在主和弦上。
fn theme(a: Allocator, dsp: *Dsp, rng: *Rng, shift: i32) !Stereo {
    const beat: f64 = 0.5;
    var buf = try Buffer.init(a, 8.0, false);
    const Step = struct { c: []const u8, b: i32 };
    const prog = [_]Step{ .{ .c = "I", .b = 0 }, .{ .c = "vi", .b = 4 }, .{ .c = "IV", .b = 8 }, .{ .c = "V", .b = 12 }, .{ .c = "Iend", .b = 14 } };
    for (prog, 0..) |p, i| {
        const b: f64 = @floatFromInt(p.b);
        const end: f64 = if (i + 1 < prog.len) @floatFromInt(prog[i + 1].b) else 18.0;
        const dur = (end - b) * beat;
        const last = std.mem.eql(u8, p.c, "Iend");
        const c = chord(p.c);
        for (c.notes) |m| {
            const atk: f64 = if (p.b == 0) 1.4 else 0.35;
            const rel: f64 = if (last) 1.6 else 0.6;
            buf.add(try padNote(a, rng, m + shift, dur + 0.25, 0.16, atk, rel, 7.0, 7.0), b * beat);
        }
        const atk: f64 = if (p.b == 0) 0.6 else 0.06;
        buf.add(try bassNote(a, c.bass + shift, dur, 0.12, atk, 0.6), b * beat);
    }
    // 拨弦律动：八分音符的分解和弦，渐强进来，最后一小节变稀。
    var step: usize = 4;
    while (step < 28) : (step += 1) {
        const b = @as(f64, @floatFromInt(step)) * 0.5;
        var cur = prog[0].c;
        for (prog) |p| {
            if (@as(f64, @floatFromInt(p.b)) <= b) cur = p.c;
        }
        const c = chord(cur);
        const notes = [5]i32{ c.notes[0], c.notes[1], c.notes[2], c.notes[3], c.notes[1] + 12 };
        const order = [6]usize{ 0, 2, 1, 3, 4, 2 };
        const m = notes[order[step % 6]] + 12;
        const sf: f64 = @floatFromInt(step);
        const tail: f64 = if (step >= 24) 0.6 else 1.0;
        const vel = 0.05 * @min(1.0, (sf - 3.0) / 6.0) * tail;
        if (step >= 24 and step % 2 == 1) continue;
        const pan = 0.3 + 0.4 * (@as(f64, @floatFromInt(step % 4)) / 3.0);
        buf.add(try epNote(a, m + shift, 0.45, vel, 0.18, pan, 0.9), b * beat);
    }
    // 旋律：上扬的短句，最后一个音落在主和弦的三音上。
    const motif = [_][3]f64{ .{ 2, 66, 1.2 }, .{ 3, 69, 1.0 }, .{ 4, 71, 2.0 }, .{ 6, 69, 1.0 }, .{ 7, 66, 1.0 }, .{ 8, 67, 1.6 }, .{ 10, 66, 1.0 }, .{ 11, 64, 1.0 }, .{ 12, 64, 2.0 }, .{ 14, 66, 4.0 } };
    for (motif) |nt| {
        const m: i32 = @intFromFloat(nt[1]);
        buf.add(try epNote(a, m + shift + 12, nt[2] * beat + 1.0, 0.11, 1.1, 0.55, 1.6), nt[0] * beat);
    }
    const x = try reverb(a, dsp, rng, buf.take(), 2.4, 0.3, false, frames(9.0));
    return finish(dsp, x, -3.0, 0.05, 1.5, false);
}

/// 转场音效（约 1.8 秒）：0.7 秒的上扬过渡音，落在一个轻的和弦与两个钟声似的音上。
fn sting(a: Allocator, dsp: *Dsp, rng: *Rng, shift: i32) !Stereo {
    var buf = try Buffer.init(a, 1.0, false);
    const land: f64 = 0.7;
    buf.add(try riser(a, dsp, rng, land, hz(57 + shift), hz(81 + shift), 0.22), 0.0);
    const bells = [3]i32{ 69, 74, 78 };
    for (bells, 0..) |m, i| {
        const fi: f64 = @floatFromInt(i);
        buf.add(try epNote(a, m + shift, 0.4, 0.05 + 0.02 * fi, 0.15, 0.35 + 0.15 * fi, 0.8), 0.25 + 0.15 * fi);
    }
    for (chord("Iend").notes) |m| {
        buf.add(try padNote(a, rng, m + shift, 0.25, 0.2, 0.03, 0.8, 3.0, 7.0), land);
    }
    buf.add(try epNote(a, 78 + shift, 1.1, 0.16, 0.5, 0.4, 1.6), land);
    buf.add(try epNote(a, 81 + shift, 1.1, 0.11, 0.5, 0.6, 1.6), land + 0.02);
    buf.add(try bassNote(a, 38 + shift, 0.2, 0.12, 0.01, 0.7), land);
    const x = try reverb(a, dsp, rng, buf.take(), 1.4, 0.25, false, frames(1.85));
    return finish(dsp, x, -3.0, 0.005, 0.35, false);
}

/// 铺底（可以无缝循环）：四个和弦各 8 秒的铺垫，偶尔一个很轻的电钢琴音，音符与混响都按环形处理。
fn bed(a: Allocator, dsp: *Dsp, rng: *Rng, shift: i32, seconds: f64) !Stereo {
    const bar: f64 = 8.0;
    const bars = @max(2, roundEven(@max(0, seconds) / bar));
    var buf = try Buffer.init(a, @as(f64, @floatFromInt(bars)) * bar, true);
    const prog = [_][]const u8{ "I", "vi", "IV", "Vs2" };
    for (0..bars) |i| {
        const c = chord(prog[i % 4]);
        const t0 = @as(f64, @floatFromInt(i)) * bar;
        for (c.notes) |m| buf.add(try padNote(a, rng, m + shift, bar + 0.5, 0.12, 2.5, 3.0, 4.5, 5.0), t0);
        buf.add(try bassNote(a, c.bass + 12 + shift, bar, 0.08, 2.0, 2.5), t0);
        const offs = [2]f64{ 2.0, 6.0 };
        for (offs, 0..) |off, j| {
            const m = c.notes[(i + j) % 4] + 12;
            const pan = 0.3 + 0.4 * @as(f64, @floatFromInt(j));
            buf.add(try epNote(a, m + shift, 3.0, 0.035, 1.6, pan, 1.6), t0 + off);
        }
    }
    var x = try reverb(a, dsp, rng, buf.take(), 3.0, 0.35, true, 0);
    x = try dsp.bandPass(x, 30, 0);
    var peak: f64 = 0;
    for (x.l, x.r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
    const g = std.math.pow(f64, 10.0, -3.0 / 20.0) / (peak + 1e-12);
    for (x.l, x.r) |*l, *r| {
        l.* *= g;
        r.* *= g;
    }
    return x;
}

/// 片尾曲（约 12 秒）：放慢的和弦进行，旋律下行，回到主和弦，慢慢收。
fn outro(a: Allocator, dsp: *Dsp, rng: *Rng, shift: i32) !Stereo {
    var buf = try Buffer.init(a, 12.0, false);
    const Step = struct { c: []const u8, t0: f64, d: f64 };
    const prog = [_]Step{ .{ .c = "IV", .t0 = 0.0, .d = 2.0 }, .{ .c = "V", .t0 = 2.0, .d = 2.0 }, .{ .c = "vi", .t0 = 4.0, .d = 2.0 }, .{ .c = "IV", .t0 = 6.0, .d = 2.0 }, .{ .c = "Iend", .t0 = 8.0, .d = 4.0 } };
    for (prog) |p| {
        const last = std.mem.eql(u8, p.c, "Iend");
        const c = chord(p.c);
        for (c.notes) |m| {
            const atk: f64 = if (p.t0 == 0) 1.2 else 0.5;
            const rel: f64 = if (last) 3.5 else 0.8;
            buf.add(try padNote(a, rng, m + shift, p.d + 0.3, 0.15, atk, rel, 7.0, 7.0), p.t0);
        }
        const atk: f64 = if (p.t0 == 0) 0.5 else 0.1;
        const rel: f64 = if (last) 2.5 else 0.4;
        buf.add(try bassNote(a, c.bass + shift, p.d, 0.12, atk, rel), p.t0);
    }
    const motif = [_][3]f64{ .{ 0.5, 74, 1.5 }, .{ 2.0, 73, 1.0 }, .{ 3.0, 71, 1.0 }, .{ 4.0, 69, 1.5 }, .{ 5.5, 66, 0.5 }, .{ 6.0, 67, 2.0 }, .{ 8.0, 66, 4.0 } };
    for (motif) |nt| {
        const m: i32 = @intFromFloat(nt[1]);
        buf.add(try epNote(a, m + shift + 12, nt[2] + 1.2, 0.1, 1.4, 0.55, 1.6), nt[0]);
    }
    const plucks = [4]i32{ 62, 66, 69, 74 };
    const times = [4]f64{ 8.0, 8.5, 9.0, 9.75 };
    for (plucks, times, 0..) |m, t0, i| {
        const pan = 0.3 + 0.13 * @as(f64, @floatFromInt(i));
        buf.add(try epNote(a, m + 12 + shift, 2.5, 0.04, 1.0, pan, 0.8), t0);
    }
    const x = try reverb(a, dsp, rng, buf.take(), 2.8, 0.32, false, frames(13.0));
    return finish(dsp, x, -3.0, 0.3, 3.0, false);
}

// ───────────────────────────── 文件、响度与命令 ─────────────────────────────

/// 写 48 kHz 立体声 16 位的 WAV（带三角分布的抖动，±1 个最低位），先写临时文件再改名。
fn writeWav(io: Io, a: Allocator, path: []const u8, x: Stereo, rng: *Rng) !void {
    const n = x.count();
    const bytes = try a.alloc(u8, 44 + n * 4);
    var w: std.Io.Writer = .fixed(bytes[0..44]);
    try wav.writeHeader(&w, SR, 2, @intCast(n * 4));
    var pos: usize = 44;
    for (0..n) |i| {
        for ([2]f64{ x.l[i], x.r[i] }) |v| {
            const r1 = rng.prng.random().float(f64);
            const r2 = rng.prng.random().float(f64);
            const dither = (r1 - r2) / 32768.0;
            const pcm: i32 = @intFromFloat(@round(std.math.clamp((v + dither) * 32767.0, -32768.0, 32767.0)));
            std.mem.writeInt(i16, bytes[pos..][0..2], @intCast(pcm), .little);
            pos += 2;
        }
    }
    try sys.writeAtomic(io, a, path, bytes);
}

/// 在 PATH 里找 ffmpeg（与 shutil.which 相同）。
fn findFfmpeg(io: Io, ctx: *const Ctx) ?[]const u8 {
    const path = ctx.env("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.allocPrint(ctx.arena, "{s}/ffmpeg", .{dir}) catch return null;
        Io.Dir.cwd().access(io, full, .{ .execute = true }) catch continue;
        return full;
    }
    return null;
}

/// 一段数字（可带负号与小数点）的结尾位置；不是数字时为 null。
pub fn scanNumber(text: []const u8, pos: usize) ?usize {
    var p = pos;
    if (p < text.len and (text[p] == '-' or text[p] == '+')) p += 1;
    const digits_start = p;
    while (p < text.len and std.ascii.isDigit(text[p])) p += 1;
    if (p < text.len and text[p] == '.') {
        p += 1;
        while (p < text.len and std.ascii.isDigit(text[p])) p += 1;
    }
    return if (p > digits_start) p else null;
}

/// ebur128 的总结里取整体响度（`I:` 一行）的数字，与原来的正则 `Summary:.*?I:\s*(-?[\d.]+) LUFS` 相同。
pub fn lufsText(text: []const u8) ?[]const u8 {
    var i = std.mem.indexOf(u8, text, "Summary:") orelse return null;
    while (std.mem.indexOfPos(u8, text, i, "I:")) |p| {
        var q = p + 2;
        while (q < text.len and (text[q] == ' ' or text[q] == '\t')) q += 1;
        if (scanNumber(text, q)) |e| {
            if (std.mem.startsWith(u8, text[e..], " LUFS")) return text[q..e];
        }
        i = p + 2;
    }
    return null;
}

/// 整体响度（LUFS）；量不出时为 null。
pub fn parseLufs(text: []const u8) ?f64 {
    const t = lufsText(text) orelse return null;
    return std.fmt.parseFloat(f64, t) catch null;
}

/// 像标准输出那样跑 ffmpeg 量整首的响度（LUFS）；量不出时为 null。
fn measureLufs(io: Io, a: Allocator, ffmpeg: []const u8, path: []const u8) ?f64 {
    const r = sys.run(a, io, &.{ ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-i", path, "-af", "ebur128=framelog=verbose", "-f", "null", "-" }, .{ .timeout_s = 600 });
    return parseLufs(r.stderr);
}

/// 浮点数写成 JSON 数字：与 Python 的写法相同，整数值的数带 “.0”。
fn jsonNumber(a: Allocator, v: f64) []const u8 {
    const s = std.fmt.allocPrint(a, "{d}", .{v}) catch "0";
    if (std.mem.indexOfAny(u8, s, ".e") == null) return std.fmt.allocPrint(a, "{s}.0", .{s}) catch s;
    return s;
}

const Track = struct {
    file: []const u8,
    use: []const u8,
    title: []const u8,
    seconds: f64,
    lufs: ?f64 = null,
};

/// music.json：与 Python `json.dump(…, ensure_ascii=False, indent=2)` 的排版相同。
fn writeLibrary(io: Io, a: Allocator, out: []const u8, tracks: []const Track) !void {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    // 逐项手写是为了与 Python 的排版逐字相同；字符串仍按 JSON 的规则转义。
    const str = struct {
        fn put(writer: *std.Io.Writer, s: []const u8) !void {
            try json.Stringify.encodeJsonString(s, .{}, writer);
        }
    }.put;
    try w.writeAll("{\n  \"note\": ");
    try str(w, "真真 " ++ source_text ++ " 合成的示例曲库：" ++ note_text);
    try w.writeAll(",\n  \"tracks\": [");
    for (tracks, 0..) |t, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try w.writeAll("    {\n      \"file\": ");
        try str(w, t.file);
        try w.writeAll(",\n      \"use\": ");
        try str(w, t.use);
        try w.writeAll(",\n      \"title\": ");
        try str(w, t.title);
        try w.writeAll(",\n      \"author\": ");
        try str(w, author);
        try w.writeAll(",\n      \"license\": ");
        try str(w, license);
        try w.writeAll(",\n      \"source\": ");
        try str(w, source_text);
        try w.writeAll(",\n      \"note\": ");
        try str(w, note_text);
        try w.writeAll(",\n      \"seconds\": ");
        try w.writeAll(jsonNumber(a, t.seconds));
        if (t.lufs) |v| {
            try w.writeAll(",\n      \"lufs\": ");
            try w.writeAll(jsonNumber(a, v));
        }
        try w.writeAll("\n    }");
    }
    try w.writeAll(if (tracks.len > 0) "\n  ]\n}\n" else "]\n}\n");
    try sys.writeAtomic(io, a, try std.fs.path.join(a, &.{ out, "music.json" }), aw.written());
}

const Options = struct {
    out: ?[]const u8 = null,
    variants: i64 = 2,
    bed_seconds: f64 = 64.0,
    measure: bool = true,
};

fn usage() void {
    std.debug.print(
        \\用法：zzdev make-music [--out 目录] [--variants 2] [--bed-seconds 64] [--no-measure]
        \\
        \\合成示例曲库（片头曲、转场音效、铺底、片尾曲），连同 music.json 放进音乐库目录。
        \\  --out 目录         音乐库目录（默认 $ZZ_HOME/music）
        \\  --variants 几首    每种用途几首（1～3，选曲按日期轮换），默认 2
        \\  --bed-seconds 秒   铺底的长度（秒，取 8 的倍数），默认 64
        \\  --no-measure       不量响度（由 zz 混音前自己量）
        \\
    , .{});
}

/// 取选项的值：`--名字 值` 或 `--名字=值`。没给值时打印用法并返回 null。
fn optionValue(args: []const []const u8, i: *usize, name: []const u8, given: []const u8) ?[]const u8 {
    if (given.len > name.len + 1 and std.mem.startsWith(u8, given, name) and given[name.len] == '=') return given[name.len + 1 ..];
    if (i.* + 1 >= args.len) {
        std.debug.print("{s} 后面要跟一个值\n\n", .{name});
        usage();
        return null;
    }
    i.* += 1;
    return args[i.*];
}

/// 读 `--out`、`--variants`、`--bed-seconds`、`--no-measure`、`--help`；用法错误返回 2。
fn parseOptions(args: []const []const u8, opts: *Options) u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-measure")) {
            opts.measure = false;
        } else if (std.mem.eql(u8, arg, "--out")) {
            opts.out = optionValue(args, &i, "--out", arg) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--variants")) {
            const v = optionValue(args, &i, "--variants", arg) orelse return 2;
            opts.variants = std.fmt.parseInt(i64, v, 10) catch {
                std.debug.print("--variants 应当是整数，实际是“{s}”\n\n", .{v});
                usage();
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--bed-seconds")) {
            const v = optionValue(args, &i, "--bed-seconds", arg) orelse return 2;
            opts.bed_seconds = std.fmt.parseFloat(f64, v) catch {
                std.debug.print("--bed-seconds 应当是数字，实际是“{s}”\n\n", .{v});
                usage();
                return 2;
            };
            if (!std.math.isFinite(opts.bed_seconds)) {
                std.debug.print("--bed-seconds 应当是有限的秒数\n\n", .{});
                return 2;
            }
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            usage();
            return 255;
        } else {
            std.debug.print("不认识的参数：{s}\n\n", .{arg});
            usage();
            return 2;
        }
    }
    return 0;
}

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    const io = ctx.io;
    var opts = Options{};
    const parsed = parseOptions(ctx.args, &opts);
    if (parsed == 255) return 0;
    if (parsed != 0) return parsed;
    const out = opts.out orelse if (ctx.env("ZZ_HOME")) |home|
        try std.fmt.allocPrint(a, "{s}/music", .{home})
    else {
        std.debug.print("没有 $ZZ_HOME：用 --out 指定音乐库目录\n", .{});
        return 1;
    };
    try sys.mkdirp(io, out);
    var dsp = Dsp.init(a);
    const ffmpeg: ?[]const u8 = if (opts.measure) findFfmpeg(io, ctx) else null;

    const count: usize = @intCast(std.math.clamp(opts.variants, 1, @as(i64, @intCast(variants.len))));
    const uses = [_][]const u8{ "theme", "sting", "bed", "outro" };
    var tracks: std.ArrayList(Track) = .empty;
    for (variants[0..count]) |v| {
        for (uses) |use| {
            const name = try std.fmt.allocPrint(a, "{s}-{s}", .{ use, v.key });
            const title = if (std.mem.eql(u8, use, "theme")) v.theme else if (std.mem.eql(u8, use, "sting")) v.sting else if (std.mem.eql(u8, use, "bed")) v.bed else v.outro;
            var rng = rngFor(name);
            const t0 = sys.now();
            const x = if (std.mem.eql(u8, use, "theme"))
                try theme(a, &dsp, &rng, v.shift)
            else if (std.mem.eql(u8, use, "sting"))
                try sting(a, &dsp, &rng, v.shift)
            else if (std.mem.eql(u8, use, "bed"))
                try bed(a, &dsp, &rng, v.shift, opts.bed_seconds)
            else
                try outro(a, &dsp, &rng, v.shift);
            const path = try std.fs.path.join(a, &.{ out, try std.fmt.allocPrint(a, "{s}.wav", .{name}) });
            var dither = rngFor(try std.fmt.allocPrint(a, "{s}-dither", .{name}));
            try writeWav(io, a, path, x, &dither);
            const seconds = @round(@as(f64, @floatFromInt(x.count())) / 48000.0 * 1000.0) / 1000.0;
            var t = Track{ .file = try std.fmt.allocPrint(a, "{s}.wav", .{name}), .use = use, .title = title, .seconds = seconds };
            if (ffmpeg) |ff| {
                if (measureLufs(io, a, ff, path)) |lufs| t.lufs = lufs;
            }
            try tracks.append(a, t);
            const elapsed = sys.now() - t0;
            if (t.lufs) |lufs| {
                std.debug.print("{s}：{s}（{s}），{d:.1} 秒，{s} LUFS，用时 {d:.1} 秒\n", .{ path, title, use, seconds, jsonNumber(a, lufs), elapsed });
            } else {
                std.debug.print("{s}：{s}（{s}），{d:.1} 秒，用时 {d:.1} 秒\n", .{ path, title, use, seconds, elapsed });
            }
        }
    }
    try writeLibrary(io, a, out, tracks.items);
    std.debug.print("音乐库：{s}（{d} 首）\n", .{ out, tracks.items.len });
    return 0;
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

/// 直接按定义算的离散傅里叶变换（测试用）。
fn naiveDft(z: []C, inverse: bool) !void {
    const n = z.len;
    const out = try testing.allocator.alloc(C, n);
    defer testing.allocator.free(out);
    const sign: f64 = if (inverse) 1 else -1;
    for (0..n) |k| {
        var acc = C{ .re = 0, .im = 0 };
        for (0..n) |j| {
            const ang = sign * tau * @as(f64, @floatFromInt(k * j % n)) / @as(f64, @floatFromInt(n));
            acc.re += z[j].re * @cos(ang) - z[j].im * @sin(ang);
            acc.im += z[j].re * @sin(ang) + z[j].im * @cos(ang);
        }
        if (inverse) {
            acc.re /= @floatFromInt(n);
            acc.im /= @floatFromInt(n);
        }
        out[k] = acc;
    }
    @memcpy(z, out);
}

test "FFT 与按定义算的一致，往返不变" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f = Fft.init(a);
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    // 2、3、5、7 的各种组合，以及带别的素因子、要走布卢斯坦算法的长度。
    const sizes = [_]usize{ 2, 3, 4, 5, 6, 7, 8, 9, 12, 15, 16, 17, 21, 25, 27, 32, 35, 45, 49, 64, 75, 100, 105, 128, 240, 257, 375, 625, 1000, 1024, 1025, 2048, 3072, 33600 };
    var fbuf: [96]usize = undefined;
    for (sizes) |n| {
        const z = try a.alloc(C, n);
        const y = try a.alloc(C, n);
        const orig = try a.alloc(C, n);
        for (z, y, orig) |*p, *q, *o| {
            p.* = .{ .re = rnd.float(f64) - 0.5, .im = rnd.float(f64) - 0.5 };
            q.* = p.*;
            o.* = p.*;
        }
        try f.any(z, false);
        if (n <= 1024) {
            try naiveDft(y, false);
            const tol = 1e-9 * @as(f64, @floatFromInt(@max(1, n / 16)));
            for (z, y) |p, q| {
                try testing.expectApproxEqAbs(q.re, p.re, tol);
                try testing.expectApproxEqAbs(q.im, p.im, tol);
            }
        }
        // 大的长度：混合基数的结果与布卢斯坦算法（另一套做法）一致。
        if (n >= 3072 and Fft.factorize(n, &fbuf) != null) {
            try f.bluestein(y, false);
            for (z, y) |p, q| {
                try testing.expectApproxEqAbs(q.re, p.re, 1e-9);
                try testing.expectApproxEqAbs(q.im, p.im, 1e-9);
            }
        }
        try f.any(z, true);
        for (z, orig) |p, o| {
            try testing.expectApproxEqAbs(o.re, p.re, 1e-9);
            try testing.expectApproxEqAbs(o.im, p.im, 1e-9);
        }
    }
}

test "秒换成采样数与 numpy 相同" {
    try testing.expectEqual(@as(usize, 115200), frames(2.4));
    try testing.expectEqual(@as(usize, 720), frames(0.015));
    try testing.expectEqual(@as(usize, 110399), frames(2.3));
    try testing.expectEqual(@as(usize, 184800), frames(3.85));
    try testing.expectEqual(@as(usize, 432000), frames(9.0));
    try testing.expectEqual(@as(usize, 4), roundEven(3.5));
    try testing.expectEqual(@as(usize, 6), roundEven(6.5));
    try testing.expectEqual(@as(usize, 7), roundEven(6.75));
}

test "响度的文本" {
    const text =
        \\    Summary:
        \\
        \\      Integrated loudness:
        \\        I:         -18.0 LUFS
        \\        Threshold: -28.5 LUFS
        \\
        \\      Loudness range:
        \\        LRA:         4.2 LU
    ;
    try testing.expectApproxEqAbs(@as(f64, -18.0), parseLufs(text).?, 1e-12);
    try testing.expectEqual(@as(?f64, null), parseLufs("Summary:\n  I: -inf LUFS"));
    try testing.expectEqual(@as(?f64, null), parseLufs("没有总结"));
    try testing.expectApproxEqAbs(@as(f64, -15.3), parseLufs("x\nSummary:\n I: -15.3 LUFS\n").?, 1e-12);
}

test "带通：压掉直流与低频，保留中频" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dsp = Dsp.init(a);
    const n = 4800; // 不是 2 的幂
    const x = try Stereo.zeros(a, n);
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        x.l[i] = 1.0 + @sin(tau * 1000.0 * t) + 0.5 * @sin(tau * 30.0 * t);
        x.r[i] = x.l[i];
    }
    const y = try dsp.bandPass(x, 150, 6000);
    try testing.expectEqual(@as(usize, n), y.count());
    // 两正弦在窗口里都是整周期，循环滤波不带来边缘效应：整段的平均就是直流。
    var mean: f64 = 0;
    var power: f64 = 0;
    for (y.l) |v| {
        mean += v;
        power += v * v;
    }
    const m: f64 = @floatFromInt(n);
    try testing.expect(@abs(mean / m) < 1e-6); // 直流没了
    try testing.expectApproxEqAbs(@as(f64, 0.5), power / m, 0.01); // 1 kHz 的正弦（幅度 1，均方 0.5）留下来
}

/// 直接按定义算的卷积（测试用）：y[k] = Σ h[j]·x[k-j]，k < keep；circular 时下标按 n 取余。
fn directConvolve(a: Allocator, x: Stereo, h: Stereo, keep: usize, circular: bool) !Stereo {
    const y = try Stereo.zeros(a, keep);
    for (0..keep) |k| {
        var sl: f64 = 0;
        var sr: f64 = 0;
        for (0..h.count()) |j| {
            const back = if (k >= j) k - j else if (circular) k + x.count() - j else continue;
            if (back >= x.count()) continue;
            sl += h.l[j] * x.l[back];
            sr += h.r[j] * x.r[back];
        }
        y.l[k] = sl;
        y.r[k] = sr;
    }
    return y;
}

test "卷积：左右声道各自与脉冲响应相乘，线性与循环两种" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dsp = Dsp.init(a);
    // 两个声道的内容不同，脉冲响应的两个声道也不同：串了声道就会露馅。
    const n = 700;
    const hn = 64;
    const x = try Stereo.zeros(a, n);
    const h = try Stereo.zeros(a, hn);
    for (0..n) |i| {
        const t: f64 = @floatFromInt(i);
        x.l[i] = @sin(0.037 * t) * @cos(0.0113 * t) + 0.3;
        x.r[i] = @cos(0.021 * t + 0.4);
    }
    for (0..hn) |i| {
        const t: f64 = @floatFromInt(i);
        h.l[i] = @sin(0.17 * t) * std.math.exp(-t / 20.0);
        h.r[i] = @cos(0.13 * t + 1.0) * std.math.exp(-t / 15.0);
    }
    const want = try directConvolve(a, x, h, n, false);
    const got = try dsp.convolve(x, h, n);
    for (got.l, got.r, want.l, want.r) |gl, gr, wl, wr| {
        try testing.expectApproxEqAbs(wl, gl, 1e-9);
        try testing.expectApproxEqAbs(wr, gr, 1e-9);
    }
    const want_c = try directConvolve(a, x, h, n, true);
    const got_c = try dsp.convolveCyclic(x, h);
    for (got_c.l, got_c.r, want_c.l, want_c.r) |gl, gr, wl, wr| {
        try testing.expectApproxEqAbs(wl, gl, 1e-9);
        try testing.expectApproxEqAbs(wr, gr, 1e-9);
    }
    // 只留前一段：与算完再截相同。
    const short = try dsp.convolve(x, h, 300);
    try testing.expectEqual(@as(usize, 300), short.count());
    for (short.l, short.r, 0..) |l, r, i| {
        try testing.expectApproxEqAbs(want.l[i], l, 1e-9);
        try testing.expectApproxEqAbs(want.r[i], r, 1e-9);
    }
}

test "转场音效与铺底：长度、峰值归一、能循环" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dsp = Dsp.init(a);
    var rng = rngFor("sting-d");
    const x = try sting(a, &dsp, &rng, 0);
    try testing.expectEqual(@as(usize, 88800), x.count());
    var peak: f64 = 0;
    for (x.l, x.r) |l, r| {
        try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
        peak = @max(peak, @max(@abs(l), @abs(r)));
    }
    try testing.expectApproxEqAbs(std.math.pow(f64, 10.0, -3.0 / 20.0), peak, 1e-6);
    try testing.expect(@abs(x.l[0]) < 1e-3 and @abs(x.r[0]) < 1e-3); // 5 毫秒的淡入
    try testing.expect(@abs(x.l[x.count() - 1]) < 1e-4); // 收尾
    var rng2 = rngFor("bed-d");
    const b = try bed(a, &dsp, &rng2, 0, 16);
    try testing.expectEqual(@as(usize, 768000), b.count());
}
