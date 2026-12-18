//! 地图预处理用到的几何操作（原先用 shapely），都建立在 geom.zig 的整数坐标精确叠加上。
//! 每个操作都给出所在的坐标空间（Space：经纬度用 1e-9 度的格子，画面像素用 1e-6 像素的格子）。

const std = @import("std");
const geom = @import("geom.zig");
const Allocator = std.mem.Allocator;

pub const Space = geom.Space;
pub const Pt = geom.Pt;
pub const Ring = geom.Ring;
pub const Poly = geom.Poly;
pub const Multi = geom.Multi;
pub const Line = geom.Line;
pub const F = geom.F;

pub const LL_SPACE = Space{ .scale = 1e9 };
pub const PX_SPACE = Space{ .scale = 1e6 };

// ───────────────────────────── 临时内存 ─────────────────────────────
// 叠加的中间结果（结点、半边、面）比结果大得多：都在临时 arena 里算，只把结果复制到调用方的分配器。

pub fn copyMulti(alloc: Allocator, m: Multi) !Multi {
    const out = try alloc.alloc(Poly, m.len);
    for (m, 0..) |p, i| {
        const hs = try alloc.alloc(Ring, p.holes.len);
        for (p.holes, 0..) |h, j| hs[j] = try alloc.dupe(Pt, h);
        out[i] = .{ .outer = try alloc.dupe(Pt, p.outer), .holes = hs };
    }
    return out;
}

pub fn copyLines(alloc: Allocator, ls: []const Line) ![]Line {
    const out = try alloc.alloc(Line, ls.len);
    for (ls, 0..) |l, i| out[i] = try alloc.dupe(Pt, l);
    return out;
}

pub const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    pub fn init() Scratch {
        return .{ .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    }
    pub fn deinit(s: *Scratch) void {
        s.arena.deinit();
    }
    pub fn a(s: *Scratch) Allocator {
        return s.arena.allocator();
    }
};

fn overlayCopy(alloc: Allocator, x: []const Ring, y: []const Ring, op: geom.Op) !Multi {
    var sc = Scratch.init();
    defer sc.deinit();
    return copyMulti(alloc, try geom.overlay(sc.a(), x, y, op));
}

/// 折线合并（unary_union 加 linemerge）。
pub fn mergeLines(alloc: Allocator, ls: []const Line) ![]Line {
    if (ls.len == 0) return &.{};
    var sc = Scratch.init();
    defer sc.deinit();
    return copyLines(alloc, try geom.nodeLines(sc.a(), ls));
}

/// 一个多边形集合的全部环（外环与洞）。
pub fn rings(alloc: Allocator, m: Multi) ![]Ring {
    var out: std.ArrayList(Ring) = .empty;
    for (m) |p| {
        try out.append(alloc, p.outer);
        try out.appendSlice(alloc, p.holes);
    }
    return out.items;
}

/// 一组浮点环（按非零环绕规则理解，方向随意但一致）→ 规范化的多边形集合（相当于 make_valid）。
pub fn fromFRings(alloc: Allocator, sp: Space, frs: []const []const F) !Multi {
    var rs: std.ArrayList(Ring) = .empty;
    var sc = Scratch.init();
    defer sc.deinit();
    for (frs) |r| {
        if (r.len < 3) continue;
        try rs.append(sc.a(), sp.ring(sc.a(), r));
    }
    return copyMulti(alloc, try geom.overlay(sc.a(), rs.items, &.{}, .union_));
}

pub fn normalize(alloc: Allocator, rs: []const Ring) !Multi {
    return overlayCopy(alloc, rs, &.{}, .union_);
}

pub fn unionAll(alloc: Allocator, ms: []const Multi) !Multi {
    var sc = Scratch.init();
    defer sc.deinit();
    var rs: std.ArrayList(Ring) = .empty;
    for (ms) |m| try rs.appendSlice(sc.a(), try rings(sc.a(), m));
    if (rs.items.len == 0) return &.{};
    return copyMulti(alloc, try geom.overlay(sc.a(), rs.items, &.{}, .union_));
}

pub fn inter(alloc: Allocator, a: Multi, b: Multi) !Multi {
    if (a.len == 0 or b.len == 0) return &.{};
    return overlayCopy(alloc, try rings(alloc, a), try rings(alloc, b), .intersection);
}

pub fn diff(alloc: Allocator, a: Multi, b: Multi) !Multi {
    if (a.len == 0) return &.{};
    if (b.len == 0) return a;
    return overlayCopy(alloc, try rings(alloc, a), try rings(alloc, b), .difference);
}

/// 矩形（逆时针）。
pub fn rect(alloc: Allocator, sp: Space, x0: f64, y0: f64, x1: f64, y1: f64) !Multi {
    const r = try alloc.alloc(Pt, 4);
    r[0] = sp.pt(.{ x0, y0 });
    r[1] = sp.pt(.{ x1, y0 });
    r[2] = sp.pt(.{ x1, y1 });
    r[3] = sp.pt(.{ x0, y1 });
    const ps = try alloc.alloc(Poly, 1);
    ps[0] = .{ .outer = r, .holes = &.{} };
    return ps;
}

