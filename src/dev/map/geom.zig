//! 平面几何：整数坐标上的精确叠加（交、差、并）、线的裁剪与合并、缓冲，以及浮点多边形的一些量。
//!
//! 做法：坐标先吸附到一个足够细的整数格子上（经纬度 1e-9 度，画面 1e-6 像素），之后所有判断
//! （方向、交点、点在多边形内）都用 128 位整数精确计算，不会因为浮点误差出洞或出碎片。
//! 叠加的算法是把两组环的边打成一条条线段，在线段相交处断开，得到一张平面图；
//! 从最外面的面开始沿边传播环绕数，每个面按运算规则判定在不在结果里，内外相交的边连起来就是结果的环。
//! 生成 data/map/views 用它替代原先 Python 版里的 shapely（GEOS）。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const F = [2]f64;
pub const Pt = struct { x: i64, y: i64 };

/// 环：首尾不重复；外环逆时针、洞顺时针。
pub const Ring = []const Pt;
pub const Poly = struct { outer: Ring, holes: []const Ring };
pub const Multi = []const Poly;
/// 折线（至少两个点）。
pub const Line = []const Pt;

pub const FRing = []const F;
pub const FPoly = struct { outer: FRing, holes: []const FRing };
pub const FMulti = []const FPoly;
pub const FLine = []const F;

// ───────────────────────────── 坐标空间 ─────────────────────────────

/// 浮点坐标与整数坐标之间的换算：整数 = round(浮点 × scale)。
pub const Space = struct {
    scale: f64,

    pub fn toI(s: Space, v: f64) i64 {
        const t = @round(v * s.scale);
        if (!(t >= -9.0e18 and t <= 9.0e18)) return if (t < 0) std.math.minInt(i64) else std.math.maxInt(i64);
        return @intFromFloat(t);
    }

    pub fn toF(s: Space, v: i64) f64 {
        return @as(f64, @floatFromInt(v)) / s.scale;
    }

    pub fn pt(s: Space, p: F) Pt {
        return .{ .x = s.toI(p[0]), .y = s.toI(p[1]) };
    }

    pub fn f(s: Space, p: Pt) F {
        return .{ s.toF(p.x), s.toF(p.y) };
    }

    pub fn ring(s: Space, alloc: Allocator, r: FRing) Ring {
        const out = alloc.alloc(Pt, r.len) catch @panic("内存不够");
        for (r, 0..) |p, i| out[i] = s.pt(p);
        return out;
    }

    pub fn fring(s: Space, alloc: Allocator, r: Ring) FRing {
        const out = alloc.alloc(F, r.len) catch @panic("内存不够");
        for (r, 0..) |p, i| out[i] = s.f(p);
        return out;
    }
};

// ───────────────────────────── 基本量 ─────────────────────────────

pub fn eq(a: Pt, b: Pt) bool {
    return a.x == b.x and a.y == b.y;
}

pub fn less(a: Pt, b: Pt) bool {
    return a.x < b.x or (a.x == b.x and a.y < b.y);
}

/// (a − o) × (b − o)。
pub fn cross(o: Pt, a: Pt, b: Pt) i128 {
    const ax = @as(i128, a.x) - o.x;
    const ay = @as(i128, a.y) - o.y;
    const bx = @as(i128, b.x) - o.x;
    const by = @as(i128, b.y) - o.y;
    return ax * by - ay * bx;
}

/// 有向面积的两倍（鞋带公式）。
pub fn signedArea2(r: Ring) i128 {
    if (r.len < 3) return 0;
    var s: i128 = 0;
    var j = r.len - 1;
    for (r, 0..) |p, i| {
        s += @as(i128, r[j].x) * p.y - @as(i128, p.x) * r[j].y;
        j = i;
    }
    return s;
}

pub fn isCcw(r: Ring) bool {
    return signedArea2(r) > 0;
}

/// 128 位整数的绝对值。
pub fn absI(v: i128) i128 {
    return if (v < 0) -v else v;
}

pub const BBox = struct {
    x0: i64 = std.math.maxInt(i64),
    y0: i64 = std.math.maxInt(i64),
    x1: i64 = std.math.minInt(i64),
    y1: i64 = std.math.minInt(i64),

    pub fn add(b: *BBox, p: Pt) void {
        b.x0 = @min(b.x0, p.x);
        b.y0 = @min(b.y0, p.y);
        b.x1 = @max(b.x1, p.x);
        b.y1 = @max(b.y1, p.y);
    }

    pub fn valid(b: BBox) bool {
        return b.x0 <= b.x1;
    }

    pub fn hits(a: BBox, b: BBox) bool {
        return a.x0 <= b.x1 and b.x0 <= a.x1 and a.y0 <= b.y1 and b.y0 <= a.y1;
    }

    pub fn merge(a: BBox, b: BBox) BBox {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
};

pub fn bbox(r: Ring) BBox {
    var b = BBox{};
    for (r) |p| b.add(p);
    return b;
}

pub fn multiBbox(m: Multi) BBox {
    var b = BBox{};
    for (m) |p| {
        for (p.outer) |q| b.add(q);
    }
    return b;
}

/// 点在线段上（含端点）：共线且在包围盒里。
pub fn onSegment(p: Pt, a: Pt, b: Pt) bool {
    if (p.x < @min(a.x, b.x) or p.x > @max(a.x, b.x) or p.y < @min(a.y, b.y) or p.y > @max(a.y, b.y)) return false;
    return cross(a, b, p) == 0;
}

/// 点的环绕数（非零规则）：沿 x 轴正方向数穿过射线的边。点的坐标按 k 倍给出（k ≥ 1），环用原坐标。
pub fn windingScaled(r: Ring, k: i128, px: i128, py: i128) i32 {
    var wn: i32 = 0;
    const n = r.len;
    for (r, 0..) |a, i| {
        const b = r[(i + 1) % n];
        const ay = @as(i128, a.y) * k;
        const by = @as(i128, b.y) * k;
        const left = (@as(i128, b.x) - a.x) * (py - ay) - (@as(i128, b.y) - a.y) * (px - @as(i128, a.x) * k);
        if (ay <= py and by > py and left > 0) wn += 1 else if (by <= py and ay > py and left < 0) wn -= 1;
    }
    return wn;
}

/// 点是否在多边形（含边界）里：环绕数不为零，或落在某条边上。
pub fn pointInPoly(p: Poly, q: Pt) bool {
    if (windingScaled(p.outer, 1, q.x, q.y) == 0) {
        // 在外环之外，也可能恰好在边上。
        return onRingEdge(p.outer, q);
    }
    for (p.holes) |h| {
        if (windingScaled(h, 1, q.x, q.y) != 0 and !onRingEdge(h, q)) return false;
    }
    return true;
}

fn onRingEdge(r: Ring, q: Pt) bool {
    var j = r.len - 1;
    for (r) |v| {
        if (onSegment(q, r[j], v)) return true;
        j = (j + 1) % r.len;
    }
    return false;
}

pub fn pointInMulti(m: Multi, q: Pt) bool {
    for (m) |p| if (pointInPoly(p, q)) return true;
    return false;
}

// ───────────────────────────── 浮点多边形的量 ─────────────────────────────

pub fn fArea(r: FRing) f64 {
    if (r.len < 3) return 0;
    var s: f64 = 0;
    var j = r.len - 1;
    for (r, 0..) |p, i| {
        s += (r[j][0] * p[1]) - (p[0] * r[j][1]);
        j = i;
    }
    return s / 2;
}

pub fn fPolyArea(p: FPoly) f64 {
    var a = @abs(fArea(p.outer));
    for (p.holes) |h| a -= @abs(fArea(h));
    return a;
}

pub const FBBox = struct {
    x0: f64 = std.math.inf(f64),
    y0: f64 = std.math.inf(f64),
    x1: f64 = -std.math.inf(f64),
    y1: f64 = -std.math.inf(f64),

    pub fn add(b: *FBBox, p: F) void {
        b.x0 = @min(b.x0, p[0]);
        b.y0 = @min(b.y0, p[1]);
        b.x1 = @max(b.x1, p[0]);
        b.y1 = @max(b.y1, p[1]);
    }

    pub fn hits(a: FBBox, b: FBBox) bool {
        return a.x0 <= b.x1 and b.x0 <= a.x1 and a.y0 <= b.y1 and b.y0 <= a.y1;
    }

    pub fn expand(b: FBBox, d: f64) FBBox {
        return .{ .x0 = b.x0 - d, .y0 = b.y0 - d, .x1 = b.x1 + d, .y1 = b.y1 + d };
    }
};

pub fn fBboxOfRing(r: FRing) FBBox {
    var b = FBBox{};
    for (r) |p| b.add(p);
    return b;
}

pub fn fBboxOfPoly(p: FPoly) FBBox {
    return fBboxOfRing(p.outer);
}

pub fn fLineLength(l: FLine) f64 {
    var s: f64 = 0;
    for (l[1..], 0..) |p, i| s += std.math.hypot(p[0] - l[i][0], p[1] - l[i][1]);
    return s;
}

fn segDist2(p: F, a: F, b: F) f64 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const l2 = dx * dx + dy * dy;
    if (l2 == 0) return (p[0] - a[0]) * (p[0] - a[0]) + (p[1] - a[1]) * (p[1] - a[1]);
    var t = ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / l2;
    t = @max(0, @min(1, t));
    const qx = a[0] + t * dx;
    const qy = a[1] + t * dy;
    return (p[0] - qx) * (p[0] - qx) + (p[1] - qy) * (p[1] - qy);
}

