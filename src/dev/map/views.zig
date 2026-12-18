//! 生成 data/map/views/<视野>.json（原先的 data/map/prep/build_views.py，不再依赖 shapely 与 pyproj）。
//!
//!   zzdev map-views [输出目录] [视野…]      原始数据目录取环境变量 MAPSRC（默认 data/map/src）
//!
//! 步骤与原版相同：读 Natural Earth（中国视角）→ 黄岩岛并入中国、分出中国台湾、南千岛群岛改划、补小岛、
//! 克什米尔单独成区 → 每个视野：定投影、取数据窗口、投影并裁到画面 → 覆盖式简化（共边两侧一致）→ 去碎片、
//! 重要岛屿补点 → 国界与各类界线、海岸线、停火线、断续线 → 克什米尔色带 → 注记与核对点 → 附图 → 写 JSON
//! （数字的写法与 Python 的 json.dumps 相同）。文件超过 420 KB 时放大简化容差重来。
//!
//! 与原版的不同（几何算法换了，坐标不能逐字节相同，形状一致）：
//! - 覆盖式简化：原版是 GEOS 的 coverage_simplify，这里是 cover.zig（同样的 VW 面积阈值与拓扑检查）。
//! - 两区共有的界线：原版取“一区边界落在另一区 0.35 像素缓冲区里的部分”，这里直接取两区共有的边（覆盖是
//!   精确拼合的，两者相同；只是原版会把相距不到 0.35 像素、并不相接的岸线也算作界线）。
//! - 投影的独立核对：原版用 pyproj 核对单位球公式；这里的公式与 zz 的 mapview.zig、map-preview 的独立实现互相核对。

const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const sys = @import("../../sys.zig");
const geom = @import("geom.zig");
const fgeo = @import("fgeo.zig");
const cover = @import("cover.zig");
const shp = @import("shp.zig");
const compat = @import("compat.zig");
const names = @import("names.zig");
const C = @import("views_config.zig");
const proj_mod = @import("proj.zig");
const Projection = proj_mod.Projection;
const Allocator = std.mem.Allocator;
const Multi = geom.Multi;
const Line = geom.Line;
const Pt = geom.Pt;
const F = geom.F;
const LL = fgeo.LL_SPACE;
const PX = fgeo.PX_SPACE;
const W = proj_mod.W;
const H = proj_mod.H;

const R_EARTH = 6371008.8;
/// 名义比例尺的假设：1920 像素宽的画面在屏幕上约 0.5 米宽
const SCREEN_M = 0.5;

// ───────────────────────────── 1. 全球区域（经纬度） ─────────────────────────────

const Region = struct { id: []const u8, name: []const u8, parent: ?[]const u8, geom: Multi, label: C.LL };

const World = struct {
    regs: std.ArrayList(Region),
    k_in: Multi,
    k_pk: Multi,
    loc: []const Line,
    dashes: []const []const Line,

    fn get(w: *World, id: []const u8) ?*Region {
        for (w.regs.items) |*r| if (std.mem.eql(u8, r.id, id)) return r;
        return null;
    }
};

fn zhName(a3: []const u8, ne: []const u8) []const u8 {
    for (names.name_override) |p| if (std.mem.eql(u8, p[0], a3)) return p[1];
    return if (ne.len > 0) ne else a3;
}

fn parentOf(a3: []const u8) ?[]const u8 {
    for (names.parent) |p| if (std.mem.eql(u8, p[0], a3)) return p[1];
    return null;
}

fn loadTable(io: std.Io, a: Allocator, src: []const u8, name: []const u8) !shp.Table {
    const shp_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}.shp", .{ src, name, name });
    const dbf_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}.dbf", .{ src, name, name });
    const shp_bytes = sys.readFile(io, a, shp_path, 1 << 30) catch |e| {
        std.debug.print("读不了 {s}：{s}（原始数据目录用环境变量 MAPSRC 指定）\n", .{ shp_path, @errorName(e) });
        return e;
    };
    const dbf_bytes = try sys.readFile(io, a, dbf_path, 1 << 30);
    return shp.parse(a, shp_bytes, dbf_bytes);
}

/// 多边形要素 → 规范化的多边形集合（相当于 shapely.make_valid）。
fn shapePoly(a: Allocator, s: shp.Shape) !Multi {
    var rs: std.ArrayList([]const F) = .empty;
    for (s.parts) |part| {
        var r = part;
        if (r.len > 1 and r[0][0] == r[r.len - 1][0] and r[0][1] == r[r.len - 1][1]) r = r[0 .. r.len - 1];
        try rs.append(a, r);
    }
    return fgeo.fromFRings(a, LL, rs.items);
}

fn shapeLines(a: Allocator, s: shp.Shape) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    for (s.parts) |part| {
        if (part.len < 2) continue;
        const l = try a.alloc(Pt, part.len);
        for (part, 0..) |p, i| l[i] = LL.pt(p);
        try out.append(a, l);
    }
    return out.items;
}

fn polysOf(a: Allocator, m: Multi) ![]Multi {
    const out = try a.alloc(Multi, m.len);
    for (m, 0..) |_, i| out[i] = m[i .. i + 1];
    return out;
}