pub fn ringArea(sp: Space, r: Ring) f64 {
    return @as(f64, @floatFromInt(geom.absI(geom.signedArea2(r)))) / 2.0 / (sp.scale * sp.scale);
}

pub fn polyArea(sp: Space, p: Poly) f64 {
    var a = ringArea(sp, p.outer);
    for (p.holes) |h| a -= ringArea(sp, h);
    return a;
}

pub fn area(sp: Space, m: Multi) f64 {
    var a: f64 = 0;
    for (m) |p| a += polyArea(sp, p);
    return a;
}

/// 只留面积大于 min（strict 为假时是不小于）的多边形。
pub fn filterArea(alloc: Allocator, sp: Space, m: Multi, min: f64, strict: bool) !Multi {
    var out: std.ArrayList(Poly) = .empty;
    for (m) |p| {
        const a = polyArea(sp, p);
        if (if (strict) a > min else a >= min) try out.append(alloc, p);
    }
    return out.items;
}

/// 多边形的缓冲（距离 d 为正，quad_segs 是四分之一圆的段数；shapely 默认 16，这里按调用方给）：
/// 多边形本身并上各条边的缓冲片段。
pub fn buffer(alloc: Allocator, sp: Space, m: Multi, d: f64, quad_segs: u32) !Multi {
    var sc = Scratch.init();
    defer sc.deinit();
    const t = sc.a();
    var rs: std.ArrayList(Ring) = .empty;
    const di = d * sp.scale;
    for (m) |p| {
        try rs.append(t, p.outer);
        try rs.appendSlice(t, p.holes);
        try rs.appendSlice(t, try geom.bufferPieces(t, p.outer, true, di, quad_segs));
        for (p.holes) |h| try rs.appendSlice(t, try geom.bufferPieces(t, h, true, di, quad_segs));
    }
    if (rs.items.len == 0) return &.{};
    return copyMulti(alloc, try geom.overlay(t, rs.items, &.{}, .union_));
}

/// 折线的缓冲。
pub fn bufferLines(alloc: Allocator, sp: Space, lines: []const Line, d: f64, quad_segs: u32) !Multi {
    var sc = Scratch.init();
    defer sc.deinit();
    const t = sc.a();
    var rs: std.ArrayList(Ring) = .empty;
    const di = d * sp.scale;
    for (lines) |l| try rs.appendSlice(t, try geom.bufferPieces(t, l, false, di, quad_segs));
    if (rs.items.len == 0) return &.{};
    return copyMulti(alloc, try geom.overlay(t, rs.items, &.{}, .union_));
}

/// 边界：每个环一条首尾相接的折线。
pub fn boundary(alloc: Allocator, m: Multi) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    for (try rings(alloc, m)) |r| {
        if (r.len < 2) continue;
        const l = try alloc.alloc(Pt, r.len + 1);
        @memcpy(l[0..r.len], r);
        l[r.len] = r[0];
        try out.append(alloc, l);
    }
    return out.items;
}

pub fn linesInside(alloc: Allocator, lines: []const Line, m: Multi) ![]Line {
    if (lines.len == 0 or m.len == 0) return &.{};
    var sc = Scratch.init();
    defer sc.deinit();
    return copyLines(alloc, try geom.clipLines(sc.a(), lines, m, true));
}

pub fn linesOutside(alloc: Allocator, lines: []const Line, m: Multi) ![]Line {
    if (lines.len == 0) return &.{};
    if (m.len == 0) return lines;
    var sc = Scratch.init();
    defer sc.deinit();
    return copyLines(alloc, try geom.clipLines(sc.a(), lines, m, false));
}

pub fn lineLength(sp: Space, l: Line) f64 {
    var s: f64 = 0;
    for (l[1..], 0..) |q, i| {
        const p = l[i];
        const dx: f64 = @floatFromInt(q.x - p.x);
        const dy: f64 = @floatFromInt(q.y - p.y);
        s += std.math.hypot(dx, dy);
    }
    return s / sp.scale;
}

pub fn linesLength(sp: Space, ls: []const Line) f64 {
    var s: f64 = 0;
    for (ls) |l| s += lineLength(sp, l);
    return s;
}

pub fn containsPt(sp: Space, m: Multi, p: F) bool {
    return geom.pointInMulti(m, sp.pt(p));
}

pub fn polyContainsPt(sp: Space, p: Poly, q: F) bool {
    return geom.pointInPoly(p, sp.pt(q));
}

pub fn toFMulti(alloc: Allocator, sp: Space, m: Multi) !geom.FMulti {
    const out = try alloc.alloc(geom.FPoly, m.len);
    for (m, 0..) |p, i| {
        const hs = try alloc.alloc(geom.FRing, p.holes.len);
        for (p.holes, 0..) |h, j| hs[j] = sp.fring(alloc, h);
        out[i] = .{ .outer = sp.fring(alloc, p.outer), .holes = hs };
    }
    return out;
}