/// 点到一组多边形的距离（在里面为 0）。
pub fn fDistanceToMulti(p: F, m: FMulti) f64 {
    var best = std.math.inf(f64);
    for (m) |poly| {
        const bb = fBboxOfPoly(poly);
        // 先按包围盒粗估：离包围盒的距离是下界。
        const dx = @max(@max(bb.x0 - p[0], p[0] - bb.x1), 0);
        const dy = @max(@max(bb.y0 - p[1], p[1] - bb.y1), 0);
        const lower = dx * dx + dy * dy;
        if (lower >= best) continue;
        var j: usize = poly.outer.len - 1;
        for (poly.outer, 0..) |v, i| {
            best = @min(best, segDist2(p, poly.outer[j], v));
            j = i;
        }
        for (poly.holes) |h| {
            var k: usize = h.len - 1;
            for (h, 0..) |v, i| {
                best = @min(best, segDist2(p, h[k], v));
                k = i;
            }
        }
    }
    return @sqrt(best);
}

/// 环的一个内点（GEOS representative_point 的做法：过中心的水平扫描线上最宽的一段取中点）。
pub fn fInteriorPoint(r: FRing) F {
    const bb = fBboxOfRing(r);
    const cands = [_]f64{ (bb.y0 + bb.y1) / 2, bb.y0 + (bb.y1 - bb.y0) * 0.25, bb.y0 + (bb.y1 - bb.y0) * 0.75, bb.y0 + (bb.y1 - bb.y0) * 0.4, bb.y0 + (bb.y1 - bb.y0) * 0.6 };
    for (cands) |y| {
        var xs: [64]f64 = undefined;
        var n: usize = 0;
        var j: usize = r.len - 1;
        for (r, 0..) |v, i| {
            const u = r[j];
            if ((u[1] <= y and v[1] > y) or (v[1] <= y and u[1] > y)) {
                if (n < xs.len) {
                    xs[n] = u[0] + (y - u[1]) * (v[0] - u[0]) / (v[1] - u[1]);
                    n += 1;
                }
            }
            j = i;
        }
        if (n < 2) continue;
        std.mem.sort(f64, xs[0..n], {}, std.sort.asc(f64));
        var best: usize = 0;
        var i: usize = 0;
        while (i + 1 < n) : (i += 2) {
            if (xs[i + 1] - xs[i] > xs[best + 1] - xs[best]) best = i;
        }
        if (xs[best + 1] - xs[best] > 0) return .{ (xs[best] + xs[best + 1]) / 2, y };
    }
    return r[0];
}

// ───────────────────────────── 线段的断开（求交点） ─────────────────────────────

pub const Seg = struct { a: Pt, b: Pt, tag: u32 };

const EdgeKey = struct { a: Pt, b: Pt };

fn edgeKey(a: Pt, b: Pt) EdgeKey {
    return if (less(a, b)) .{ .a = a, .b = b } else .{ .a = b, .b = a };
}

const EdgeKeyCtx = struct {
    pub fn hash(_: EdgeKeyCtx, k: EdgeKey) u64 {
        var h = std.hash.Wyhash.init(0x9d2c);
        h.update(std.mem.asBytes(&k.a.x));
        h.update(std.mem.asBytes(&k.a.y));
        h.update(std.mem.asBytes(&k.b.x));
        h.update(std.mem.asBytes(&k.b.y));
        return h.final();
    }
    pub fn eql(_: EdgeKeyCtx, x: EdgeKey, y: EdgeKey) bool {
        return eq(x.a, y.a) and eq(x.b, y.b);
    }
};

const PtCtx = struct {
    pub fn hash(_: PtCtx, k: Pt) u64 {
        var h = std.hash.Wyhash.init(0x27d4);
        h.update(std.mem.asBytes(&k.x));
        h.update(std.mem.asBytes(&k.y));
        return h.final();
    }
    pub fn eql(_: PtCtx, x: Pt, y: Pt) bool {
        return eq(x, y);
    }
};

/// 两条线段在交集处互相断开：每个端点落在对方线段上就断在那里，真正相交就都断在交点。
/// 交点按有理数算出来再吸附到整数格子上。返回每条线段的断点。
fn splitPoints(alloc: Allocator, segs: []const Seg) ![]std.ArrayList(Pt) {
    const cuts = try alloc.alloc(std.ArrayList(Pt), segs.len);
    for (cuts) |*c| c.* = .empty;

    // 均匀网格：格子边长取线段平均长度，太多就放大格子。
    var bb = BBox{};
    var sum: f64 = 0;
    for (segs) |s| {
        bb.add(s.a);
        bb.add(s.b);
        sum += @floatFromInt(@max(@abs(s.b.x - s.a.x), @abs(s.b.y - s.a.y)));
    }
    if (!bb.valid()) return cuts;
    const w: i128 = @as(i128, bb.x1) - bb.x0 + 1;
    const h: i128 = @as(i128, bb.y1) - bb.y0 + 1;
    var cell_i: i128 = @max(1, @as(i128, @intFromFloat(@ceil(sum / @as(f64, @floatFromInt(segs.len))))));
    const max_cells: i128 = 1 << 20;
    while (@divTrunc(w + cell_i - 1, cell_i) * @divTrunc(h + cell_i - 1, cell_i) > max_cells) cell_i *= 2;
    const cols: usize = @intCast(@divTrunc(w + cell_i - 1, cell_i));
    const rows: usize = @intCast(@divTrunc(h + cell_i - 1, cell_i));

    const Grid = struct {
        cell: i128,
        fn col(g: *const @This(), x: i64, x0: i64) usize {
            return @intCast(@divTrunc(@as(i128, x) - x0, g.cell));
        }
    };
    const grid = Grid{ .cell = cell_i };
    var buckets = try alloc.alloc(std.ArrayList(u32), cols * rows);
    for (buckets) |*bk| bk.* = .empty;
    for (segs, 0..) |s, i| {
        const c0 = grid.col(@min(s.a.x, s.b.x), bb.x0);
        const c1 = grid.col(@max(s.a.x, s.b.x), bb.x0);
        const r0 = grid.col(@min(s.a.y, s.b.y), bb.y0);
        const r1 = grid.col(@max(s.a.y, s.b.y), bb.y0);
        var ry = r0;
        while (ry <= r1) : (ry += 1) {
            var cx = c0;
            while (cx <= c1) : (cx += 1) try buckets[ry * cols + cx].append(alloc, @intCast(i));
        }
    }
    const partner = try alloc.alloc(u32, segs.len);
    @memset(partner, std.math.maxInt(u32));
    var bi: usize = 0;
    while (bi < buckets.len) : (bi += 1) {
        const list = buckets[bi].items;
        for (list, 0..) |ia, ii| {
            for (list[ii + 1 ..]) |ib| {
                if (partner[ib] == ia) continue;
                partner[ib] = ia;
                try relate(&segs[ia], &segs[ib], &cuts[ia], &cuts[ib], alloc);
            }
        }
    }
    return cuts;
}