fn loadWorld(io: std.Io, a: Allocator, src: []const u8) !World {
    var w = World{ .regs = .empty, .k_in = &.{}, .k_pk = &.{}, .loc = &.{}, .dashes = &.{} };
    const t = try loadTable(io, a, src, "ne_10m_admin_0_countries_chn");
    const c_a3 = t.col("ADM0_A3").?;
    const c_zh = t.col("NAME_ZH").?;
    const c_lx = t.col("LABEL_X").?;
    const c_ly = t.col("LABEL_Y").?;
    for (t.shapes, t.records) |s, rec| {
        if (s.kind == .null_) continue;
        const a3 = rec[c_a3].str();
        const g = try shapePoly(a, s);
        const label = C.labelPoint(a3) orelse C.LL{ rec[c_lx].num() orelse 0, rec[c_ly].num() orelse 0 };
        const reg = Region{ .id = a3, .name = zhName(a3, rec[c_zh].str()), .parent = parentOf(a3), .geom = g, .label = label };
        if (w.get(a3)) |old| old.* = reg else try w.regs.append(a, reg);
    }
    var dis = std.StringHashMap(Multi).init(a);
    {
        const d = try loadTable(io, a, src, "ne_10m_admin_0_disputed_areas");
        const c_brk = d.col("BRK_NAME").?;
        for (d.shapes, d.records) |s, rec| {
            if (s.kind == .null_) continue;
            try dis.put(rec[c_brk].str(), try shapePoly(a, s));
        }
    }
    const disOf = struct {
        fn f(m: *std.StringHashMap(Multi), k: []const u8) !Multi {
            return m.get(k) orelse {
                std.debug.print("争议区数据里没有 {s}\n", .{k});
                return error.MissingData;
            };
        }
    }.f;

    // 黄岩岛：Natural Earth 中国视角数据里是单独的“Scarborough Reef”，并入中国。
    {
        var idx: usize = 0;
        for (w.regs.items, 0..) |r, i| if (std.mem.eql(u8, r.id, "SCR")) {
            idx = i;
        };
        const scr = w.regs.orderedRemove(idx);
        const chn = w.get("CHN").?;
        chn.geom = try fgeo.unionAll(a, &.{ chn.geom, scr.geom });
        log("黄岩岛（Scarborough Reef）并入中国", .{});
    }
    // 台湾省：中国视角数据里台湾已并入中国；按 Natural Earth 的台湾范围分出“中国台湾”（中国的下级区域）。
    // 金门、马祖、乌丘在行政上属福建省，留在“中国”；钓鱼岛及其附属岛屿属台湾省宜兰县，归“中国台湾”。
    {
        const tw_area = try fgeo.buffer(a, LL, try disOf(&dis, "Taiwan"), 0.02, 8);
        const exclude = try fgeo.unionAll(a, &.{ try fgeo.rect(a, LL, 117.0, 23.0, 119.2, 27.0), try fgeo.rect(a, LL, 119.8, 25.85, 120.7, 26.6), try fgeo.rect(a, LL, 119.3, 24.8, 119.6, 25.2) });
        const diaoyu = [4]f64{ 123.3, 25.6, 124.7, 26.05 };
        const chn = w.get("CHN").?;
        var china: std.ArrayList(geom.Poly) = .empty;
        var taiwan: std.ArrayList(geom.Poly) = .empty;
        for (chn.geom) |p| {
            const rp = fgeo.repPoint(LL, a, p);
            const in_diaoyu = rp[0] > diaoyu[0] and rp[0] < diaoyu[2] and rp[1] > diaoyu[1] and rp[1] < diaoyu[3];
            if (in_diaoyu or (fgeo.containsPt(LL, tw_area, rp) and !fgeo.containsPt(LL, exclude, rp))) try taiwan.append(a, p) else try china.append(a, p);
        }
        chn.geom = china.items;
        try w.regs.append(a, .{ .id = "TWN", .name = zhName("TWN", ""), .parent = "CHN", .geom = taiwan.items, .label = C.labelPoint("TWN").? });
        log("从中国分出中国台湾：{d} 个多边形", .{taiwan.items.len});
    }
    // 南千岛群岛（日称“北方四岛”）：Natural Earth 中国视角数据划给日本；按实际管辖改划俄罗斯（待人工比对）。
    {
        const kuril = try fgeo.buffer(a, LL, try disOf(&dis, "Kuril Is."), 0.02, 8);
        const jpn = w.get("JPN").?;
        var keep: std.ArrayList(geom.Poly) = .empty;
        var moved: std.ArrayList(geom.Poly) = .empty;
        for (jpn.geom) |p| {
            if (fgeo.containsPt(LL, kuril, fgeo.repPoint(LL, a, p))) try moved.append(a, p) else try keep.append(a, p);
        }
        jpn.geom = keep.items;
        const rus = w.get("RUS").?;
        rus.geom = try fgeo.unionAll(a, &.{ rus.geom, moved.items });
        log("南千岛群岛 {d} 个多边形从日本改划俄罗斯", .{moved.items.len});
    }
    // 补 Natural Earth 缺的小岛
    for (C.EXTRA_ISLANDS) |e| {
        const r = w.get(e.rid).?;
        if (try fgeo.distance(a, LL, .{ e.lon, e.lat }, r.geom) > e.r) {
            const circ = try fgeo.fromFRings(a, LL, &.{try geom.circle(a, .{ e.lon, e.lat }, e.r, 8)});
            r.geom = try fgeo.unionAll(a, &.{ r.geom, circ });
            log("补画 {s}（{d}, {d}）并入 {s}", .{ e.name, e.lon, e.lat, e.rid });
        }
    }
    // 克什米尔：从印度、巴基斯坦中分出，单独成区（分国设色时不着色）。
    {
        const ind = w.get("IND").?;
        const pak = w.get("PAK").?;
        var k_in = try fgeo.inter(a, ind.geom, try fgeo.unionAll(a, &.{ try disOf(&dis, "Jammu and Kashmir"), try disOf(&dis, "Siachen Glacier") }));
        var k_pk = try fgeo.inter(a, pak.geom, try fgeo.unionAll(a, &.{ try disOf(&dis, "Gilgit-Baltistan"), try disOf(&dis, "Azad Kashmir") }));
        k_in = try fgeo.filterArea(a, LL, k_in, 1e-4, true);
        k_pk = try fgeo.filterArea(a, LL, k_pk, 1e-4, true);
        ind.geom = try fgeo.filterArea(a, LL, try fgeo.diff(a, ind.geom, k_in), 1e-6, true);
        pak.geom = try fgeo.filterArea(a, LL, try fgeo.diff(a, pak.geom, k_pk), 1e-6, true);
        try w.regs.append(a, .{ .id = "KAS", .name = zhName("KAS", ""), .parent = null, .geom = try fgeo.unionAll(a, &.{ k_in, k_pk }), .label = C.labelPoint("KAS").? });
        log("克什米尔从印度、巴基斯坦分出，单独成区", .{});
        // 印巴停火线：两控制区的分界
        const near = try fgeo.buffer(a, LL, k_pk, 0.003, 8);
        w.loc = try fgeo.mergeLines(a, try fgeo.linesInside(a, try fgeo.boundary(a, k_in), near));
        w.k_in = k_in;
        w.k_pk = k_pk;
    }
    // 断续线：Natural Earth 中国视角的南海九段 + 自行估绘的东海有关线段
    {
        const d = try loadTable(io, a, src, "ne_10m_admin_0_boundary_lines_maritime_indicator_chn");
        var dashes: std.ArrayList([]const Line) = .empty;
        for (d.shapes) |s| {
            if (s.kind == .null_) continue;
            try dashes.append(a, try shapeLines(a, s));
        }
        const east = try a.alloc(Pt, C.EAST_DASH.len);
        for (C.EAST_DASH, 0..) |p, i| east[i] = LL.pt(p);
        const one = try a.alloc(Line, 1);
        one[0] = east;
        try dashes.append(a, one);
        w.dashes = dashes.items;
    }
    return w;
}

var debug = false;

fn now() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

fn log(comptime f: []const u8, args: anytype) void {
    std.debug.print("· " ++ f ++ "\n", args);
}

// ───────────────────────────── 2. 投影与裁剪 ─────────────────────────────

fn pyRoundInt(x: f64) f64 {
    return @floatFromInt(compat.roundInt(x));
}

const RelPart = struct { m: Multi, shift: f64 };

/// 按切割经线（中央经线 +180°）切开，平移成经差坐标 (Δλ, φ)。
fn toRelBoxes(lon0: f64) [2]?[3]f64 {
    const cut = proj_mod.pymod(lon0 + 180.0 + 180.0, 360.0) - 180.0;
    var out: [2]?[3]f64 = .{ null, null };
    const pairs = [2][2]f64{ .{ -180.0, cut }, .{ cut, 180.0 } };
    for (pairs, 0..) |pr, i| {
        if (pr[1] - pr[0] < 1e-9) continue;
        const shift = -360.0 * pyRoundInt(((pr[0] + pr[1]) / 2 - lon0) / 360.0);
        out[i] = .{ pr[0], pr[1], shift };
    }
    return out;
}

