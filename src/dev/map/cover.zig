//! 拓扑一致的覆盖式简化（原先用 shapely.coverage_simplify）：几个区域拼成的覆盖，共有的边两侧同样简化，
//! 不会出缝或重叠。
//!
//! 做法：所有区域的环拼成一张图；度数不是 2 的顶点（三个以上区域交汇、边界线分岔处）是结点，结点之间的
//! 顶点串是一条“边链”，整圈没有结点的环取最小的顶点作结点。每条边链用 Visvalingam–Whyatt 算法简化：反复去掉
//! 有效面积（与前后两点围成的三角形面积）最小的顶点，直到最小的不小于 容差²（与 GEOS 的 TPVW 相同）；去掉之前
//! 查这个三角形里（含边上）有没有别的顶点，有就不去（保持拓扑，不让边链互相穿过）。闭合的边链至少留三个点。
//! 一个顶点只属于一条边链（结点都保留），所以按“删掉的顶点”逐环过滤，共有的边两侧自然一致。

const std = @import("std");
const geom = @import("geom.zig");
const fgeo = @import("fgeo.zig");
const Allocator = std.mem.Allocator;
const Pt = geom.Pt;
const Ring = geom.Ring;
const Multi = geom.Multi;

const PtCtx = struct {
    pub fn hash(_: PtCtx, k: Pt) u64 {
        var h = std.hash.Wyhash.init(0x51ed);
        h.update(std.mem.asBytes(&k.x));
        h.update(std.mem.asBytes(&k.y));
        return h.final();
    }
    pub fn eql(_: PtCtx, a: Pt, b: Pt) bool {
        return geom.eq(a, b);
    }
};
const PtSet = std.HashMapUnmanaged(Pt, void, PtCtx, 80);

const Nb = struct { items: [4]Pt = undefined, n: u8 = 0, extra: bool = false };

fn addNb(alloc: Allocator, adj: *std.HashMapUnmanaged(Pt, Nb, PtCtx, 80), v: Pt, w: Pt) !void {
    const gop = try adj.getOrPut(alloc, v);
    if (!gop.found_existing) gop.value_ptr.* = .{};
    const nb = gop.value_ptr;
    for (nb.items[0..nb.n]) |q| if (geom.eq(q, w)) return;
    if (nb.n < 4) {
        nb.items[nb.n] = w;
        nb.n += 1;
    } else nb.extra = true;
}

fn degree(nb: Nb) usize {
    return if (nb.extra) 5 else nb.n;
}

/// 顶点的网格索引（查三角形里有没有别的顶点）。
const Grid = struct {
    cell: i64,
    map: std.AutoHashMapUnmanaged([2]i64, std.ArrayList(Pt)) = .{},

    fn key(g: *const Grid, p: Pt) [2]i64 {
        return .{ @divFloor(p.x, g.cell), @divFloor(p.y, g.cell) };
    }

    fn add(g: *Grid, alloc: Allocator, p: Pt) !void {
        const gop = try g.map.getOrPut(alloc, g.key(p));
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(alloc, p);
    }

    /// 三角形 (a, v, b) 里（含边上）有没有 a、v、b 以外、没被删掉的顶点。
    fn blocked(g: *const Grid, removed: *const PtSet, a: Pt, v: Pt, b: Pt) bool {
        const x0 = @min(a.x, @min(v.x, b.x));
        const x1 = @max(a.x, @max(v.x, b.x));
        const y0 = @min(a.y, @min(v.y, b.y));
        const y1 = @max(a.y, @max(v.y, b.y));
        const k0 = g.key(.{ .x = x0, .y = y0 });
        const k1 = g.key(.{ .x = x1, .y = y1 });
        const orient = geom.cross(a, v, b);
        if (orient == 0) return false; // 共线，去掉不改变形状
        var cx = k0[0];
        while (cx <= k1[0]) : (cx += 1) {
            var cy = k0[1];
            while (cy <= k1[1]) : (cy += 1) {
                const list = g.map.get(.{ cx, cy }) orelse continue;
                for (list.items) |q| {
                    if (q.x < x0 or q.x > x1 or q.y < y0 or q.y > y1) continue;
                    if (geom.eq(q, a) or geom.eq(q, v) or geom.eq(q, b)) continue;
                    if (removed.contains(q)) continue;
                    const s1 = geom.cross(a, v, q);
                    const s2 = geom.cross(v, b, q);
                    const s3 = geom.cross(b, a, q);
                    if (orient > 0) {
                        if (s1 >= 0 and s2 >= 0 and s3 >= 0) return true;
                    } else if (s1 <= 0 and s2 <= 0 and s3 <= 0) return true;
                }
            }
        }
        return false;
    }
};

const Cand = struct { area: f64, i: u32, ver: u32 };
fn candOrder(_: void, a: Cand, b: Cand) std.math.Order {
    if (a.area < b.area) return .lt;
    if (a.area > b.area) return .gt;
    return std.math.order(a.i, b.i);
}