fn relate(sa: *const Seg, sb: *const Seg, ca: *std.ArrayList(Pt), cb: *std.ArrayList(Pt), alloc: Allocator) !void {
    // 先按包围盒排除。
    if (@max(sa.a.x, sa.b.x) < @min(sb.a.x, sb.b.x) or @max(sb.a.x, sb.b.x) < @min(sa.a.x, sa.b.x)) return;
    if (@max(sa.a.y, sa.b.y) < @min(sb.a.y, sb.b.y) or @max(sb.a.y, sb.b.y) < @min(sa.a.y, sa.b.y)) return;
    const d1 = cross(sb.a, sb.b, sa.a);
    const d2 = cross(sb.a, sb.b, sa.b);
    const d3 = cross(sa.a, sa.b, sb.a);
    const d4 = cross(sa.a, sa.b, sb.b);
    // 真正相交：交点两边各断一次。
    if ((d1 > 0 and d2 < 0 or d1 < 0 and d2 > 0) and (d3 > 0 and d4 < 0 or d3 < 0 and d4 > 0)) {
        // a1 + (a2 − a1)·d1/(d1 − d2)。
        const den = d1 - d2;
        const num_x = @as(i128, sa.a.x) * den + (@as(i128, sa.b.x) - sa.a.x) * d1;
        const num_y = @as(i128, sa.a.y) * den + (@as(i128, sa.b.y) - sa.a.y) * d1;
        const p = Pt{ .x = divRound(num_x, den), .y = divRound(num_y, den) };
        try addCut(alloc, ca, p);
        try addCut(alloc, cb, p);
        return;
    }
    // 端点落在对方线段上。
    if (onSegment(sa.a, sb.a, sb.b)) try addCut(alloc, cb, sa.a);
    if (onSegment(sa.b, sb.a, sb.b)) try addCut(alloc, cb, sa.b);
    if (onSegment(sb.a, sa.a, sa.b)) try addCut(alloc, ca, sb.a);
    if (onSegment(sb.b, sa.a, sa.b)) try addCut(alloc, ca, sb.b);
}

fn addCut(alloc: Allocator, c: *std.ArrayList(Pt), p: Pt) !void {
    for (c.items) |q| if (eq(q, p)) return;
    try c.append(alloc, p);
}

/// num / den 四舍五入到整数（den > 0）。
fn divRound(num: i128, den: i128) i64 {
    const d = if (den < 0) -den else den;
    const n = if (den < 0) -num else num;
    var q = @divTrunc(n, d);
    const r = n - q * d;
    const twice = r * 2;
    if (twice > d or (twice == d and @rem(q, 2) != 0)) q += 1;
    if (twice < -d or (twice == -d and @rem(q, 2) != 0)) q -= 1;
    return @intCast(q);
}

fn cutLess(o: Pt, a: Pt, b: Pt) bool {
    const da = (@as(i128, a.x) - o.x) * (a.x - o.x) + (@as(i128, a.y) - o.y) * (a.y - o.y);
    const db = (@as(i128, b.x) - o.x) * (b.x - o.x) + (@as(i128, b.y) - o.y) * (b.y - o.y);
    return da < db;
}

/// 在所有线段的交点处断开，直到没有新的交点为止。同一条原线段的各段保持原方向。
pub fn node(alloc: Allocator, segs: []const Seg) ![]Seg {
    var cur: []Seg = try alloc.dupe(Seg, segs);
    var pass: usize = 0;
    while (pass < 8) : (pass += 1) {
        const cuts = try splitPoints(alloc, cur);
        var out: std.ArrayList(Seg) = .empty;
        var any = false;
        for (cur, 0..) |s, i| {
            const c = &cuts[i];
            if (c.items.len == 0) {
                if (!eq(s.a, s.b)) try out.append(alloc, s);
                continue;
            }
            any = true;
            // 按离起点的距离排序。
            std.mem.sort(Pt, c.items, s.a, cutLess);
            var prev = s.a;
            for (c.items) |p| {
                if (!eq(prev, p)) try out.append(alloc, .{ .a = prev, .b = p, .tag = s.tag });
                prev = p;
            }
            if (!eq(prev, s.b)) try out.append(alloc, .{ .a = prev, .b = s.b, .tag = s.tag });
        }
        cur = out.items;
        if (!any) break;
    }
    return cur;
}

// ───────────────────────────── 叠加 ─────────────────────────────

pub const Op = enum {
    /// 并
    union_,
    /// 交
    intersection,
    /// 差（a 去掉 b）
    difference,
};

const Edge = struct {
    a: u32,
    b: u32,
    ca: i32 = 0,
    cb: i32 = 0,
};