fn translate(a: Allocator, m: Multi, dx: i64) !Multi {
    const out = try a.alloc(geom.Poly, m.len);
    for (m, 0..) |p, i| {
        const sh = struct {
            fn r(al: Allocator, ring: geom.Ring, d: i64) !geom.Ring {
                const q = try al.alloc(Pt, ring.len);
                for (ring, 0..) |v, j| q[j] = .{ .x = v.x + d, .y = v.y };
                return q;
            }
        }.r;
        const hs = try a.alloc(geom.Ring, p.holes.len);
        for (p.holes, 0..) |h, j| hs[j] = try sh(a, h, dx);
        out[i] = .{ .outer = try sh(a, p.outer, dx), .holes = hs };
    }
    return out;
}

fn translateLines(a: Allocator, ls: []const Line, dx: i64) ![]Line {
    const out = try a.alloc(Line, ls.len);
    for (ls, 0..) |l, i| {
        const q = try a.alloc(Pt, l.len);
        for (l, 0..) |v, j| q[j] = .{ .x = v.x + dx, .y = v.y };
        out[i] = q;
    }
    return out;
}

fn toRel(a: Allocator, m: Multi, lon0: f64) ![]Multi {
    var out: std.ArrayList(Multi) = .empty;
    for (toRelBoxes(lon0)) |bo| {
        const b = bo orelse continue;
        const g = try fgeo.inter(a, m, try fgeo.rect(a, LL, b[0], -90, b[1], 90));
        if (g.len == 0) continue;
        try out.append(a, try translate(a, g, LL.toI(-lon0 + b[2])));
    }
    return out.items;
}

fn projRing(a: Allocator, p: Projection, r: []const F, closed: bool) ![]F {
    const seg = try fgeo.segmentize(a, r, closed, 0.5);
    const out = try a.alloc(F, seg.len);
    for (seg, 0..) |q, i| out[i] = p.pxRel(q[0], q[1]);
    return out;
}

/// 经纬度多边形 → 画面像素多边形（已裁到 clip）。
fn projectPoly(out_alloc: Allocator, m: Multi, p: Projection, window: Multi, clip: Multi) !Multi {
    var sc = fgeo.Scratch.init();
    defer sc.deinit();
    const a = sc.a();
    var parts: std.ArrayList(Multi) = .empty;
    for (try toRel(a, m, p.lon0)) |rel| {
        const g = try fgeo.inter(a, rel, window);
        if (g.len == 0) continue;
        var rs: std.ArrayList([]const F) = .empty;
        for (try fgeo.rings(a, g)) |r| try rs.append(a, try projRing(a, p, LL.fring(a, r), true));
        const pm = try fgeo.inter(a, try fgeo.fromFRings(a, PX, rs.items), clip);
        if (pm.len > 0) try parts.append(a, pm);
    }
    if (parts.items.len == 0) return &.{};
    if (parts.items.len == 1) return fgeo.copyMulti(out_alloc, parts.items[0]);
    return fgeo.unionAll(out_alloc, parts.items);
}

/// 经纬度折线 → 画面像素折线（已裁到 clip）。
fn projectLines(out_alloc: Allocator, ls: []const Line, p: Projection, window: Multi, clip: Multi) ![]Line {
    var sc = fgeo.Scratch.init();
    defer sc.deinit();
    const a = sc.a();
    var out: std.ArrayList(Line) = .empty;
    for (toRelBoxes(p.lon0)) |bo| {
        const b = bo orelse continue;
        const part = try fgeo.linesInside(a, ls, try fgeo.rect(a, LL, b[0], -90, b[1], 90));
        if (part.len == 0) continue;
        const rel = try translateLines(a, part, LL.toI(-p.lon0 + b[2]));
        const g = try fgeo.linesInside(a, rel, window);
        var px: std.ArrayList(Line) = .empty;
        for (g) |l| {
            const pr = try projRing(a, p, LL.fring(a, l), false);
            const q = try a.alloc(Pt, pr.len);
            for (pr, 0..) |v, i| q[i] = PX.pt(v);
            try px.append(a, q);
        }
        try out.appendSlice(a, try fgeo.linesInside(a, px.items, clip));
    }
    return fgeo.copyLines(out_alloc, out.items);
}

fn windowFor(a: Allocator, e: C.Rect, p: Projection, margin: f64) !Multi {
    const lo = @max(-180.0, e[0] - p.lon0 - margin);
    const hi = @min(180.0, e[1] - p.lon0 + margin);
    const s_min: f64 = if (p.kind == .eqearth) -89.999 else -70.0;
    return fgeo.rect(a, LL, lo, @max(s_min, e[2] - margin), hi, @min(89.999, e[3] + margin));
}

// ───────────────────────────── 3. 导出 ─────────────────────────────

fn r1(a: Allocator, v: f64) !f64 {
    return compat.round(a, v, 1);
}

const OutRing = []const [2]f64;

/// 环 → [[x, y], …]（取一位小数、去掉相邻的重复点；不足 3 点时 null）。外环写成顺时针（与原版 GEOS 的输出相同）。
fn ringOut(a: Allocator, r: geom.Ring, reverse: bool) !?OutRing {
    var pts: std.ArrayList([2]f64) = .empty;
    const n = r.len;
    for (0..n) |k| {
        const v = r[if (reverse) n - 1 - k else k];
        const q = [2]f64{ try r1(a, PX.toF(v.x)), try r1(a, PX.toF(v.y)) };
        if (pts.items.len == 0 or pts.items[pts.items.len - 1][0] != q[0] or pts.items[pts.items.len - 1][1] != q[1]) try pts.append(a, q);
    }
    if (pts.items.len > 1 and pts.items[0][0] == pts.items[pts.items.len - 1][0] and pts.items[0][1] == pts.items[pts.items.len - 1][1]) _ = pts.pop();
    return if (pts.items.len >= 3) pts.items else null;
}

fn ringsOut(a: Allocator, m: Multi) ![]OutRing {
    var out: std.ArrayList(OutRing) = .empty;
    for (m) |p| {
        if (try ringOut(a, p.outer, true)) |r| try out.append(a, r);
        for (p.holes) |h| if (try ringOut(a, h, true)) |r| try out.append(a, r);
    }
    return out.items;
}

const OutLine = struct { kind: []const u8, points: OutRing };

fn lineOut(a: Allocator, l: Line) !?OutRing {
    var pts: std.ArrayList([2]f64) = .empty;
    for (l) |v| {
        const q = [2]f64{ try r1(a, PX.toF(v.x)), try r1(a, PX.toF(v.y)) };
        if (pts.items.len == 0 or pts.items[pts.items.len - 1][0] != q[0] or pts.items[pts.items.len - 1][1] != q[1]) try pts.append(a, q);
    }
    return if (pts.items.len >= 2) pts.items else null;
}