/// 一条边链（首尾固定；closed 时首尾是同一个结点）的 VW 简化，删掉的顶点记进 removed。
fn simplifyChain(alloc: Allocator, chain: []const Pt, closed: bool, thr: f64, grid: *const Grid, removed: *PtSet) !void {
    const n = chain.len;
    if (n < 3) return;
    const prev = try alloc.alloc(u32, n);
    const next = try alloc.alloc(u32, n);
    const ver = try alloc.alloc(u32, n);
    const alive = try alloc.alloc(bool, n);
    for (0..n) |i| {
        prev[i] = if (i == 0) 0 else @intCast(i - 1);
        next[i] = if (i == n - 1) @intCast(n - 1) else @intCast(i + 1);
        ver[i] = 0;
        alive[i] = true;
    }
    var count: usize = if (closed) n - 1 else n; // 闭合时首尾是同一个点
    const min_count: usize = if (closed) 3 else 2;
    var pq = std.PriorityQueue(Cand, void, candOrder).initContext({});
    const areaOf = struct {
        fn f(c: []const Pt, p: []const u32, nx: []const u32, i: usize) f64 {
            const a = c[p[i]];
            const b = c[nx[i]];
            return @as(f64, @floatFromInt(geom.absI(geom.cross(a, c[i], b)))) / 2.0;
        }
    }.f;
    for (1..n - 1) |i| try pq.push(alloc, .{ .area = areaOf(chain, prev, next, i), .i = @intCast(i), .ver = 0 });
    while (pq.pop()) |c| {
        if (!alive[c.i] or c.ver != ver[c.i]) continue;
        if (c.area >= thr) break;
        if (count <= min_count) break;
        const i = c.i;
        if (grid.blocked(removed, chain[prev[i]], chain[i], chain[next[i]])) continue; // 等邻点变了再看
        alive[i] = false;
        try removed.put(alloc, chain[i], {});
        count -= 1;
        const p = prev[i];
        const q = next[i];
        next[p] = q;
        prev[q] = p;
        for ([_]u32{ p, q }) |j| {
            if (j == 0 or j == n - 1) continue;
            ver[j] += 1;
            try pq.push(alloc, .{ .area = areaOf(chain, prev, next, j), .i = j, .ver = ver[j] });
        }
    }
}

/// 覆盖式简化：输入各区域（像素空间的整数多边形），返回简化后的（顺序相同）。
pub fn simplify(alloc: Allocator, sp: fgeo.Space, regions: []const Multi, tol: f64) ![]Multi {
    // 1. 图：顶点 → 邻点。
    var adj = std.HashMapUnmanaged(Pt, Nb, PtCtx, 80){};
    var order: std.ArrayList(Pt) = .empty;
    for (regions) |m| for (try fgeo.rings(alloc, m)) |r| {
        for (r, 0..) |p, i| {
            const q = r[(i + 1) % r.len];
            if (geom.eq(p, q)) continue;
            if (!adj.contains(p)) try order.append(alloc, p);
            try addNb(alloc, &adj, p, q);
            if (!adj.contains(q)) try order.append(alloc, q);
            try addNb(alloc, &adj, q, p);
        }
    };
    // 2. 网格索引。
    const cell: i64 = @max(1, @as(i64, @intFromFloat(tol * sp.scale * 4)));
    var grid = Grid{ .cell = cell };
    for (order.items) |p| try grid.add(alloc, p);
    // 3. 边链：从结点出发，走到下一个结点。
    var removed = PtSet{};
    var used = std.AutoHashMapUnmanaged([4]i64, void){};
    const thr = tol * tol * sp.scale * sp.scale;
    const ekey = struct {
        fn f(a: Pt, b: Pt) [4]i64 {
            return if (geom.less(a, b)) .{ a.x, a.y, b.x, b.y } else .{ b.x, b.y, a.x, a.y };
        }
    }.f;
    var nodes = PtSet{};
    for (order.items) |v| {
        if (degree(adj.get(v).?) != 2) try nodes.put(alloc, v, {});
    }
    // 整圈没有结点的环：取最小的顶点作结点。
    for (order.items) |v| {
        if (nodes.contains(v)) continue;
        // 沿环走一圈（只在第一次遇到时做）。
        const nb0 = adj.get(v).?;
        if (used.contains(ekey(v, nb0.items[0]))) continue;
        var min = v;
        var cur = v;
        var nxt = nb0.items[0];
        var hit_node = false;
        var steps: usize = 0;
        while (!geom.eq(nxt, v)) : (steps += 1) {
            if (nodes.contains(nxt)) {
                hit_node = true;
                break;
            }
            if (geom.less(nxt, min)) min = nxt;
            const nb = adj.get(nxt).?;
            const other = if (geom.eq(nb.items[0], cur)) nb.items[1] else nb.items[0];
            cur = nxt;
            nxt = other;
            if (steps > order.items.len) break;
        }
        if (!hit_node) try nodes.put(alloc, min, {});
    }
    for (order.items) |v| {
        if (!nodes.contains(v)) continue;
        const nb = adj.get(v).?;
        for (nb.items[0..nb.n]) |w0| {
            if (used.contains(ekey(v, w0))) continue;
            var chain: std.ArrayList(Pt) = .empty;
            try chain.append(alloc, v);
            try used.put(alloc, ekey(v, w0), {});
            var cur = v;
            var nxt = w0;
            while (true) {
                try chain.append(alloc, nxt);
                if (nodes.contains(nxt)) break;
                const nb2 = adj.get(nxt).?;
                const other = if (geom.eq(nb2.items[0], cur)) nb2.items[1] else nb2.items[0];
                try used.put(alloc, ekey(nxt, other), {});
                cur = nxt;
                nxt = other;
            }
            const closed = geom.eq(chain.items[0], chain.items[chain.items.len - 1]);
            try simplifyChain(alloc, chain.items, closed, thr, &grid, &removed);
        }
    }
    // 4. 逐环去掉删掉的顶点，再规范化。
    const out = try alloc.alloc(Multi, regions.len);
    for (regions, 0..) |m, ri| {
        var rs: std.ArrayList(Ring) = .empty;
        for (try fgeo.rings(alloc, m)) |r| {
            var kept: std.ArrayList(Pt) = .empty;
            for (r) |p| if (!removed.contains(p)) try kept.append(alloc, p);
            if (kept.items.len >= 3) try rs.append(alloc, kept.items);
        }
        out[ri] = if (rs.items.len == 0) &.{} else try fgeo.normalize(alloc, rs.items);
    }
    return out;
}