/// 两组环（各自按非零环绕规则理解）的叠加。b 为空时就是单独把 a 规范化（去掉自相交、理顺洞）。
pub fn overlay(alloc: Allocator, a: []const Ring, b: []const Ring, op: Op) !Multi {
    // 1. 有向边：tag 的低位表示属于哪一组、是不是按环的方向走，高位留作线段序号。
    var segs: std.ArrayList(Seg) = .empty;
    var infos: std.ArrayList(EdgeInfo) = .empty;
    try collectEdges(alloc, a, true, &segs, &infos);
    try collectEdges(alloc, b, false, &segs, &infos);
    if (segs.items.len == 0) return &.{};

    // 2. 断开，并按无向边归并。
    const noded = try node(alloc, segs.items);
    var map = std.HashMapUnmanaged(EdgeKey, u32, EdgeKeyCtx, 80){};
    var edges: std.ArrayList(Edge) = .empty;
    var vertices = std.HashMapUnmanaged(Pt, u32, PtCtx, 80){};
    var verts: std.ArrayList(Pt) = .empty;
    for (noded) |s| {
        const info = infos.items[s.tag];
        const key = edgeKey(s.a, s.b);
        const forward = eq(s.a, key.a);
        const c: i32 = if (forward) info.c else -info.c;
        const gop = try map.getOrPut(alloc, key);
        if (!gop.found_existing) {
            const ia = try vertId(alloc, &vertices, &verts, key.a);
            const ib = try vertId(alloc, &vertices, &verts, key.b);
            gop.value_ptr.* = @intCast(edges.items.len);
            try edges.append(alloc, .{ .a = ia, .b = ib });
        }
        const e = &edges.items[gop.value_ptr.*];
        if (info.in_a) e.ca += c else e.cb += c;
    }
    const nv = verts.items.len;
    const ne = edges.items.len;
    if (ne == 0) return &.{};

    // 3. 每个顶点的出边（半边 2k 是 a→b，2k+1 是 b→a），按方向逆时针排序。
    var out_count = try alloc.alloc(u32, nv + 1);
    @memset(out_count, 0);
    for (edges.items) |e| {
        out_count[e.a] += 1;
        out_count[e.b] += 1;
    }
    var start = try alloc.alloc(u32, nv + 1);
    start[0] = 0;
    for (0..nv) |i| start[i + 1] = start[i] + out_count[i];
    var fill = try alloc.dupe(u32, start[0..nv]);
    var tail = try alloc.alloc(u32, 2 * ne);
    var head = try alloc.alloc(u32, 2 * ne);
    var outgoing = try alloc.alloc(u32, 2 * ne);
    for (edges.items, 0..) |e, k| {
        tail[2 * k] = e.a;
        head[2 * k] = e.b;
        tail[2 * k + 1] = e.b;
        head[2 * k + 1] = e.a;
        outgoing[fill[e.a]] = @intCast(2 * k);
        fill[e.a] += 1;
        outgoing[fill[e.b]] = @intCast(2 * k + 1);
        fill[e.b] += 1;
    }
    const he = HalfEdges{ .tail = tail, .head = head, .verts = verts.items, .start = start, .outgoing = outgoing };
    for (0..nv) |v| {
        std.mem.sort(u32, outgoing[start[v]..start[v + 1]], &he, HalfEdges.less);
    }

    // 4. 找面：沿着“从反向边起顺时针转到的第一条出边”走，面在左手边。
    const nhe = 2 * ne;
    const face_of = try alloc.alloc(u32, nhe);
    @memset(face_of, std.math.maxInt(u32));
    var faces: u32 = 0;
    for (0..nhe) |h| {
        if (face_of[h] != std.math.maxInt(u32)) continue;
        var cur: u32 = @intCast(h);
        while (face_of[cur] == std.math.maxInt(u32)) {
            face_of[cur] = faces;
            cur = he.next(cur);
        }
        faces += 1;
    }

    // 5. 环绕数。每个连通块单独处理：块里最左（再最下）的顶点朝左的那一侧是这个块的外侧面；在这个顶点左边
    //    半格处向右作射线，按所有边的带权穿越数算出那里的环绕数（别的块围着它时不为零，例如洞、湖里的岛），
    //    再在块内从外侧面出发，跨一条边就按边上的权加减。
    const wa = try alloc.alloc(i32, faces);
    const wb = try alloc.alloc(i32, faces);
    const seen = try alloc.alloc(bool, faces);
    @memset(wa, 0);
    @memset(wb, 0);
    @memset(seen, false);
    var fcount = try alloc.alloc(u32, faces + 1);
    @memset(fcount, 0);
    for (face_of) |f| fcount[f + 1] += 1;
    for (0..faces) |i| fcount[i + 1] += fcount[i];
    var ffill = try alloc.dupe(u32, fcount[0..faces]);
    const by_face = try alloc.alloc(u32, nhe);
    for (face_of, 0..) |f, h| {
        by_face[ffill[f]] = @intCast(h);
        ffill[f] += 1;
    }
    // 连通块（并查集）与各块最左最下的顶点。
    const uf = try alloc.alloc(u32, nv);
    for (uf, 0..) |*u, i| u.* = @intCast(i);
    const find = struct {
        fn f(u: []u32, x0: u32) u32 {
            var x = x0;
            while (u[x] != x) {
                u[x] = u[u[x]];
                x = u[x];
            }
            return x;
        }
    }.f;
    for (edges.items) |e| {
        const ra = find(uf, e.a);
        const rb = find(uf, e.b);
        if (ra != rb) uf[ra] = rb;
    }
    const comp_min = try alloc.alloc(u32, nv);
    @memset(comp_min, std.math.maxInt(u32));
    for (0..nv) |i| {
        const r = find(uf, @intCast(i));
        if (comp_min[r] == std.math.maxInt(u32) or less(verts.items[i], verts.items[comp_min[r]])) comp_min[r] = @intCast(i);
    }
    const rays = try RayIndex.build(alloc, verts.items, edges.items);
    var queue: std.ArrayList(u32) = .empty;
    for (0..nv) |i| {
        if (find(uf, @intCast(i)) != i) continue;
        const v0 = comp_min[i];
        // 外侧面：角度小于 180° 的最后一条出边的左手边（没有这样的边时是最后一条出边的左手边）。
        const list = outgoing[start[v0]..start[v0 + 1]];
        var pick = list[list.len - 1];
        for (list) |h| {
            if (HalfEdges.half(HalfEdges.dir(verts.items, tail[h], head[h])) == 0) pick = h;
        }
        const outer = face_of[pick];
        if (seen[outer]) continue;
        const w0 = rays.winding(verts.items, edges.items, verts.items[v0]);
        wa[outer] = w0[0];
        wb[outer] = w0[1];
        seen[outer] = true;
        try queue.append(alloc, outer);
        while (queue.items.len > 0) {
            const f = queue.pop().?;
            for (by_face[fcount[f]..fcount[f + 1]]) |h| {
                const e = edges.items[h >> 1];
                // 从左手边跨到右手边：沿边的方向走时环绕数减 ca（或 cb）。
                const sign: i32 = if (h & 1 == 0) 1 else -1;
                const g = face_of[h ^ 1];
                if (!seen[g]) {
                    wa[g] = wa[f] - sign * e.ca;
                    wb[g] = wb[f] - sign * e.cb;
                    seen[g] = true;
                    try queue.append(alloc, g);
                }
            }
        }
    }

    // 6. 内外的判定。
    const inside = struct {
        fn f(o: Op, x: i32, y: i32) bool {
            return switch (o) {
                .union_ => x != 0 or y != 0,
                .intersection => x != 0 and y != 0,
                .difference => x != 0 and y == 0,
            };
        }
    }.f;

    // 7. 内外面相接的边是结果的边，让内侧在左手边。
    var is_boundary = try alloc.alloc(bool, ne);
    var dir_fwd = try alloc.alloc(bool, ne);
    for (edges.items, 0..) |_, k| {
        const fl = face_of[2 * k];
        const fr = face_of[2 * k + 1];
        const il = inside(op, wa[fl], wb[fl]);
        const ir = inside(op, wa[fr], wb[fr]);
        is_boundary[k] = il != ir;
        dir_fwd[k] = il;
    }

    // 8. 连成环。
    var used = try alloc.alloc(bool, nhe);
    @memset(used, false);
    for (0..ne) |k| {
        if (!is_boundary[k]) continue;
        used[2 * k] = true;
        used[2 * k + 1] = true;
    }
    var rings: std.ArrayList(Ring) = .empty;
    for (0..ne) |k| {
        if (!is_boundary[k]) continue;
        const h0: u32 = if (dir_fwd[k]) @intCast(2 * k) else @intCast(2 * k + 1);
        if (!used[h0]) continue;
        var ring: std.ArrayList(Pt) = .empty;
        var h = h0;
        while (true) {
            used[h] = false;
            try ring.append(alloc, verts.items[tail[h]]);
            h = he.nextBoundary(h, is_boundary, used, h0);
            if (h == h0) break;
        }
        try rings.append(alloc, ring.items);
    }
    if (rings.items.len == 0) return &.{};

    // 9. 外环、洞与归属。
    var shells: std.ArrayList(usize) = .empty;
    var holes: std.ArrayList(usize) = .empty;
    var areas = try alloc.alloc(i128, rings.items.len);
    for (rings.items, 0..) |r, i| {
        areas[i] = signedArea2(r);
        if (areas[i] == 0) continue;
        if (areas[i] > 0) try shells.append(alloc, i) else try holes.append(alloc, i);
    }
    var polys: std.ArrayList(Poly) = .empty;
    const shell_of = try alloc.alloc(usize, rings.items.len);
    @memset(shell_of, std.math.maxInt(usize));
    for (holes.items) |hi| {
        const p = interiorPoint3(rings.items[hi]);
        var best: ?usize = null;
        for (shells.items) |si| {
            if (windingScaled(rings.items[si], 3, p.x, p.y) == 0) continue;
            if (best == null or absI(areas[si]) < absI(areas[best.?])) best = si;
        }
        if (best) |si| shell_of[hi] = si;
    }
    for (shells.items) |si| {
        var hs: std.ArrayList(Ring) = .empty;
        for (holes.items) |hi| {
            if (shell_of[hi] == si) try hs.append(alloc, rings.items[hi]);
        }
        try polys.append(alloc, .{ .outer = rings.items[si], .holes = hs.items });
    }
    return polys.items;
}