/// 合并（linemerge）后逐条导出，短于 minlen 的不要。
fn linesOut(a: Allocator, ls: []const Line, kind: []const u8, out: *std.ArrayList(OutLine), minlen: f64) !void {
    if (ls.len == 0) return;
    for (try fgeo.mergeLines(a, ls)) |l| {
        if (fgeo.lineLength(PX, l) < minlen) continue;
        if (try lineOut(a, l)) |p| try out.append(a, .{ .kind = kind, .points = p });
    }
}

fn isOneOf(s: []const u8, set: []const []const u8) bool {
    for (set) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn pairKind(x: []const u8, y: []const u8) []const u8 {
    const has = struct {
        fn f(p: []const u8, q: []const u8, v: []const u8) bool {
            return std.mem.eql(u8, p, v) or std.mem.eql(u8, q, v);
        }
    }.f;
    if (has(x, y, "CHN") and (has(x, y, "HKG") or has(x, y, "MAC"))) return "特别行政区界";
    if (has(x, y, "KAS") and (has(x, y, "IND") or has(x, y, "PAK"))) return "未定界";
    if (has(x, y, "PRK") and has(x, y, "KOR")) return "军事分界线";
    return "国界";
}

const OutRegion = struct { id: []const u8, name: []const u8, parent: ?[]const u8, label: ?[2]f64, polygons: []const OutRing, bands: ?[]const OutRing };

const Layer = struct { regions: []OutRegion, lines: []OutLine, added: [][]const u8 };

const Geo = struct { id: []const u8, m: Multi };

const EKey = [4]i64;
fn ekey(p: Pt, q: Pt) EKey {
    return if (geom.less(p, q)) .{ p.x, p.y, q.x, q.y } else .{ q.x, q.y, p.x, p.y };
}

/// 在一个投影、一个裁剪矩形下生成 regions、lines。
fn buildLayer(a: Allocator, w: *World, p: Projection, window: Multi, clip_box: [4]f64, tol: f64, scale_den: f64, min_dot: f64) !Layer {
    const clip = try fgeo.rect(a, PX, clip_box[0], clip_box[1], clip_box[2], clip_box[3]);
    var geos: std.ArrayList(Geo) = .empty;
    var t0 = now();
    for (w.regs.items) |r| {
        if (debug) std.debug.print("[调试] 投影 {s}（{d} 个多边形）\n", .{ r.id, r.geom.len });
        var g = try projectPoly(a, r.geom, p, window, clip);
        g = try fgeo.filterArea(a, PX, g, 0.01, true);
        if (g.len > 0) try geos.append(a, .{ .id = r.id, .m = g });
    }
    if (debug) std.debug.print("[调试] 投影完 {d} 个区域，{d} 秒\n", .{ geos.items.len, now() - t0 });
    t0 = now();
    // 拓扑一致的简化（共边两侧同样简化），再去掉太小的碎片（重要岛屿随后补点）
    {
        const ms = try a.alloc(Multi, geos.items.len);
        for (geos.items, 0..) |g, i| ms[i] = g.m;
        const simp = try cover.simplify(a, PX, ms, tol);
        for (geos.items, 0..) |*g, i| g.m = try fgeo.filterArea(a, PX, simp[i], 0.8, false);
    }
    if (debug) std.debug.print("[调试] 简化完，{d} 秒\n", .{now() - t0});
    // 重要岛屿：不够大就补一个小圆点
    var added: std.ArrayList([]const u8) = .empty;
    for (C.KEY_ISLANDS) |ki| {
        const q = p.px(ki.lon, ki.lat);
        if (!(clip_box[0] <= q[0] and q[0] <= clip_box[2] and clip_box[1] <= q[1] and q[1] <= clip_box[3])) continue;
        var gi: ?usize = null;
        for (geos.items, 0..) |g, i| if (std.mem.eql(u8, g.id, ki.rid)) {
            gi = i;
        };
        const g: Multi = if (gi) |i| geos.items[i].m else &.{};
        var max_near: f64 = -1;
        for (g, 0..) |poly, pi| {
            if (try fgeo.distance(a, PX, q, g[pi .. pi + 1]) < min_dot * 1.5) max_near = @max(max_near, fgeo.polyArea(PX, poly));
        }
        if (max_near < 0 or max_near < std.math.pi * min_dot * min_dot) {
            const dot = try fgeo.fromFRings(a, PX, &.{try geom.circle(a, q, min_dot, 4)});
            const merged = try fgeo.unionAll(a, &.{ g, dot });
            if (gi) |i| geos.items[i].m = merged else try geos.append(a, .{ .id = ki.rid, .m = merged });
            try added.append(a, ki.name);
        }
    }
    {
        var kept: std.ArrayList(Geo) = .empty;
        for (geos.items) |g| if (g.m.len > 0) try kept.append(a, g);
        geos = kept;
    }
    const n = geos.items.len;

    // 各区域的边：无向边 → 用到它的区域（位集，最多 64 位一组，够用：画面里的区域不超过几百个）
    var owners = std.AutoHashMapUnmanaged(EKey, std.ArrayList(u16)){};
    for (geos.items, 0..) |g, gi| {
        for (try fgeo.rings(a, g.m)) |r| for (r, 0..) |v, i| {
            const q = r[(i + 1) % r.len];
            if (geom.eq(v, q)) continue;
            const gop = try owners.getOrPut(a, ekey(v, q));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const lst = gop.value_ptr;
            if (lst.items.len == 0 or lst.items[lst.items.len - 1] != gi) try lst.append(a, @intCast(gi));
        };
    }

    var lines: std.ArrayList(OutLine) = .empty;
    // 国界与各类界线：两区域共有的边
    var pair_segs = std.AutoHashMapUnmanaged([2]u16, std.ArrayList(Line)){};
    var it = owners.iterator();
    while (it.next()) |e| {
        const lst = e.value_ptr.items;
        if (lst.len < 2) continue;
        for (lst, 0..) |x, i| for (lst[i + 1 ..]) |y| {
            const k = if (x < y) [2]u16{ x, y } else [2]u16{ y, x };
            const gop = try pair_segs.getOrPut(a, k);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const seg = try a.alloc(Pt, 2);
            seg[0] = .{ .x = e.key_ptr[0], .y = e.key_ptr[1] };
            seg[1] = .{ .x = e.key_ptr[2], .y = e.key_ptr[3] };
            try gop.value_ptr.append(a, seg);
        };
    }
    for (0..n) |ai| for (ai + 1..n) |bi| {
        const segs = pair_segs.get(.{ @intCast(ai), @intCast(bi) }) orelse continue;
        if (fgeo.linesLength(PX, segs.items) < 0.5) continue;
        const ida = geos.items[ai].id;
        const idb = geos.items[bi].id;
        const kind = pairKind(ida, idb);
        if (std.mem.eql(u8, kind, "特别行政区界")) {
            const other = if (std.mem.eql(u8, ida, "CHN")) idb else ida;
            const limit: f64 = if (std.mem.eql(u8, other, "HKG")) 2.0e7 else 2.0e6;
            if (scale_den >= limit) continue; // 《规范》第九条：比例尺不大于该值可不表示
        }
        try linesOut(a, segs.items, kind, &lines, 0.5);
    };
    // 海岸线：各区域边界去掉与邻区共有的部分和画面边框上的部分
    {
        var coast: std.ArrayList(Line) = .empty;
        const eps = 0.05 * PX.scale;
        const onFrame = struct {
            fn f(v: Pt, b: [4]i64, e: f64) bool {
                const fx: f64 = @floatFromInt(v.x);
                const fy: f64 = @floatFromInt(v.y);
                return @abs(fx - @as(f64, @floatFromInt(b[0]))) <= e or @abs(fx - @as(f64, @floatFromInt(b[2]))) <= e or
                    @abs(fy - @as(f64, @floatFromInt(b[1]))) <= e or @abs(fy - @as(f64, @floatFromInt(b[3]))) <= e;
            }
        }.f;
        const bi = [4]i64{ PX.toI(clip_box[0]), PX.toI(clip_box[1]), PX.toI(clip_box[2]), PX.toI(clip_box[3]) };
        var it2 = owners.iterator();
        while (it2.next()) |e| {
            if (e.value_ptr.items.len != 1) continue;
            const v = Pt{ .x = e.key_ptr[0], .y = e.key_ptr[1] };
            const q = Pt{ .x = e.key_ptr[2], .y = e.key_ptr[3] };
            // 两端都在边框上、且沿着同一条边的，是裁出来的边框，不是岸线。
            if (onFrame(v, bi, eps) and onFrame(q, bi, eps) and (@abs(v.x - q.x) <= @as(i64, @intFromFloat(eps)) or @abs(v.y - q.y) <= @as(i64, @intFromFloat(eps)))) continue;
            const seg = try a.alloc(Pt, 2);
            seg[0] = v;
            seg[1] = q;
            try coast.append(a, seg);
        }
        try linesOut(a, coast.items, "海岸线", &lines, 1.0);
    }
    // 印巴停火线
    {
        const loc = try projectLines(a, w.loc, p, window, clip);
        var simp: std.ArrayList(Line) = .empty;
        for (try fgeo.mergeLines(a, loc)) |l| try simp.append(a, try fgeo.dpLine(a, PX, l, tol));
        try linesOut(a, simp.items, "停火线", &lines, 1.0);
    }
    // 断续线：每一段单独一条
    for (w.dashes) |d| {
        const g = try projectLines(a, d, p, window, clip);
        var simp: std.ArrayList(Line) = .empty;
        for (try fgeo.mergeLines(a, g)) |l| try simp.append(a, try fgeo.dpLine(a, PX, l, tol / 2));
        try linesOut(a, simp.items, "断续线", &lines, 0.5);
    }

    const idx = struct {
        fn f(gs: []const Geo, id: []const u8) ?usize {
            for (gs, 0..) |g, i| if (std.mem.eql(u8, g.id, id)) return i;
            return null;
        }
    }.f;
    // 克什米尔色带：分国设色时克什米尔不着色，两控制区内沿停火线两侧和同中国接壤的地段以印、巴颜色作色带
    var band_in: ?Multi = null;
    var band_pk: ?Multi = null;
    if (idx(geos.items, "KAS") != null) {
        const k_in = try projectPoly(a, w.k_in, p, window, clip);
        const k_pk = try projectPoly(a, w.k_pk, p, window, clip);
        if (fgeo.area(PX, k_in) + fgeo.area(PX, k_pk) > 300) {
            const parts = [2]struct { part: Multi, other: Multi, out: *?Multi }{ .{ .part = k_in, .other = k_pk, .out = &band_in }, .{ .part = k_pk, .other = k_in, .out = &band_pk } };
            for (parts) |pp| {
                const bb = fgeo.bboxF(PX, pp.part);
                const near_box = try fgeo.rect(a, PX, bb[0] - 2, bb[1] - 2, bb[2] + 2, bb[3] + 2);
                const chn_b: Multi = if (idx(geos.items, "CHN")) |ci| try fgeo.buffer(a, PX, try fgeo.inter(a, geos.items[ci].m, near_box), 0.6, 8) else &.{};
                const bd = try fgeo.boundary(a, pp.part);
                var edge: std.ArrayList(Line) = .empty;
                try edge.appendSlice(a, try fgeo.linesInside(a, bd, try fgeo.buffer(a, PX, pp.other, 0.6, 8)));
                try edge.appendSlice(a, try fgeo.linesInside(a, bd, chn_b));
                if (edge.items.len == 0) continue;
                var band = try fgeo.inter(a, pp.part, try fgeo.bufferLines(a, PX, edge.items, 5.0, 8));
                band = try fgeo.simplifyPolys(a, PX, band, tol);
                band = try fgeo.filterArea(a, PX, band, 1, true);
                if (band.len > 0) pp.out.* = band;
            }
        }
    }

    // 区域：中国与下级区域在前，其余按编号
    const order = try a.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    const special = [_][]const u8{ "CHN", "TWN", "HKG", "MAC" };
    const Less = struct {
        fn f(gs: []const Geo, x: usize, y: usize) bool {
            const sx = !isOneOf(gs[x].id, &special);
            const sy = !isOneOf(gs[y].id, &special);
            if (sx != sy) return !sx;
            return std.mem.order(u8, gs[x].id, gs[y].id) == .lt;
        }
    };
    std.sort.block(usize, order, @as([]const Geo, geos.items), Less.f);
    var regions: std.ArrayList(OutRegion) = .empty;
    for (order) |i| {
        const g = geos.items[i];
        const r = w.get(g.id).?;
        var label: ?[2]f64 = null;
        const lq = p.px(r.label[0], r.label[1]);
        if (clip_box[0] < lq[0] and lq[0] < clip_box[2] and clip_box[1] < lq[1] and lq[1] < clip_box[3] and try fgeo.distance(a, PX, lq, g.m) < 3) label = .{ try r1(a, lq[0]), try r1(a, lq[1]) };
        const polys = try ringsOut(a, g.m);
        var bands: ?[]const OutRing = null;
        if (std.mem.eql(u8, g.id, "IND")) {
            if (band_in) |b| bands = try ringsOut(a, b);
        } else if (std.mem.eql(u8, g.id, "PAK")) {
            if (band_pk) |b| bands = try ringsOut(a, b);
        }
        if (polys.len > 0) try regions.append(a, .{ .id = g.id, .name = r.name, .parent = r.parent, .label = label, .polygons = polys, .bands = bands });
    }
    return .{ .regions = regions.items, .lines = lines.items, .added = added.items };
}

fn nominalScale(p: Projection) f64 {
    const m_per_px = R_EARTH / p.k;
    return m_per_px / (SCREEN_M / W);
}

// ───────────────────────────── 注记与核对点 ─────────────────────────────

const Box = [4]f64;

fn boxIntersects(x: Box, y: Box) bool {
    return x[0] <= y[2] and y[0] <= x[2] and x[1] <= y[3] and y[1] <= x[3];
}

fn boxDistance(x: Box, y: Box) f64 {
    const dx = @max(0, @max(x[0] - y[2], y[0] - x[2]));
    const dy = @max(0, @max(x[1] - y[3], y[1] - x[3]));
    return std.math.hypot(dx, dy);
}

/// 估算注记在画面上占的矩形（与 mapdraw.typ 的字号一致）。
fn labelBox(text: []const u8, kind: []const u8, x: f64, y: f64, side: []const u8, k: f64) Box {
    const n: f64 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
    const eql = std.mem.eql;
    if (eql(u8, kind, "海域")) {
        const big = eql(u8, text, "太平洋") or eql(u8, text, "印度洋") or eql(u8, text, "大西洋") or eql(u8, text, "北冰洋");
        var w = if (big) n * 26 * 1.6 else n * 19 * 1.25;
        var h: f64 = if (big) 30 else 24;
        w = w * k;
        h = h * k;
        return .{ x - w / 2, y - h / 2, x + w / 2, y + h / 2 };
    }
    if (eql(u8, kind, "岛屿") or eql(u8, kind, "群岛") or eql(u8, kind, "岛礁")) {
        const w = n * 13 * k;
        const h = 16 * k;
        if (eql(u8, side, "左")) return .{ x - 5 - w, y - h / 2, x, y + h / 2 };
        if (eql(u8, side, "上")) return .{ x - w / 2, y - 5 - h, x + w / 2, y };
        if (eql(u8, side, "下")) return .{ x - w / 2, y, x + w / 2, y + 5 + h };
        return .{ x, y - h / 2, x + 5 + w, y + h / 2 };
    }
    var w: f64 = undefined;
    var h: f64 = undefined;
    if (eql(u8, kind, "地区")) {
        w = n * 15 * 1.3;
        h = 18;
    } else {
        w = n * 11;
        h = 14;
    }
    return .{ x - w / 2, y - h / 2, x + w / 2, y + h / 2 };
}

const OutLabel = struct { text: []const u8, kind: []const u8, x: f64, y: f64, side: ?[]const u8 };

const Placer = struct {
    a: Allocator,
    frame: Box,
    inner: Box,
    avoid: ?Box,
    k: f64,
    taken: std.ArrayList(Box) = .empty,
    labels: std.ArrayList(OutLabel) = .empty,

    fn fits(pl: *Placer, b: Box, check_taken: bool) bool {
        if (!(pl.inner[0] <= b[0] and pl.inner[1] <= b[1] and b[2] <= pl.inner[2] and b[3] <= pl.inner[3])) return false;
        if (pl.avoid) |av| if (boxDistance(av, b) <= 8) return false;
        if (check_taken) for (pl.taken.items) |t| if (boxIntersects(t, b)) return false;
        return true;
    }

    fn add(pl: *Placer, text: []const u8, kind: []const u8, x: f64, y: f64, side: ?[]const u8, force: bool) !bool {
        const b = labelBox(text, kind, x, y, side orelse "右", pl.k);
        if (!pl.fits(b, !force)) {
            const inside = pl.frame[0] < x and x < pl.frame[2] and pl.frame[1] < y and y < pl.frame[3];
            if (!force or !inside) return false;
        }
        try pl.taken.append(pl.a, b);
        try pl.labels.append(pl.a, .{ .text = text, .kind = kind, .x = try r1(pl.a, x), .y = try r1(pl.a, y), .side = side });
        return true;
    }
};

fn placeLabels(a: Allocator, p: Projection, frame: Box, avoid: ?Box, level: u8, slug: []const u8, scale_den: f64, inset: bool) ![]OutLabel {
    var pl = Placer{ .a = a, .frame = frame, .inner = .{ frame[0] + 8, frame[1] + 8, frame[2] - 8, frame[3] - 8 }, .avoid = avoid, .k = if (inset) 0.8 else 1.0 };
    // 先放岛屿与克什米尔注记（必须标），再放海域名（放不下就换候选位置或省去）
    for (C.ISLAND_LABELS) |il| {
        if ((inset and isOneOf("inset", il.views)) or (!inset and isOneOf(slug, il.views))) {
            const q = p.px(il.lon, il.lat);
            _ = try pl.add(il.text, il.kind, q[0], q[1], il.side, true);
        }
    }
    if (!inset) {
        for (C.KASHMIR_LABELS) |kl| {
            if ((std.mem.eql(u8, kl.kind, "控制区") or std.mem.eql(u8, kl.kind, "界线注记")) and scale_den >= 2.5e7) continue;
            if (std.mem.eql(u8, kl.kind, "地区") and scale_den >= 1.0e8) continue;
            const q = p.px(kl.lon, kl.lat);
            _ = try pl.add(kl.text, kl.kind, q[0], q[1], null, true);
        }
        for (C.SEA_LABELS) |s| {
            if (s.level > level) continue;
            for (s.cands) |c| {
                const q = p.px(c[0], c[1]);
                if (try pl.add(s.text, "海域", q[0], q[1], null, false)) break;
            }
        }
    } else {
        const q = p.px(114.5, 13.0);
        _ = try pl.add("南海", "海域", q[0], q[1], null, false);
    }
    return pl.labels.items;
}

const OutTest = struct { name: []const u8, lon: f64, lat: f64, x: f64, y: f64 };

fn testPoints(a: Allocator, p: Projection, clip: Box, n: usize) ![]OutTest {
    var pts: std.ArrayList(OutTest) = .empty;
    for (C.TEST_CANDIDATES) |c| {
        const q = p.px(c[1], c[2]);
        if (clip[0] < q[0] and q[0] < clip[2] and clip[1] < q[1] and q[1] < clip[3]) {
            try pts.append(a, .{ .name = c[0], .lon = c[1], .lat = c[2], .x = try compat.round(a, q[0], 4), .y = try compat.round(a, q[1], 4) });
        }
        if (pts.items.len >= n) break;
    }
    if (pts.items.len < 5) {
        std.debug.print("核对点不足 5 个：{d}\n", .{pts.items.len});
        return error.TooFewTestPoints;
    }
    return pts.items;
}

/// Equal Earth 世界图的地球轮廓（海洋只画在里面）。
fn seaOutline(a: Allocator, p: Projection) !OutRing {
    const lat = try proj_mod.linspace(a, -90, 90, 181);
    var pts: std.ArrayList([2]f64) = .empty;
    for (lat) |la| {
        const q = p.pxRel(-180.0, la);
        try pts.append(a, .{ try r1(a, q[0]), try r1(a, q[1]) });
    }
    var i = lat.len;
    while (i > 0) {
        i -= 1;
        const q = p.pxRel(180.0, lat[i]);
        try pts.append(a, .{ try r1(a, q[0]), try r1(a, q[1]) });
    }
    return pts.items;
}

// ───────────────────────────── 视野 ─────────────────────────────

const Inset = struct { name: []const u8, box: [4]i64, proj: Projection, nominal: i64, tests: []OutTest, layer: Layer, labels: []OutLabel };

const ViewOut = struct {
    v: C.View,
    proj: Projection,
    nominal: i64,
    tests: []OutTest,
    sea: ?OutRing,
    layer: Layer,
    labels: []OutLabel,
    inset: ?Inset,
};

fn roundTo5(a: Allocator, den: f64) !i64 {
    return @intFromFloat(try compat.round(a, den, -5));
}

fn buildView(a: Allocator, w: *World, v: C.View, tol: f64) !ViewOut {
    var p = Projection.make(v.proj);
    if (v.fit_regions.len > 0 or v.fit_points.len > 0) {
        var xs: std.ArrayList(f64) = .empty;
        var ys: std.ArrayList(f64) = .empty;
        for (v.fit_regions) |rid| {
            const r = w.get(rid) orelse continue;
            for (try toRel(a, r.geom, p.lon0)) |g| for (g) |poly| {
                if (fgeo.repPoint(LL, a, poly)[1] < 17.5 and (std.mem.eql(u8, rid, "CHN") or std.mem.eql(u8, rid, "TWN"))) continue; // 南海诸岛由附图表示，不参与主图范围
                for (poly.outer) |q| {
                    const u = p.unit(LL.toF(q.x), LL.toF(q.y));
                    try xs.append(a, u[0]);
                    try ys.append(a, u[1]);
                }
            };
        }
        for (v.fit_points) |ll| {
            const u = p.unit(proj_mod.wrapDlon(ll[0] - p.lon0), ll[1]);
            try xs.append(a, u[0]);
            try ys.append(a, u[1]);
        }
        p.fitUnit(xs.items, ys.items, v.rect);
    } else {
        try p.fit(a, v.extent, v.rect);
    }
    try p.reload(a);
    const clip_box = [4]f64{ -20, -20, W + 20, H + 20 };
    const window = try windowFor(a, v.extent, p, 35.0);
    const den = nominalScale(p);
    const min_dot: f64 = if (std.mem.eql(u8, v.slug, "shijie")) 1.2 else 1.6;
    var inset: ?Inset = null;
    var inset_box: ?Box = null;
    if (v.inset) |iv| {
        var ip = Projection.make(iv.proj);
        // 先按单位尺度求附图宽高比，再定附图框
        try ip.fit(a, iv.extent, .{ 0, 0, 1000, 1000 });
        const e = iv.extent;
        const corners = [5][2]f64{ .{ e[0], e[2] }, .{ e[1], e[2] }, .{ e[0], e[3] }, .{ e[1], e[3] }, .{ (e[0] + e[1]) / 2, e[2] } };
        var xmin = std.math.inf(f64);
        var xmax = -std.math.inf(f64);
        var ymin = std.math.inf(f64);
        var ymax = -std.math.inf(f64);
        for (corners) |c| {
            const q = ip.px(c[0], c[1]);
            xmin = @min(xmin, q[0]);
            xmax = @max(xmax, q[0]);
            ymin = @min(ymin, q[1]);
            ymax = @max(ymax, q[1]);
        }
        const aspect = (xmax - xmin) / (ymax - ymin);
        const bh: i64 = @intFromFloat(iv.box_height);
        const bw: i64 = compat.roundInt(iv.box_height * aspect);
        const ax: i64 = @intFromFloat(iv.anchor[0]);
        const ay: i64 = @intFromFloat(iv.anchor[1]);
        const bx0 = ax - bw;
        const by0 = ay - bh;
        const fx0: f64 = @floatFromInt(bx0);
        const fy0: f64 = @floatFromInt(by0);
        try ip.fit(a, iv.extent, .{ fx0 + 4, fy0 + 4, iv.anchor[0] - 4, iv.anchor[1] - 4 });
        try ip.reload(a);
        const ib = Box{ fx0, fy0, iv.anchor[0], iv.anchor[1] };
        inset_box = ib;
        const iwindow = try windowFor(a, iv.extent, ip, 10);
        const iden = nominalScale(ip);
        const layer = try buildLayer(a, w, ip, iwindow, ib, tol * 0.8, iden, 1.4);
        const ilabels = try placeLabels(a, ip, ib, null, 9, "", 1e9, true);
        inset = .{ .name = iv.name, .box = .{ bx0, by0, bw, bh }, .proj = ip, .nominal = try roundTo5(a, iden), .tests = try testPoints(a, ip, ib, 5), .layer = layer, .labels = ilabels };
        std.debug.print("  附图：框 [{d}, {d}, {d}, {d}]，补点 {d} 处\n", .{ bx0, by0, bw, bh, layer.added.len });
    }
    const layer = try buildLayer(a, w, p, window, clip_box, tol, den, min_dot);
    const tests = try testPoints(a, p, .{ 0, 0, W, H }, 6);
    const sea: ?OutRing = if (p.kind == .eqearth and std.mem.eql(u8, v.slug, "shijie")) try seaOutline(a, p) else null;
    const labels = try placeLabels(a, p, .{ 0, 0, W, H }, inset_box, C.seaLevel(v.slug), v.slug, den, false);
    std.debug.print("  补点 {d} 处；名义比例尺 1:{d:.0}\n", .{ layer.added.len, den });
    return .{ .v = v, .proj = p, .nominal = try roundTo5(a, den), .tests = tests, .sea = sea, .layer = layer, .labels = labels, .inset = inset };
}

// ───────────────────────────── JSON（与 json.dumps(..., ensure_ascii=False, separators=(",", ":")) 相同） ─────────────────────────────

const J = struct {
    a: Allocator,
    w: *std.Io.Writer,

    fn s(j: J, x: []const u8) !void {
        try compat.jsonString(j.w, x);
    }
    fn f(j: J, x: f64) !void {
        try compat.jsonFloat(j.a, j.w, x);
    }
    fn key(j: J, k: []const u8, first: bool) !void {
        if (!first) try j.w.writeByte(',');
        try j.s(k);
        try j.w.writeByte(':');
    }
    fn ring(j: J, r: OutRing) !void {
        try j.w.writeByte('[');
        for (r, 0..) |q, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.w.writeByte('[');
            try j.f(q[0]);
            try j.w.writeByte(',');
            try j.f(q[1]);
            try j.w.writeByte(']');
        }
        try j.w.writeByte(']');
    }
    fn rings(j: J, rs: []const OutRing) !void {
        try j.w.writeByte('[');
        for (rs, 0..) |r, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.ring(r);
        }
        try j.w.writeByte(']');
    }
    fn projection(j: J, p: Projection) !void {
        try j.w.writeByte('{');
        try j.key("kind", true);
        try j.s(@tagName(p.kind));
        try j.key("lon0", false);
        try j.f(p.lon0);
        if (p.kind == .lcc) {
            const c = proj_mod.lccConstants(p.lat0, p.lat1, p.lat2);
            try j.key("lat0", false);
            try j.f(p.lat0);
            try j.key("lat1", false);
            try j.f(p.lat1);
            try j.key("lat2", false);
            try j.f(p.lat2);
            try j.key("n", false);
            try j.f(try compat.round(j.a, c.n, 12));
            try j.key("F", false);
            try j.f(try compat.round(j.a, c.F, 12));
            try j.key("rho0", false);
            try j.f(try compat.round(j.a, c.rho0, 12));
        }
        try j.key("k", false);
        try j.f(try compat.round(j.a, p.k, 6));
        try j.key("x0", false);
        try j.f(try compat.round(j.a, p.x0, 4));
        try j.key("y0", false);
        try j.f(try compat.round(j.a, p.y0, 4));
        try j.w.writeByte('}');
    }
    fn tests(j: J, ts: []const OutTest) !void {
        try j.w.writeByte('[');
        for (ts, 0..) |t, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.w.writeByte('{');
            try j.key("name", true);
            try j.s(t.name);
            try j.key("lon", false);
            try j.f(t.lon);
            try j.key("lat", false);
            try j.f(t.lat);
            try j.key("x", false);
            try j.f(t.x);
            try j.key("y", false);
            try j.f(t.y);
            try j.w.writeByte('}');
        }
        try j.w.writeByte(']');
    }
    fn regions(j: J, rs: []const OutRegion) !void {
        try j.w.writeByte('[');
        for (rs, 0..) |r, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.w.writeByte('{');
            try j.key("id", true);
            try j.s(r.id);
            try j.key("name", false);
            try j.s(r.name);
            if (r.parent) |pa| {
                try j.key("parent", false);
                try j.s(pa);
            }
            if (r.label) |l| {
                try j.key("label", false);
                try j.w.writeByte('[');
                try j.f(l[0]);
                try j.w.writeByte(',');
                try j.f(l[1]);
                try j.w.writeByte(']');
            }
            try j.key("polygons", false);
            try j.rings(r.polygons);
            if (r.bands) |b| {
                try j.key("bands", false);
                try j.rings(b);
            }
            try j.w.writeByte('}');
        }
        try j.w.writeByte(']');
    }
    fn lines(j: J, ls: []const OutLine) !void {
        try j.w.writeByte('[');
        for (ls, 0..) |l, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.w.writeByte('{');
            try j.key("kind", true);
            try j.s(l.kind);
            try j.key("points", false);
            try j.ring(l.points);
            try j.w.writeByte('}');
        }
        try j.w.writeByte(']');
    }
    fn labels(j: J, ls: []const OutLabel) !void {
        try j.w.writeByte('[');
        for (ls, 0..) |l, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.w.writeByte('{');
            try j.key("text", true);
            try j.s(l.text);
            try j.key("kind", false);
            try j.s(l.kind);
            try j.key("x", false);
            try j.f(l.x);
            try j.key("y", false);
            try j.f(l.y);
            if (l.side) |sd| {
                try j.key("side", false);
                try j.s(sd);
            }
            try j.w.writeByte('}');
        }
        try j.w.writeByte(']');
    }
};

