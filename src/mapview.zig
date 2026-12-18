//! 地名库与地图视野（M3、M4、K2 的 locate）。
//!
//! 地名只能用这里查得到的（模型不能自己给经纬度）。视野文件由 zzdev map-views（src/dev/map）预处理生成，
//! 里面有投影参数；地点标注的像素坐标在这里按同一投影换算。
//! 视野要经人与标准地图逐项比对、把数据散列写进配置 maps.approved 才算启用（M5、P1），见 `review`。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Place = config.Place;

pub const Projection = union(enum) {
    /// 兰伯特等角圆锥。
    lcc: struct { lon0: f64, lat0: f64, lat1: f64, lat2: f64, scale: f64, x0: f64, y0: f64 },
    /// Equal Earth。
    equal_earth: struct { lon0: f64, scale: f64, x0: f64, y0: f64 },
    none,
};

pub const View = struct {
    name: []const u8,
    /// 文件名（不带 .json），如 dongya。
    slug: []const u8 = "",
    file: []const u8,
    width: f64 = 1920,
    height: f64 = 1080,
    projection: Projection,
    regions: []const []const u8,
    /// 视野数据文件的 SHA-256（十六进制小写）：人确认地图时记进 maps.approved 的就是它。
    hash: []const u8 = "",

    /// 经纬度 → 画面像素（原点左上）。
    pub fn project(v: View, lon: f64, lat: f64) [2]f64 {
        return switch (v.projection) {
            .lcc => |p| lcc(p.lon0, p.lat0, p.lat1, p.lat2, p.scale, p.x0, p.y0, lon, lat),
            .equal_earth => |p| equalEarth(p.lon0, p.scale, p.x0, p.y0, lon, lat),
            .none => .{ 0, 0 },
        };
    }

    pub fn hasRegion(v: View, name: []const u8) bool {
        for (v.regions) |r| if (std.mem.eql(u8, r, name)) return true;
        return false;
    }
};

/// 视野的通常顺序（比对材料按它排；不在表里的排在后面，按名字）。
pub const view_order = [_][]const u8{ "zhongguo", "dongya", "riben", "chaoxian-bandao", "dongnanya", "zhongya", "yatai", "shijie" };

pub fn orderOf(slug: []const u8) usize {
    for (view_order, 0..) |s, i| if (std.mem.eql(u8, s, slug)) return i;
    return view_order.len;
}

// ───────────────────────────── 人工确认（M5、P1） ─────────────────────────────

/// 视野数据的散列：文件内容的 SHA-256，十六进制小写（与 `sha256sum` 的结果相同）。
pub fn dataHash(arena: Allocator, bytes: []const u8) []const u8 {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, &hex) catch "";
}

pub const Review = enum {
    /// 经人确认，数据与确认时相同：可以用。
    approved,
    /// 配置里没有这个视野的确认记录。
    unreviewed,
    /// 有确认记录，但数据已经变了（散列对不上），确认失效。
    stale,

    pub fn label(r: Review) []const u8 {
        return switch (r) {
            .approved => "已确认",
            .unreviewed => "未确认",
            .stale => "数据已变，确认失效",
        };
    }
};

/// 视野的确认状态：按视野的拼音名查配置 maps.approved，再与现在的数据散列比对。
pub fn review(cfg: *const config.Config, slug: []const u8, hash: []const u8) Review {
    const want = std.mem.trim(u8, cfg.maps.approved.map.get(slug) orelse return .unreviewed, " \t\r\n");
    if (want.len == 0) return .unreviewed;
    if (hash.len > 0 and std.ascii.eqlIgnoreCase(want, hash)) return .approved;
    return .stale;
}

/// 视野没被确认时说明原因（给分镜校验的报错用）；已确认时返回 null。
pub fn reviewProblem(arena: Allocator, cfg: *const config.Config, v: View) ?[]const u8 {
    return switch (review(cfg, v.slug, v.hash)) {
        .approved => null,
        .unreviewed => std.fmt.allocPrint(arena, "地图视野“{s}”（{s}）还没有经人与标准地图逐项比对确认", .{ v.name, v.slug }) catch "地图视野没有确认",
        .stale => std.fmt.allocPrint(arena, "地图视野“{s}”（{s}）的数据在确认之后变了（配置 maps.approved 里记的散列与现在的 {s} 对不上），确认已失效，要重新比对", .{ v.name, v.slug, v.hash }) catch "地图视野的确认已失效",
    };
}