/// 按行分桶的边索引：算某一点的环绕数（向右的水平射线，按边上的权计穿越）。坐标放大两倍，点取在顶点左边半格，
/// 不会正好落在顶点上。
const RayIndex = struct {
    y0: i128,
    row: i128,
    rows: []std.ArrayList(u32),

    fn build(alloc: Allocator, verts: []const Pt, edges: []const Edge) !RayIndex {
        var lo: i128 = std.math.maxInt(i64);
        var hi: i128 = std.math.minInt(i64);
        for (verts) |v| {
            lo = @min(lo, v.y);
            hi = @max(hi, v.y);
        }
        const n: usize = @max(1, @min(4096, std.math.sqrt(edges.len) * 2));
        const span = hi - lo + 1;
        const row: i128 = @max(1, @divTrunc(span + @as(i128, @intCast(n)) - 1, @as(i128, @intCast(n))));
        const rows = try alloc.alloc(std.ArrayList(u32), n);
        for (rows) |*r| r.* = .empty;
        for (edges, 0..) |e, k| {
            const ya: i128 = verts[e.a].y;
            const yb: i128 = verts[e.b].y;
            if (ya == yb) continue; // 水平边不计穿越
            const r0: usize = @intCast(@divTrunc(@min(ya, yb) - lo, row));
            const r1: usize = @intCast(@divTrunc(@max(ya, yb) - lo, row));
            for (r0..@min(r1, n - 1) + 1) |r| try rows[r].append(alloc, @intCast(k));
        }
        return .{ .y0 = lo, .row = row, .rows = rows };
    }

    fn winding(ri: *const RayIndex, verts: []const Pt, edges: []const Edge, v: Pt) [2]i32 {
        const px: i128 = 2 * @as(i128, v.x) - 1;
        const py: i128 = 2 * @as(i128, v.y);
        const r: usize = @intCast(@min(@as(i128, @intCast(ri.rows.len - 1)), @max(0, @divTrunc(@as(i128, v.y) - ri.y0, ri.row))));
        var wa: i32 = 0;
        var wb: i32 = 0;
        for (ri.rows[r].items) |k| {
            const e = edges[k];
            const ax: i128 = 2 * @as(i128, verts[e.a].x);
            const ay: i128 = 2 * @as(i128, verts[e.a].y);
            const bx: i128 = 2 * @as(i128, verts[e.b].x);
            const by: i128 = 2 * @as(i128, verts[e.b].y);
            const left = (bx - ax) * (py - ay) - (px - ax) * (by - ay);
            if (ay <= py and py < by and left > 0) {
                wa += e.ca;
                wb += e.cb;
            } else if (by <= py and py < ay and left < 0) {
                wa -= e.ca;
                wb -= e.cb;
            }
        }
        return .{ wa, wb };
    }
};

/// 有向边属于哪一组、是不是按环的方向走（顺着环的方向走时，从左手边跨到右手边环绕数减一）。
const EdgeInfo = struct { in_a: bool, c: i8 };

fn collectEdges(alloc: Allocator, rings: []const Ring, in_a: bool, segs: *std.ArrayList(Seg), infos: *std.ArrayList(EdgeInfo)) !void {
    for (rings) |r| {
        if (r.len < 3) continue;
        // 真实的环绕数：任何环顺着方向走，左手边比右手边大一（逆时针的环里面是 +1，顺时针的是 −1）。
        // 外环与洞方向相反（规范的写法：外环逆时针、洞顺时针），洞里正好抵消为 0。
        var j: usize = r.len - 1;
        for (r, 0..) |p, i| {
            const q = r[j];
            j = i;
            if (eq(p, q)) continue;
            const tag: u32 = @intCast(infos.items.len);
            try infos.append(alloc, .{ .in_a = in_a, .c = 1 });
            try segs.append(alloc, .{ .a = q, .b = p, .tag = tag });
        }
    }
}

fn vertId(alloc: Allocator, map: *std.HashMapUnmanaged(Pt, u32, PtCtx, 80), list: *std.ArrayList(Pt), p: Pt) !u32 {
    const gop = try map.getOrPut(alloc, p);
    if (!gop.found_existing) {
        gop.value_ptr.* = @intCast(list.items.len);
        try list.append(alloc, p);
    }
    return gop.value_ptr.*;
}

/// 半边：2k 沿边的方向（a→b），2k+1 反向（b→a）。
const HalfEdges = struct {
    tail: []const u32,
    head: []const u32,
    verts: []const Pt,
    start: []const u32,
    outgoing: []const u32,

    fn half(d: Pt) u1 {
        return if (d.y > 0 or (d.y == 0 and d.x > 0)) 0 else 1;
    }

    /// 两条出边按方向逆时针排序（从 x 轴正方向起）。
    fn less(h: *const HalfEdges, h1: u32, h2: u32) bool {
        const d1 = dir(h.verts, h.tail[h1], h.head[h1]);
        const d2 = dir(h.verts, h.tail[h2], h.head[h2]);
        const k1 = half(d1);
        const k2 = half(d2);
        if (k1 != k2) return k1 < k2;
        const c = @as(i128, d1.x) * d2.y - @as(i128, d1.y) * d2.x;
        return c > 0;
    }

    fn dir(verts: []const Pt, a: u32, b: u32) Pt {
        return .{ .x = verts[b].x - verts[a].x, .y = verts[b].y - verts[a].y };
    }

    /// 半边 h 走到头以后，面（在左手边）的下一条边：从反向边起顺时针转到的第一条出边。
    fn next(h: *const HalfEdges, eh: u32) u32 {
        const v = h.head[eh];
        const list = h.outgoing[h.start[v]..h.start[v + 1]];
        const i = indexOf(list, eh ^ 1);
        return list[(i + list.len - 1) % list.len];
    }

    /// 同上，但只走结果的边（没用过，或者正是这条环的起点 h0）。
    fn nextBoundary(h: *const HalfEdges, eh: u32, is_boundary: []const bool, used: []const bool, h0: u32) u32 {
        const v = h.head[eh];
        const list = h.outgoing[h.start[v]..h.start[v + 1]];
        const i = indexOf(list, eh ^ 1);
        var t: usize = 1;
        while (t <= list.len) : (t += 1) {
            const g = list[(i + list.len - t) % list.len];
            if (is_boundary[g >> 1] and (used[g] or g == h0)) return g;
        }
        return h0;
    }

    fn indexOf(list: []const u32, x: u32) usize {
        for (list, 0..) |y, i| if (y == x) return i;
        unreachable;
    }
};