fn writeView(a: Allocator, o: ViewOut) ![]const u8 {
    var buf: std.Io.Writer.Allocating = .init(a);
    const j = J{ .a = a, .w = &buf.writer };
    try j.w.writeByte('{');
    try j.key("name", true);
    try j.s(o.v.name);
    try j.key("slug", false);
    try j.s(o.v.slug);
    try j.key("width", false);
    try j.w.writeAll("1920");
    try j.key("height", false);
    try j.w.writeAll("1080");
    try j.key("projection", false);
    try j.projection(o.proj);
    try j.key("nominal_scale", false);
    try j.w.print("{d}", .{o.nominal});
    try j.key("line_scale", false);
    try j.f(o.v.line_scale);
    try j.key("test_points", false);
    try j.tests(o.tests);
    if (o.sea) |s| {
        try j.key("sea", false);
        try j.rings(&.{s});
    }
    try j.key("regions", false);
    try j.regions(o.layer.regions);
    try j.key("lines", false);
    try j.lines(o.layer.lines);
    try j.key("labels", false);
    try j.labels(o.labels);
    if (o.inset) |ins| {
        try j.key("inset", false);
        try j.w.writeByte('{');
        try j.key("name", true);
        try j.s(ins.name);
        try j.key("box", false);
        try j.w.print("[{d},{d},{d},{d}]", .{ ins.box[0], ins.box[1], ins.box[2], ins.box[3] });
        try j.key("projection", false);
        try j.projection(ins.proj);
        try j.key("nominal_scale", false);
        try j.w.print("{d}", .{ins.nominal});
        try j.key("test_points", false);
        try j.tests(ins.tests);
        try j.key("regions", false);
        try j.regions(ins.layer.regions);
        try j.key("lines", false);
        try j.lines(ins.layer.lines);
        try j.key("labels", false);
        try j.labels(ins.labels);
        try j.w.writeByte('}');
    }
    try j.w.writeByte('}');
    return buf.written();
}

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    for (ctx.args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
        std.debug.print("用法：zzdev map-views [输出目录] [视野…]   默认写到 data/map/views；原始数据目录取环境变量 MAPSRC（默认 data/map/src）\n", .{});
        return 0;
    };
    const root = ctx.env("ZZ_ROOT") orelse ".";
    const outdir = if (ctx.args.len >= 1) ctx.args[0] else try std.fs.path.join(a, &.{ root, "data/map/views" });
    const only = if (ctx.args.len >= 2) ctx.args[1..] else &[_][]const u8{};
    const src = ctx.env("MAPSRC") orelse try std.fs.path.join(a, &.{ root, "data/map/src" });
    try sys.mkdirp(ctx.io, outdir);
    debug = ctx.env("ZZ_MAPDEBUG") != null;
    var world = try loadWorld(ctx.io, a, src);
    for (C.VIEWS) |v| {
        if (only.len > 0 and !isOneOf(v.slug, only)) continue;
        var tol: f64 = 0.5;
        var text: []const u8 = undefined;
        while (true) {
            std.debug.print("{s}（{s}）简化容差 {d:.2} 像素\n", .{ v.name, v.slug, tol });
            var va = fgeo.Scratch.init();
            defer va.deinit();
            const o = try buildView(va.a(), &world, v, tol);
            text = try a.dupe(u8, try writeView(va.a(), o));
            std.debug.print("  {d:.0} KB\n", .{@as(f64, @floatFromInt(text.len)) / 1024});
            if (text.len <= 420 * 1024 or tol > 3) break;
            tol *= 1.35;
        }
        try sys.writeAtomic(ctx.io, a, try std.fs.path.join(a, &.{ outdir, try std.fmt.allocPrint(a, "{s}.json", .{v.slug}) }), text);
    }
    return 0;
}

test {
    _ = @import("proj.zig");
    _ = @import("cover.zig");
    _ = @import("fgeo.zig");
}
