//! 视野的投影：单位球上的正算（经纬度 → X, Y），再线性换算到画面像素：x = x0 + k·X，y = y0 − k·Y。
//! 经差 Δλ = λ − λ0 先归到 [−180°, 180°)。公式与 data/map/说明.md 第 4 节、zz 的 mapview.zig 逐字对应。
//! 数学函数都调 C 的数学库（与原先 numpy、Python 的 math 相同），参数与核对点才能与原版逐位一致。

const std = @import("std");
const compat = @import("compat.zig");
const cfg = @import("views_config.zig");
const Allocator = std.mem.Allocator;

extern "c" fn sin(x: f64) f64;
extern "c" fn cos(x: f64) f64;
extern "c" fn tan(x: f64) f64;
extern "c" fn asin(x: f64) f64;
extern "c" fn log(x: f64) f64;
extern "c" fn pow(x: f64, y: f64) f64;
extern "c" fn fmod(x: f64, y: f64) f64;

pub const W: f64 = 1920;
pub const H: f64 = 1080;

const EE_A1 = 1.340264;
const EE_A2 = -0.081106;
const EE_A3 = 0.000893;
const EE_A4 = 0.003796;

/// math.radians / numpy.radians：x × (π/180)。
pub fn radians(x: f64) f64 {
    return x * (std.math.pi / 180.0);
}

/// Python 的浮点取模（结果与除数同号）。
pub fn pymod(x: f64, y: f64) f64 {
    var m = fmod(x, y);
    if (m != 0) {
        if ((y < 0) != (m < 0)) m += y;
    } else {
        m = std.math.copysign(@as(f64, 0), y);
    }
    return m;
}

pub fn wrapDlon(d: f64) f64 {
    return pymod(d + 180.0, 360.0) - 180.0;
}

fn tq(p: f64) f64 {
    return tan(std.math.pi / 4.0 + p / 2);
}

pub const Lcc = struct { n: f64, F: f64, rho0: f64 };

pub fn lccConstants(lat0: f64, lat1: f64, lat2: f64) Lcc {
    const p0 = radians(lat0);
    const p1 = radians(lat1);
    const p2 = radians(lat2);
    const n = if (@abs(p1 - p2) < 1e-12) sin(p1) else log(cos(p1) / cos(p2)) / log(tq(p2) / tq(p1));
    const F = cos(p1) * pow(tq(p1), n) / n;
    return .{ .n = n, .F = F, .rho0 = F / pow(tq(p0), n) };
}

pub const Kind = enum { lcc, eqearth };

pub const Projection = struct {
    kind: Kind,
    lon0: f64,
    lat0: f64 = 0,
    lat1: f64 = 0,
    lat2: f64 = 0,
    c: Lcc = .{ .n = 0, .F = 0, .rho0 = 0 },
    k: f64 = 1.0,
    x0: f64 = 0.0,
    y0: f64 = 0.0,

    pub fn make(spec: cfg.ProjSpec) Projection {
        return switch (spec) {
            .lcc => |p| .{ .kind = .lcc, .lon0 = p[0], .lat0 = p[1], .lat1 = p[2], .lat2 = p[3], .c = lccConstants(p[1], p[2], p[3]) },
            .eqearth => |lon0| .{ .kind = .eqearth, .lon0 = lon0 },
        };
    }

    /// 单位球上的 X, Y（dlon 已经归好）。
    pub fn unit(p: Projection, dlon: f64, lat: f64) [2]f64 {
        switch (p.kind) {
            .lcc => {
                const phi = radians(lat);
                const rho = p.c.F / pow(tan(std.math.pi / 4.0 + phi / 2), p.c.n);
                const theta = p.c.n * radians(dlon);
                return .{ rho * sin(theta), p.c.rho0 - rho * cos(theta) };
            },
            .eqearth => {
                const lam = radians(dlon);
                const phi = radians(lat);
                const th = asin(@sqrt(3.0) / 2.0 * sin(phi));
                const th2 = th * th;
                const th6 = th2 * th2 * th2;
                const X = 2 * @sqrt(3.0) * lam * cos(th) / (3 * (9 * EE_A4 * th6 * th2 + 7 * EE_A3 * th6 + 3 * EE_A2 * th2 + EE_A1));
                const Y = th * (EE_A1 + EE_A2 * th2 + th6 * (EE_A3 + EE_A4 * th2));
                return .{ X, Y };
            },
        }
    }

    pub fn pxRel(p: Projection, dlon: f64, lat: f64) [2]f64 {
        const u = p.unit(dlon, lat);
        return .{ p.x0 + p.k * u[0], p.y0 - p.k * u[1] };
    }

    pub fn px(p: Projection, lon: f64, lat: f64) [2]f64 {
        return p.pxRel(wrapDlon(lon - p.lon0), lat);
    }

    /// 让经纬度范围（按边界密集取点）正好放进画面矩形，居中。
    pub fn fit(p: *Projection, alloc: Allocator, e: cfg.Rect, rect: cfg.Rect) !void {
        const lons = try linspace(alloc, e[0], e[1], 400);
        const lats = try linspace(alloc, e[2], e[3], 400);
        var xs = try alloc.alloc(f64, 1600);
        var ys = try alloc.alloc(f64, 1600);
        for (0..400) |i| {
            const q = [4][2]f64{ .{ lons[i], e[2] }, .{ lons[i], e[3] }, .{ e[0], lats[i] }, .{ e[1], lats[i] } };
            for (q, 0..) |ll, j| {
                const u = p.unit(ll[0] - p.lon0, ll[1]);
                xs[j * 400 + i] = u[0];
                ys[j * 400 + i] = u[1];
            }
        }
        p.fitUnit(xs, ys, rect);
    }

    /// 让单位球坐标点集正好放进画面矩形 rect=(x0,y0,x1,y1)，居中。
    pub fn fitUnit(p: *Projection, xs: []const f64, ys: []const f64, rect: cfg.Rect) void {
        const xmax = std.mem.max(f64, xs);
        const xmin = std.mem.min(f64, xs);
        const ymax = std.mem.max(f64, ys);
        const ymin = std.mem.min(f64, ys);
        const bw = xmax - xmin;
        const bh = ymax - ymin;
        p.k = @min((rect[2] - rect[0]) / bw, (rect[3] - rect[1]) / bh);
        const cx = (xmax + xmin) / 2;
        const cy = (ymax + ymin) / 2;
        p.x0 = (rect[0] + rect[2]) / 2 - p.k * cx;
        p.y0 = (rect[1] + rect[3]) / 2 + p.k * cy;
    }

    /// 按写进 JSON 的取整参数重设，保证核对点与 JSON 参数完全一致。
    pub fn reload(p: *Projection, alloc: Allocator) !void {
        p.k = try compat.round(alloc, p.k, 6);
        p.x0 = try compat.round(alloc, p.x0, 4);
        p.y0 = try compat.round(alloc, p.y0, 4);
    }
};

/// numpy.linspace(start, stop, num)：i·step + start，最后一个正好是 stop。
pub fn linspace(alloc: Allocator, start: f64, stop: f64, num: usize) ![]f64 {
    const out = try alloc.alloc(f64, num);
    const step = (stop - start) / @as(f64, @floatFromInt(num - 1));
    for (out, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) * step + start;
    out[num - 1] = stop;
    return out;
}

test "Python 的取模与经差" {
    try std.testing.expectEqual(@as(f64, 170.0), wrapDlon(-190.0));
    try std.testing.expectEqual(@as(f64, -180.0), wrapDlon(180.0));
    try std.testing.expectEqual(@as(f64, 1.0), pymod(-359.0, 360.0));
}