/// 环内部的一个点，坐标放大三倍给出（三个顶点的和）：取最大的凸顶点，并核实确实在里面。
fn interiorPoint3(r: Ring) Pt {
    const n = r.len;
    const ccw = isCcw(r);
    var best: ?Pt = null;
    var best_area: i128 = 0;
    for (r, 0..) |v, i| {
        const p = r[(i + n - 1) % n];
        const q = r[(i + 1) % n];
        const c = cross(p, v, q);
        const bends_out = if (ccw) c > 0 else c < 0;
        if (!bends_out) continue;
        const cand = Pt{ .x = p.x + v.x + q.x, .y = p.y + v.y + q.y };
        if (absI(c) > best_area and windingScaled(r, 3, cand.x, cand.y) != 0) {
            best = cand;
            best_area = absI(c);
        }
    }
    return best orelse Pt{ .x = r[0].x * 3, .y = r[0].y * 3 };
}

const POLY_TAG = std.math.maxInt(u32);

/// 把折线裁到一个多边形集合的里面（keep_inside 为真）或外面。落在边界上的段算作在里面。
pub fn clipLines(alloc: Allocator, lines: []const Line, poly: Multi, keep_inside: bool) ![]Line {
    var segs: std.ArrayList(Seg) = .empty;
    for (lines, 0..) |l, li| {
        if (l.len < 2) continue;
        for (l[1..], 0..) |q, i| {
            if (!eq(l[i], q)) try segs.append(alloc, .{ .a = l[i], .b = q, .tag = @intCast(li) });
        }
    }
    for (poly) |p| {
        for ([_]Ring{p.outer}) |r| try ringSegs(alloc, r, POLY_TAG, &segs);
        for (p.holes) |r| try ringSegs(alloc, r, POLY_TAG, &segs);
    }
    const noded = try node(alloc, segs.items);
    var keys = std.HashMapUnmanaged(EdgeKey, void, EdgeKeyCtx, 80){};
    for (noded) |s| {
        if (s.tag == POLY_TAG) try keys.put(alloc, edgeKey(s.a, s.b), {});
    }
    var out: std.ArrayList(Line) = .empty;
    var cur: std.ArrayList(Pt) = .empty;
    for (noded) |s| {
        if (s.tag == POLY_TAG) continue;
        const inside = keys.contains(edgeKey(s.a, s.b)) or blk: {
            const mid = Pt{ .x = s.a.x + s.b.x, .y = s.a.y + s.b.y };
            var wn: i32 = 0;
            for (poly) |p| {
                wn += windingScaled(p.outer, 2, mid.x, mid.y);
                for (p.holes) |h| wn += windingScaled(h, 2, mid.x, mid.y);
            }
            break :blk wn != 0;
        };
        if (inside == keep_inside) {
            if (cur.items.len == 0) try cur.append(alloc, s.a);
            try cur.append(alloc, s.b);
        } else if (cur.items.len >= 2) {
            try out.append(alloc, cur.items);
            cur = .empty;
        } else cur = .empty;
    }
    if (cur.items.len >= 2) try out.append(alloc, cur.items);
    return out.items;
}

fn ringSegs(alloc: Allocator, r: Ring, tag: u32, segs: *std.ArrayList(Seg)) !void {
    if (r.len < 2) return;
    var j: usize = r.len - 1;
    for (r, 0..) |p, i| {
        if (!eq(r[j], p)) try segs.append(alloc, .{ .a = r[j], .b = p, .tag = tag });
        j = i;
    }
}

/// 折线合并：重合的只留一份、在交点处断开，再在只连着两条线的端点处接起来
/// （等于 shapely 的 unary_union 加 linemerge）。
pub fn nodeLines(alloc: Allocator, lines: []const Line) ![]Line {
    var segs: std.ArrayList(Seg) = .empty;
    for (lines) |l| {
        if (l.len < 2) continue;
        for (l[1..], 0..) |q, i| {
            if (!eq(l[i], q)) try segs.append(alloc, .{ .a = l[i], .b = q, .tag = 0 });
        }
    }
    const noded = try node(alloc, segs.items);
    // 顶点 → 邻点表（无向边去重）。
    var adj = std.HashMapUnmanaged(Pt, std.ArrayList(Pt), PtCtx, 80){};
    var order: std.ArrayList(Pt) = .empty;
    var seen = std.HashMapUnmanaged(EdgeKey, void, EdgeKeyCtx, 80){};
    var used = std.HashMapUnmanaged(EdgeKey, void, EdgeKeyCtx, 80){};
    for (noded) |s| {
        const key = edgeKey(s.a, s.b);
        const gop = try seen.getOrPut(alloc, key);
        if (gop.found_existing) continue;
        try addAdj(alloc, &adj, &order, s.a, s.b);
        try addAdj(alloc, &adj, &order, s.b, s.a);
    }
    var out: std.ArrayList(Line) = .empty;
    // 从度数不是 2 的顶点出发。
    for (order.items) |v| {
        const nb = adj.getPtr(v).?;
        if (nb.items.len == 2) continue;
        for (nb.items) |w| {
            if (used.contains(edgeKey(v, w))) continue;
            try out.append(alloc, try walk(alloc, &adj, &used, v, w, false));
        }
    }
    // 剩下的都是整圈的环。
    for (order.items) |v| {
        const nb = adj.getPtr(v).?;
        if (nb.items.len != 2) continue;
        const w = nb.items[0];
        if (used.contains(edgeKey(v, w))) continue;
        try out.append(alloc, try walk(alloc, &adj, &used, v, w, true));
    }
    return out.items;
}

fn addAdj(alloc: Allocator, adj: *std.HashMapUnmanaged(Pt, std.ArrayList(Pt), PtCtx, 80), order: *std.ArrayList(Pt), v: Pt, w: Pt) !void {
    const gop = try adj.getOrPut(alloc, v);
    if (!gop.found_existing) {
        gop.value_ptr.* = .empty;
        try order.append(alloc, v);
    }
    try gop.value_ptr.append(alloc, w);
}

fn walk(alloc: Allocator, adj: *std.HashMapUnmanaged(Pt, std.ArrayList(Pt), PtCtx, 80), used: *std.HashMapUnmanaged(EdgeKey, void, EdgeKeyCtx, 80), v0: Pt, w0: Pt, closed_ok: bool) !Line {
    var line: std.ArrayList(Pt) = .empty;
    try line.append(alloc, v0);
    try used.put(alloc, edgeKey(v0, w0), {});
    var cur = v0;
    var next = w0;
    while (true) {
        try line.append(alloc, next);
        const nb = adj.getPtr(next).?.items;
        if (nb.len != 2) break;
        const other = if (eq(nb[0], cur)) nb[1] else nb[0];
        if (eq(other, v0)) {
            // 回到起点：最后一条边也记为用过，否则从环上别的顶点出发会把这一圈再走一遍。
            try used.put(alloc, edgeKey(next, other), {});
            if (closed_ok) try line.append(alloc, v0);
            break;
        }
        try used.put(alloc, edgeKey(next, other), {});
        cur = next;
        next = other;
    }
    return line.items;
}