/// 有没有至少一个视野经人确认且数据未变：决定 map 模板在模板目录与工具说明里是否显示为启用。
/// 只读配置里列出的视野文件；没有确认记录时什么也不读。
pub fn anyApproved(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env) bool {
    if (cfg.maps.approved.map.count() == 0) return false;
    const dir = config.expand(arena, env, cfg.paths.maps);
    var it = cfg.maps.approved.map.iterator();
    while (it.next()) |e| {
        const slug = e.key_ptr.*;
        if (slug.len == 0 or slug[0] == '.' or std.mem.indexOfAny(u8, slug, "/\\") != null) continue;
        const file = std.fmt.allocPrint(arena, "{s}/{s}.json", .{ dir, slug }) catch continue;
        const bytes = sys.readFile(io, arena, file, 64 << 20) catch continue;
        if (review(cfg, slug, dataHash(arena, bytes)) == .approved) return true;
    }
    return false;
}

const deg = std.math.pi / 180.0;

/// 兰伯特等角圆锥（球面）。x 向右、y 向下：像素 = (x0 + scale·x, y0 − scale·y)。
pub fn lcc(lon0: f64, lat0: f64, lat1: f64, lat2: f64, scale: f64, x0: f64, y0: f64, lon: f64, lat: f64) [2]f64 {
    const p1 = lat1 * deg;
    const p2 = lat2 * deg;
    const n = if (@abs(lat1 - lat2) < 1e-9)
        @sin(p1)
    else
        @log(@cos(p1) / @cos(p2)) / @log(@tan(std.math.pi / 4.0 + p2 / 2.0) / @tan(std.math.pi / 4.0 + p1 / 2.0));
    const f = @cos(p1) * std.math.pow(f64, @tan(std.math.pi / 4.0 + p1 / 2.0), n) / n;
    const rho = f / std.math.pow(f64, @tan(std.math.pi / 4.0 + lat * deg / 2.0), n);
    const rho0 = f / std.math.pow(f64, @tan(std.math.pi / 4.0 + lat0 * deg / 2.0), n);
    var dl = lon - lon0;
    while (dl > 180) dl -= 360;
    while (dl < -180) dl += 360;
    const theta = n * dl * deg;
    const x = rho * @sin(theta);
    const y = rho0 - rho * @cos(theta);
    return .{ x0 + scale * x, y0 - scale * y };
}

/// Equal Earth（Šavrič 等，2018）。
pub fn equalEarth(lon0: f64, scale: f64, x0: f64, y0: f64, lon: f64, lat: f64) [2]f64 {
    const a1 = 1.340264;
    const a2 = -0.081106;
    const a3 = 0.000893;
    const a4 = 0.003796;
    const m = @sqrt(3.0) / 2.0;
    const t = std.math.asin(m * @sin(lat * deg));
    const t2 = t * t;
    const t6 = t2 * t2 * t2;
    var dl = lon - lon0;
    while (dl > 180) dl -= 360;
    while (dl < -180) dl += 360;
    const x = dl * deg * @cos(t) / (m * (a1 + 3 * a2 * t2 + t6 * (7 * a3 + 9 * a4 * t2)));
    const y = t * (a1 + a2 * t2 + t6 * (a3 + a4 * t2));
    return .{ x0 + scale * x, y0 - scale * y };
}