pub fn distance(alloc: Allocator, sp: Space, p: F, m: Multi) !f64 {
    if (m.len == 0) return std.math.inf(f64);
    if (containsPt(sp, m, p)) return 0;
    return geom.fDistanceToMulti(p, try toFMulti(alloc, sp, m));
}

/// 多边形的一个内点（shapely 的 representative_point 的作用：一定落在多边形里）。
pub fn repPoint(sp: Space, alloc: Allocator, p: Poly) F {
    const r = sp.fring(alloc, p.outer);
    const c = geom.fInteriorPoint(r);
    if (geom.pointInPoly(p, sp.pt(c))) return c;
    return r[0];
}

pub fn bboxF(sp: Space, m: Multi) [4]f64 {
    var b = geom.BBox{};
    for (m) |p| for (p.outer) |q| b.add(q);
    if (!b.valid()) return .{ 0, 0, 0, 0 };
    return .{ sp.toF(b.x0), sp.toF(b.y0), sp.toF(b.x1), sp.toF(b.y1) };
}

/// shapely.segmentize：每段长于 max 的线段等分成 ceil(长度/max) 段。
pub fn segmentize(alloc: Allocator, r: []const F, closed: bool, max: f64) ![]F {
    var out: std.ArrayList(F) = .empty;
    const n = r.len;
    const count = if (closed) n else n - 1;
    for (0..count) |i| {
        const a = r[i];
        const b = r[(i + 1) % n];
        try out.append(alloc, a);
        const len = std.math.hypot(b[0] - a[0], b[1] - a[1]);
        if (len > max) {
            const k: usize = @intFromFloat(@ceil(len / max));
            for (1..k) |j| {
                const t = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(k));
                try out.append(alloc, .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t });
            }
        }
    }
    if (!closed) try out.append(alloc, r[n - 1]);
    return out.items;
}

/// 道格拉斯—普克（折线，首尾保留）。
pub fn dpLine(alloc: Allocator, sp: Space, l: Line, tol: f64) !Line {
    if (l.len < 3) return l;
    const keep = try alloc.alloc(bool, l.len);
    @memset(keep, false);
    keep[0] = true;
    keep[l.len - 1] = true;
    try dpRec(sp, l, 0, l.len - 1, tol * sp.scale, keep);
    var out: std.ArrayList(Pt) = .empty;
    for (l, 0..) |p, i| if (keep[i]) try out.append(alloc, p);
    return out.items;
}

fn dpRec(sp: Space, l: Line, lo: usize, hi: usize, tol: f64, keep: []bool) !void {
    _ = sp;
    if (hi <= lo + 1) return;
    const a = l[lo];
    const b = l[hi];
    const dx: f64 = @floatFromInt(b.x - a.x);
    const dy: f64 = @floatFromInt(b.y - a.y);
    const len = std.math.hypot(dx, dy);
    var best: f64 = -1;
    var idx: usize = lo;
    for (lo + 1..hi) |i| {
        const p = l[i];
        const px: f64 = @floatFromInt(p.x - a.x);
        const py: f64 = @floatFromInt(p.y - a.y);
        const d = if (len == 0) std.math.hypot(px, py) else @abs(dy * px - dx * py) / len;
        if (d > best) {
            best = d;
            idx = i;
        }
    }
    if (best <= tol) return;
    keep[idx] = true;
    try dpRec(.{ .scale = 1 }, l, lo, idx, tol, keep);
    try dpRec(.{ .scale = 1 }, l, idx, hi, tol, keep);
}

/// 多边形逐环简化（环用两段折线做道格拉斯—普克），简化后再规范化。
pub fn simplifyPolys(alloc: Allocator, sp: Space, m: Multi, tol: f64) !Multi {
    var rs: std.ArrayList(Ring) = .empty;
    for (try rings(alloc, m)) |r| {
        if (r.len < 4) {
            try rs.append(alloc, r);
            continue;
        }
        // 从离起点最远的点切成两段。
        var far: usize = 0;
        var best: i128 = -1;
        for (r, 0..) |p, i| {
            const dx = @as(i128, p.x) - r[0].x;
            const dy = @as(i128, p.y) - r[0].y;
            if (dx * dx + dy * dy > best) {
                best = dx * dx + dy * dy;
                far = i;
            }
        }
        const s1 = try dpLine(alloc, sp, r[0 .. far + 1], tol);
        const tail = try alloc.alloc(Pt, r.len - far + 1);
        @memcpy(tail[0 .. r.len - far], r[far..]);
        tail[r.len - far] = r[0];
        const s2 = try dpLine(alloc, sp, tail, tol);
        var out: std.ArrayList(Pt) = .empty;
        try out.appendSlice(alloc, s1[0 .. s1.len - 1]);
        try out.appendSlice(alloc, s2[0 .. s2.len - 1]);
        if (out.items.len >= 3) try rs.append(alloc, out.items);
    }
    if (rs.items.len == 0) return &.{};
    return normalize(alloc, rs.items);
}