/// 多边形或折线的缓冲（距离 d，单位与整数坐标相同）：每个线段一个矩形、转角的外侧一块扇形、
/// 开口的端头加半圆，都是凸多边形，并起来就是缓冲区域。closed 为真时首尾相接（环）。
/// quad_segs 是每个四分之一圆里的段数（GEOS 的默认值是 8）。
pub fn bufferPieces(alloc: Allocator, pts: []const Pt, closed: bool, d: f64, quad_segs: u32) ![]Ring {
    var out: std.ArrayList(Ring) = .empty;
    if (pts.len < 2) return out.items;
    const n = pts.len;
    const count = if (closed) n else n - 1;
    // 每个线段的矩形。
    for (0..count) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % n];
        if (eq(a, b)) continue;
        const dx: f64 = @floatFromInt(b.x - a.x);
        const dy: f64 = @floatFromInt(b.y - a.y);
        const fa: f64 = @floatFromInt(a.x);
        const fa2: f64 = @floatFromInt(a.y);
        const fb: f64 = @floatFromInt(b.x);
        const fb2: f64 = @floatFromInt(b.y);
        const len = std.math.hypot(dx, dy);
        const nx = -dy / len * d;
        const ny = dx / len * d;
        try out.append(alloc, try convex(alloc, &.{ .{ fa + nx, fa2 + ny }, .{ fb + nx, fb2 + ny }, .{ fb - nx, fb2 - ny }, .{ fa - nx, fa2 - ny } }));
    }
    // 转角的扇形。
    const first: usize = if (closed) 0 else 1;
    const last: usize = if (closed) n else n - 1;
    for (first..last) |i| {
        const p = pts[i];
        const prev = pts[(i + n - 1) % n];
        const next = pts[(i + 1) % n];
        if (eq(p, prev) or eq(p, next)) continue;
        const e1 = F{ @floatFromInt(p.x - prev.x), @floatFromInt(p.y - prev.y) };
        const e2 = F{ @floatFromInt(next.x - p.x), @floatFromInt(next.y - p.y) };
        const cr = e1[0] * e2[1] - e1[1] * e2[0];
        const dot = e1[0] * e2[0] + e1[1] * e2[1];
        if (cr == 0 and dot > 0) continue;
        // 外侧的法向：左转时在右边，右转时在左边；掉头时两边各半个圆。
        // 左转：外侧在右边，从 e1 的右法向逆时针转到 e2 的右法向；右转：外侧在左边，从 e2 的左法向转到 e1 的左法向。
        // 法向 (x, y) 的角度是 atan2(y, x)：右法向 (e.y, −e.x)，左法向 (−e.y, e.x)。
        const start = if (cr >= 0) std.math.atan2(-e1[0], e1[1]) else std.math.atan2(e2[0], -e2[1]);
        const sweep = std.math.atan2(@abs(cr), dot);
        try out.append(alloc, try wedge(alloc, p, d, start, sweep, quad_segs));
        if (cr == 0 and dot < 0) try out.append(alloc, try wedge(alloc, p, d, start + std.math.pi, sweep, quad_segs));
    }
    // 开口的端头：半圆。
    if (!closed) {
        const e0 = F{ @floatFromInt(pts[1].x - pts[0].x), @floatFromInt(pts[1].y - pts[0].y) };
        const e1 = F{ @floatFromInt(pts[n - 1].x - pts[n - 2].x), @floatFromInt(pts[n - 1].y - pts[n - 2].y) };
        // 起点：从左法向经过后方转到右法向；终点：从右法向经过前方转到左法向。
        try out.append(alloc, try wedge(alloc, pts[0], d, std.math.atan2(e0[0], -e0[1]), std.math.pi, quad_segs));
        try out.append(alloc, try wedge(alloc, pts[n - 1], d, std.math.atan2(-e1[0], e1[1]), std.math.pi, quad_segs));
    }
    return out.items;
}

/// 以 p 为圆心、从角度 start 起逆时针转 sweep 的一块扇形（圆弧用折线逼近）。
fn wedge(alloc: Allocator, p: Pt, d: f64, start: f64, sweep: f64, quad_segs: u32) !Ring {
    const k: u32 = @max(1, @as(u32, @intFromFloat(@round(sweep / (std.math.pi / 2.0 / @as(f64, @floatFromInt(quad_segs))) + 0.5))));
    var pts: std.ArrayList(F) = .empty;
    try pts.append(alloc, .{ @floatFromInt(p.x), @floatFromInt(p.y) });
    for (0..k + 1) |j| {
        const ang = start + sweep * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(k));
        try pts.append(alloc, .{ @as(f64, @floatFromInt(p.x)) + d * @cos(ang), @as(f64, @floatFromInt(p.y)) + d * @sin(ang) });
    }
    return convex(alloc, pts.items);
}

/// 浮点凸多边形（顶点依次给出）吸附到整数格子并改成逆时针。
fn convex(alloc: Allocator, pts: []const F) !Ring {
    const r = try alloc.alloc(Pt, pts.len);
    for (pts, 0..) |p, i| r[i] = .{ .x = @intFromFloat(@round(p[0])), .y = @intFromFloat(@round(p[1])) };
    if (isCcw(r)) return r;
    std.mem.reverse(Pt, r);
    return r;
}

/// 一个点周围的多边形（缓冲半径 d，单位是浮点坐标；quad_segs 同上），从角度 0 起逆时针。
pub fn circle(alloc: Allocator, c: F, d: f64, quad_segs: u32) !FRing {
    var pts: std.ArrayList(F) = .empty;
    const n = 4 * quad_segs;
    for (0..n) |j| {
        const ang = std.math.pi / 2.0 / @as(f64, @floatFromInt(quad_segs)) * @as(f64, @floatFromInt(j));
        try pts.append(alloc, .{ c[0] + d * @cos(ang), c[1] + d * @sin(ang) });
    }
    return pts.items;
}

fn sq(x: i64, y: i64, w: i64, h: i64) [4]Pt {
    return .{ .{ .x = x, .y = y }, .{ .x = x + w, .y = y }, .{ .x = x + w, .y = y + h }, .{ .x = x, .y = y + h } };
}

fn totalArea(m: Multi) i128 {
    var a: i128 = 0;
    for (m) |p| {
        a += absI(signedArea2(p.outer));
        for (p.holes) |h| a -= absI(signedArea2(h));
    }
    return @divExact(a, 2);
}

test "叠加：并、交、差" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const A = sq(0, 0, 10, 10);
    const B = sq(5, 5, 10, 10);
    const u = try overlay(a, &.{&A}, &.{&B}, .union_);
    try std.testing.expectEqual(@as(usize, 1), u.len);
    try std.testing.expectEqual(@as(i128, 200 - 25), totalArea(u));
    // 交点处的顶点保留（可能是别的区域的结点，去掉会破坏共边的一致）。
    try std.testing.expectEqual(@as(usize, 8), u[0].outer.len);
    const i = try overlay(a, &.{&A}, &.{&B}, .intersection);
    try std.testing.expectEqual(@as(usize, 1), i.len);
    try std.testing.expectEqual(@as(i128, 25), totalArea(i));
    const d = try overlay(a, &.{&A}, &.{&B}, .difference);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqual(@as(i128, 75), totalArea(d));
    try std.testing.expectEqual(@as(usize, 0), d[0].holes.len);
    // 里面的正方形挖成洞
    const H = sq(2, 2, 3, 3);
    const d2 = try overlay(a, &.{&A}, &.{&H}, .difference);
    try std.testing.expectEqual(@as(usize, 1), d2.len);
    try std.testing.expectEqual(@as(usize, 1), d2[0].holes.len);
    try std.testing.expectEqual(@as(i128, 91), totalArea(d2));
    try std.testing.expect(!isCcw(d2[0].holes[0]));
    try std.testing.expect(pointInMulti(d2, .{ .x = 1, .y = 1 }));
    try std.testing.expect(!pointInMulti(d2, .{ .x = 3, .y = 3 }));
    // 有洞的多边形与右上角的正方形求并：正方形只在洞的一角与洞相接，洞保留
    var with_hole: std.ArrayList(Ring) = .empty;
    try with_hole.appendSlice(a, &.{d2[0].outer});
    try with_hole.appendSlice(a, d2[0].holes);
    const uu = try overlay(a, with_hole.items, &.{&B}, .union_);
    try std.testing.expectEqual(@as(i128, 91 + 100 - 25), totalArea(uu));
    try std.testing.expectEqual(@as(usize, 1), uu[0].holes.len);
}