pub const Places = struct {
    arena: Allocator,
    list: []const Place,
    views: []const View,

    pub fn load(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env) Places {
        var list: std.ArrayList(Place) = .empty;
        const path = config.expand(arena, env, cfg.paths.places);
        if (sys.readFile(io, arena, path, 64 << 20)) |bytes| {
            if (json.parseFromSliceLeaky([]const Place, arena, bytes, .{ .ignore_unknown_fields = true })) |ps| {
                list.appendSlice(arena, ps) catch {};
            } else |e| sys.warn("地名", "地名库 {s} 读不进来：{s}", .{ path, @errorName(e) });
        } else |_| {}
        list.appendSlice(arena, cfg.extra_places) catch {};

        var views: std.ArrayList(View) = .empty;
        const dir_path = config.expand(arena, env, cfg.paths.maps);
        if (Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true })) |dir| {
            var it = dir.iterate();
            while (it.next(io) catch null) |e| {
                if (!std.mem.endsWith(u8, e.name, ".json")) continue;
                const file = std.fs.path.join(arena, &.{ dir_path, e.name }) catch continue;
                if (loadView(arena, io, file)) |v| views.append(arena, v) catch {};
            }
        } else |_| {}
        return .{ .arena = arena, .list = list.items, .views = views.items };
    }

    fn loadView(arena: Allocator, io: Io, file: []const u8) ?View {
        const bytes = sys.readFile(io, arena, file, 64 << 20) catch return null;
        const v = common.parse(arena, bytes) catch return null;
        const o = common.getObject(v) orelse return null;
        const name = common.str(o, "name") orelse return null;
        var regions: std.ArrayList([]const u8) = .empty;
        if (common.array(o, "regions")) |rs| for (rs) |r| {
            const ro = common.getObject(r) orelse continue;
            if (common.str(ro, "name")) |n| regions.append(arena, n) catch {};
            if (common.str(ro, "id")) |n| regions.append(arena, n) catch {};
        };
        return .{
            .name = name,
            .slug = common.str(o, "slug") orelse std.fs.path.stem(file),
            .file = file,
            .width = common.num(o, "width") orelse 1920,
            .height = common.num(o, "height") orelse 1080,
            .projection = parseProjection(o),
            .regions = regions.items,
            .hash = dataHash(arena, bytes),
        };
    }

    fn parseProjection(o: json.ObjectMap) Projection {
        const p = common.getObject(common.field(o, "projection") orelse return .none) orelse return .none;
        const kind = common.str(p, "kind") orelse common.str(p, "type") orelse return .none;
        const g = struct {
            fn n(q: json.ObjectMap, keys: []const []const u8) f64 {
                for (keys) |k| if (common.num(q, k)) |x| return x;
                return 0;
            }
        };
        if (std.mem.eql(u8, kind, "lcc")) return .{ .lcc = .{
            .lon0 = g.n(p, &.{ "lon0", "lon_0" }),
            .lat0 = g.n(p, &.{ "lat0", "lat_0" }),
            .lat1 = g.n(p, &.{ "lat1", "lat_1" }),
            .lat2 = g.n(p, &.{ "lat2", "lat_2" }),
            .scale = g.n(p, &.{ "k", "scale" }),
            .x0 = g.n(p, &.{ "x0", "offset_x", "tx" }),
            .y0 = g.n(p, &.{ "y0", "offset_y", "ty" }),
        } };
        if (std.mem.eql(u8, kind, "equal_earth") or std.mem.eql(u8, kind, "eqearth")) return .{ .equal_earth = .{
            .lon0 = g.n(p, &.{ "lon0", "lon_0" }),
            .scale = g.n(p, &.{ "k", "scale" }),
            .x0 = g.n(p, &.{ "x0", "offset_x", "tx" }),
            .y0 = g.n(p, &.{ "y0", "offset_y", "ty" }),
        } };
        return .none;
    }

    pub fn view(self: *const Places, name: []const u8) ?View {
        for (self.views) |v| if (std.mem.eql(u8, v.name, name) or std.mem.eql(u8, v.slug, name)) return v;
        return null;
    }

    /// 查地名：先按编号、标准名、别名精确匹配（拉丁字母不分大小写），再找包含关系。
    pub fn locate(self: *const Places, q: []const u8) ?Place {
        const query = std.mem.trim(u8, q, " \t");
        for (self.list) |p| {
            if (std.mem.eql(u8, p.id, query) or std.mem.eql(u8, p.name, query)) return p;
        }
        for (self.list) |p| {
            for (p.aliases) |a| if (std.ascii.eqlIgnoreCase(a, query)) return p;
        }
        return null;
    }

    /// 查不到时给几个相近的候选。
    pub fn suggest(self: *const Places, q: []const u8, max: usize) []const Place {
        var out: std.ArrayList(Place) = .empty;
        for (self.list) |p| {
            if (out.items.len >= max) break;
            if (std.mem.indexOf(u8, p.name, q) != null or (q.len >= 3 and std.mem.indexOf(u8, q, p.name) != null)) {
                out.append(self.arena, p) catch {};
            }
        }
        return out.items;
    }
};

test "投影的基本性质" {
    // 中央经线上的点 x 等于 x0；纬度越高 y 越小（越靠上）。
    const a = lcc(105, 35, 25, 47, 1000, 960, 540, 105, 35);
    try std.testing.expectApproxEqAbs(@as(f64, 960), a[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 540), a[1], 1e-9);
    const b = lcc(105, 35, 25, 47, 1000, 960, 540, 105, 45);
    try std.testing.expect(b[1] < a[1]);
    const e = equalEarth(150, 100, 960, 540, 150, 0);
    try std.testing.expectApproxEqAbs(@as(f64, 960), e[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 540), e[1], 1e-9);
}

test "与预处理脚本的投影一致（data/map/views 的 test_points）" {
    // 东亚视野：北京
    const a = lcc(113.0, 35.0, 25.0, 47.0, 1609.088101, 1048.4959, 569.6559, 116.4074, 39.9042);
    try std.testing.expectApproxEqAbs(@as(f64, 1120.6854), a[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 433.1219), a[1], 0.01);
    // 世界视野：北京
    const b = equalEarth(150.0, 345.818775, 960.0, 540.0, 116.4074, 39.9042);
    try std.testing.expectApproxEqAbs(@as(f64, 805.0853), b[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 272.7018), b[1], 0.01);
    // 中亚视野：塔什干、乌鲁木齐
    const c = lcc(67.0, 44.0, 37.0, 51.0, 2454.557868, 910.8923, 540.0807, 69.2401, 41.2995);
    try std.testing.expectApproxEqAbs(@as(f64, 982.5283), c[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 653.9803), c[1], 0.01);
    const d = lcc(67.0, 44.0, 37.0, 51.0, 2454.557868, 910.8923, 540.0807, 87.6168, 43.8256);
    try std.testing.expectApproxEqAbs(@as(f64, 1536.7506), d[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 468.6673), d[1], 0.01);
}

test "视野数据散列与 sha256sum 一致" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", dataHash(arena_state.allocator(), "abc"));
}

test "确认状态：没记录、一致、数据变了" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg: config.Config = .{};
    try std.testing.expectEqual(Review.unreviewed, review(&cfg, "zhongya", "abc"));
    try cfg.maps.approved.map.put(arena, "zhongya", " ABC ");
    try cfg.maps.approved.map.put(arena, "riben", "");
    try std.testing.expectEqual(Review.approved, review(&cfg, "zhongya", "abc"));
    try std.testing.expectEqual(Review.stale, review(&cfg, "zhongya", "abd"));
    try std.testing.expectEqual(Review.unreviewed, review(&cfg, "riben", "abc"));
    const v: View = .{ .name = "中亚", .slug = "zhongya", .file = "", .projection = .none, .regions = &.{}, .hash = "abd" };
    try std.testing.expect(std.mem.indexOf(u8, reviewProblem(arena, &cfg, v).?, "确认已失效") != null);
    var v2 = v;
    v2.hash = "abc";
    try std.testing.expect(reviewProblem(arena, &cfg, v2) == null);
}

test "有无确认过的视野：按文件现在的内容算" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const file = try std.fs.path.join(arena, &.{ dir, "zhongya.json" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "{\"name\":\"中亚\"}" });
    const env: config.Env = .{ .root = "/r", .home = "/h", .user_home = "/u" };
    var cfg: config.Config = .{};
    cfg.paths.maps = dir;
    try std.testing.expect(!anyApproved(arena, io, &cfg, env));
    try cfg.maps.approved.map.put(arena, "zhongya", dataHash(arena, "{\"name\":\"中亚\"}"));
    try std.testing.expect(anyApproved(arena, io, &cfg, env));
    // 数据一变，确认就失效。
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "{\"name\":\"中亚\",\"x\":1}" });
    try std.testing.expect(!anyApproved(arena, io, &cfg, env));
    // 不是文件名的键不去读。
    try cfg.maps.approved.map.put(arena, "../x", "00");
    try std.testing.expect(!anyApproved(arena, io, &cfg, env));
}