test "叠加：相邻、自交、重复边" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const L = sq(0, 0, 10, 10);
    const R = sq(10, 0, 10, 10);
    const u = try overlay(a, &.{&L}, &.{&R}, .union_);
    try std.testing.expectEqual(@as(usize, 1), u.len);
    // 相接处的端点落在边中，边的两端各多一个点（共线点不去掉，与 GEOS 相同）
    try std.testing.expectEqual(@as(usize, 6), u[0].outer.len);
    try std.testing.expectEqual(@as(i128, 200), totalArea(u));
    const i = try overlay(a, &.{&L}, &.{&R}, .intersection);
    try std.testing.expectEqual(@as(usize, 0), i.len);
    // 蝴蝶结：自交的环规范化成两块
    const bow = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 }, .{ .x = 10, .y = 0 }, .{ .x = 0, .y = 10 } };
    const nb = try overlay(a, &.{&bow}, &.{}, .union_);
    try std.testing.expectEqual(@as(usize, 2), nb.len);
    try std.testing.expectEqual(@as(i128, 50), totalArea(nb));
    // 同一个环给两次：结果不变
    const twice = try overlay(a, &.{ &L, &L }, &.{}, .union_);
    try std.testing.expectEqual(@as(usize, 1), twice.len);
    try std.testing.expectEqual(@as(i128, 100), totalArea(twice));
}

test "线的裁剪与合并" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const A = sq(0, 0, 10, 10);
    const poly = try overlay(a, &.{&A}, &.{}, .union_);
    const line = [_]Pt{ .{ .x = -5, .y = 5 }, .{ .x = 15, .y = 5 } };
    const inside = try clipLines(a, &.{&line}, poly, true);
    try std.testing.expectEqual(@as(usize, 1), inside.len);
    try std.testing.expectEqual(@as(usize, 2), inside[0].len);
    try std.testing.expectEqual(@as(i64, 0), inside[0][0].x);
    try std.testing.expectEqual(@as(i64, 10), inside[0][1].x);
    const outside = try clipLines(a, &.{&line}, poly, false);
    try std.testing.expectEqual(@as(usize, 2), outside.len);
    // 沿着边的线算在里面
    const edge = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 0 } };
    const on_edge = try clipLines(a, &.{&edge}, poly, true);
    try std.testing.expectEqual(@as(usize, 1), on_edge.len);
    // 首尾相接的两条线接成一条；相交的线在交点处断开
    const p1 = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 5, .y = 0 } };
    const p2 = [_]Pt{ .{ .x = 5, .y = 0 }, .{ .x = 10, .y = 0 } };
    const merged = try nodeLines(a, &.{ &p1, &p2 });
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(usize, 3), merged[0].len);
    const v1 = [_]Pt{ .{ .x = 0, .y = 5 }, .{ .x = 10, .y = 5 } };
    const v2 = [_]Pt{ .{ .x = 5, .y = 0 }, .{ .x = 5, .y = 10 } };
    const crossed = try nodeLines(a, &.{ &v1, &v2 });
    try std.testing.expectEqual(@as(usize, 4), crossed.len);
}

test "缓冲" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // 格子要比缓冲距离细得多，圆弧吸附到整数格子上才不走样（实际用时一格是 1e-6 像素）。
    const A = sq(0, 0, 10000, 10000);
    const pieces = try bufferPieces(a, &A, true, 2000, 8);
    var rings: std.ArrayList(Ring) = .empty;
    try rings.append(a, &A);
    for (pieces) |p| try rings.append(a, p);
    const buf = try overlay(a, rings.items, &.{}, .union_);
    try std.testing.expectEqual(@as(usize, 1), buf.len);
    // 面积 = 14×14 减去四个角上方角与圆弧之差（圆弧用 8 段折线逼近，略小于真圆）
    const area: f64 = @as(f64, @floatFromInt(totalArea(buf))) / 1e6;
    try std.testing.expect(@abs(area - (196 - 4 * (4 - std.math.pi))) < 0.1);
    try std.testing.expect(pointInMulti(buf, .{ .x = -1000, .y = 5000 }));
    try std.testing.expect(!pointInMulti(buf, .{ .x = -3000, .y = 5000 }));
    // 一条线段的缓冲：两头是半圆
    const seg = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 10000, .y = 0 } };
    const lp = try bufferPieces(a, &seg, false, 1000, 8);
    const lbuf = try overlay(a, lp, &.{}, .union_);
    const larea: f64 = @as(f64, @floatFromInt(totalArea(lbuf))) / 1e6;
    try std.testing.expect(@abs(larea - (20 + std.math.pi)) < 0.05);
}

test "折线合并：整圈的环只出一次" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // 八边形的八条边，乱序给出：无论从哪个顶点先遇到，都只出一条闭合线
    const P = [_]Pt{ .{ .x = 3, .y = 0 }, .{ .x = 6, .y = 0 }, .{ .x = 9, .y = 3 }, .{ .x = 9, .y = 6 }, .{ .x = 6, .y = 9 }, .{ .x = 3, .y = 9 }, .{ .x = 0, .y = 6 }, .{ .x = 0, .y = 3 } };
    const order = [_]usize{ 5, 2, 7, 0, 3, 6, 1, 4 };
    var ls: std.ArrayList(Line) = .empty;
    for (order) |i| try ls.append(a, try a.dupe(Pt, &.{ P[i], P[(i + 1) % 8] }));
    const m = try nodeLines(a, ls.items);
    try std.testing.expectEqual(@as(usize, 1), m.len);
    try std.testing.expectEqual(@as(usize, 9), m[0].len);
}

test "缓冲：凹角不外凸" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // L 形（逆时针），(10000,10000) 处是凹角
    const L = [_]Pt{ .{ .x = 0, .y = 0 }, .{ .x = 20000, .y = 0 }, .{ .x = 20000, .y = 10000 }, .{ .x = 10000, .y = 10000 }, .{ .x = 10000, .y = 20000 }, .{ .x = 0, .y = 20000 } };
    const pieces = try bufferPieces(a, &L, true, 1000, 8);
    var rings: std.ArrayList(Ring) = .empty;
    try rings.append(a, &L);
    for (pieces) |p| try rings.append(a, p);
    const buf = try overlay(a, rings.items, &.{}, .union_);
    // 凹角外侧 (11500, 11500) 离 L 形约 2121，不应在 1000 的缓冲里
    try std.testing.expect(!pointInMulti(buf, .{ .x = 11500, .y = 11500 }));
    try std.testing.expect(pointInMulti(buf, .{ .x = 10500, .y = 10500 }));
}

test "洞：差与反向的环" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const A = sq(0, 0, 10, 10);
    const Hh = sq(2, 2, 3, 3);
    const d = try overlay(a, &.{&A}, &.{&Hh}, .difference);
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expectEqual(@as(usize, 1), d[0].holes.len);
    try std.testing.expectEqual(@as(i128, 91), totalArea(d));
    // 洞里的岛：差了以后再并回一块小的
    const I = sq(3, 3, 1, 1);
    const u = try overlay(a, try rings2(a, d), &.{&I}, .union_);
    try std.testing.expectEqual(@as(usize, 2), u.len);
    try std.testing.expectEqual(@as(i128, 92), totalArea(u));
}

fn rings2(a: Allocator, m: Multi) ![]Ring {
    var out: std.ArrayList(Ring) = .empty;
    for (m) |p| {
        try out.append(a, p.outer);
        try out.appendSlice(a, p.holes);
    }
    return out.items;
}
