//! 生成地名库 data/places.json（`zz locate` 查的就是它）。
//!
//! 来源：Natural Earth 10m 居民点（坐标、英文名、当地文字）+ places_data.zig 里人工核对过的中文名与补充条目。
//! 中文名规则：标准中文名；外国地名用新华社译名；有争议的用中方名称；地区称谓与报纸相同
//! （台湾的城市写“中国台湾”，香港写“中国香港”，澳门写“中国澳门”）。
//!
//!   zzdev map-places [输出文件]        原始数据目录取环境变量 MAPSRC（默认 data/map/src）
//!
//! 属性值的读法、取整与 JSON 的写法都与原先的 Python 版一致，输出逐字节相同。

const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const shp = @import("shp.zig");
const compat = @import("compat.zig");
const data = @import("places_data.zig");
const names = @import("names.zig");
const sys = @import("../../sys.zig");
const Allocator = std.mem.Allocator;

const Place = struct {
    id: []const u8,
    name: []const u8,
    country: []const u8,
    lon: f64,
    lat: f64,
    aliases: []const []const u8,
    kind: []const u8,
};

const Builder = struct {
    arena: Allocator,
    t: *const shp.Table,
    country_ne: *std.StringHashMapUnmanaged([]const u8),
    iso2: *std.StringHashMapUnmanaged([]const u8),
    by: *std.StringHashMapUnmanaged(std.ArrayList(usize)),
    places: std.ArrayList(Place) = .empty,
    seen_ids: std.StringHashMapUnmanaged(void) = .{},
    used: std.StringHashMapUnmanaged(void) = .{},
    problems: std.ArrayList([]const u8) = .empty,
    c: struct { a3: usize, name: usize, name_en: usize, name_zh: usize, lon: usize, lat: usize, pop: usize, feature: usize },

    fn text(b: *const Builder, rec: usize, col: usize) []const u8 {
        return b.t.get(rec, col).str();
    }

    fn countryName(b: *const Builder, a3: []const u8) []const u8 {
        for (names.name_override) |p| if (std.mem.eql(u8, p[0], a3)) return p[1];
        const ne = b.country_ne.get(a3) orelse "";
        return if (ne.len > 0) ne else a3;
    }

    fn placeId(b: *const Builder, a3: []const u8, rec: usize, nm: []const u8) ![]const u8 {
        const en = b.text(rec, b.c.name_en);
        const code = b.iso2.get(a3) orelse try std.ascii.allocLowerString(b.arena, a3);
        return std.fmt.allocPrint(b.arena, "{s}-{s}", .{ code, try compat.slug(b.arena, if (en.len > 0) en else nm) });
    }

    fn usedKey(b: *const Builder, a3: []const u8, nm: []const u8, lon: f64) ![]const u8 {
        return std.fmt.allocPrint(b.arena, "{s}\x1f{s}\x1f{s}", .{ a3, nm, try compat.repr(b.arena, try compat.round(b.arena, lon, 2)) });
    }

    fn aliasesOf(b: *const Builder, rec: usize, zh: []const u8) ![]const []const u8 {
        const a = b.arena;
        var al: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "NAME_EN", "NAME", "NAMEASCII", "NAMEALT", "NAME_ZHT" }) |k| {
            var it = std.mem.splitScalar(u8, compat.strip(b.t.text(rec, k)), '|');
            while (it.next()) |raw| {
                const part = compat.strip(raw);
                if (part.len == 0 or std.mem.eql(u8, part, zh) or hasIn(al.items, part)) continue;
                try al.append(a, part);
            }
        }
        const a3 = b.text(rec, b.c.a3);
        const nm = b.text(rec, b.c.name);
        if (localField(a3)) |lf| {
            const v = b.t.text(rec, lf);
            if (v.len > 0 and !hasIn(al.items, v)) try al.append(a, v);
        }
        for (aliasList(&data.extra_aliases, a3, nm)) |x| {
            if (!std.mem.eql(u8, x, zh) and !hasIn(al.items, x)) try al.append(a, x);
        }
        const drop = aliasList(&data.alias_drop, a3, nm);
        if (drop.len == 0) return al.items;
        var kept: std.ArrayList([]const u8) = .empty;
        for (al.items) |x| if (!hasIn(drop, x)) try kept.append(a, x);
        return kept.items;
    }

    fn add(b: *Builder, id0: []const u8, name: []const u8, country: []const u8, lon: f64, lat: f64, kind: []const u8, aliases: []const []const u8) !void {
        var id = id0;
        var i: usize = 2;
        while (b.seen_ids.contains(id)) : (i += 1) id = try std.fmt.allocPrint(b.arena, "{s}-{d}", .{ id0, i });
        try b.seen_ids.put(b.arena, id, {});
        try b.places.append(b.arena, .{
            .id = id,
            .name = name,
            .country = country,
            .lon = try compat.round(b.arena, lon, 4),
            .lat = try compat.round(b.arena, lat, 4),
            .aliases = aliases,
            .kind = kind,
        });
    }

    fn lonOf(b: *const Builder, rec: usize) ?f64 {
        return b.t.get(rec, b.c.lon).num();
    }

    fn latOf(b: *const Builder, rec: usize) ?f64 {
        return b.t.get(rec, b.c.lat).num();
    }
};

fn pairIn(list: []const names.Pair, a: []const u8, b: []const u8) bool {
    for (list) |p| if (std.mem.eql(u8, p[0], a) and std.mem.eql(u8, p[1], b)) return true;
    return false;
}

fn aliasList(list: []const data.Aliases, a3: []const u8, name: []const u8) []const []const u8 {
    for (list) |e| if (std.mem.eql(u8, e.country, a3) and std.mem.eql(u8, e.name, name)) return e.aliases;
    return &.{};
}

/// 各国“当地文字的名称”放在哪个字段（原表里 THA 对应 None，即没有）。
fn localField(a3: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "JPN", "NAME_JA" }, .{ "KOR", "NAME_KO" }, .{ "PRK", "NAME_KO" }, .{ "VNM", "NAME_VI" }, .{ "RUS", "NAME_RU" },
        .{ "IDN", "NAME_ID" }, .{ "KAZ", "NAME_RU" }, .{ "UZB", "NAME_RU" }, .{ "KGZ", "NAME_RU" }, .{ "TJK", "NAME_RU" },
        .{ "TKM", "NAME_RU" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], a3)) return m[1];
    return null;
}

fn hasIn(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn upperAscii3(s: []const u8) bool {
    if (s.len != 3) return false;
    for (s) |c| if (!(c >= 'A' and c <= 'Z')) return false;
    return true;
}

fn popOf(t: *const shp.Table, col: usize, rec: usize) i64 {
    return switch (t.get(rec, col)) {
        .int => |v| v,
        else => 0,
    };
}

pub fn run(ctx: *Ctx) !u8 {
    const arena = ctx.arena;
    const io = ctx.io;
    const out_path = if (ctx.args.len > 0) ctx.args[0] else "data/places.json";
    const src = ctx.env("MAPSRC") orelse "data/map/src";

    const countries = try load(io, arena, src, "ne_10m_admin_0_countries_chn");
    const places_tbl = try load(io, arena, src, "ne_10m_populated_places");

    // 国家代码 → Natural Earth 的中文名、两位代码。
    var country_ne = std.StringHashMapUnmanaged([]const u8){};
    var iso2 = std.StringHashMapUnmanaged([]const u8){};
    const a3c = countries.col("ADM0_A3") orelse return fail("国家数据里没有 ADM0_A3");
    const zh_c = countries.col("NAME_ZH") orelse return fail("国家数据里没有 NAME_ZH");
    const iso_c = countries.col("ISO_A2_EH") orelse return fail("国家数据里没有 ISO_A2_EH");
    for (0..countries.records.len) |i| {
        const a3 = countries.get(i, a3c).str();
        try country_ne.put(arena, a3, countries.get(i, zh_c).str());
        const iso = countries.get(i, iso_c).str();
        const code = if (std.mem.eql(u8, iso, "-99") or iso.len == 0) a3 else iso;
        try iso2.put(arena, a3, try std.ascii.allocLowerString(arena, code));
    }
    for ([_][2][]const u8{ .{ "TWN", "tw" }, .{ "HKG", "hk" }, .{ "MAC", "mo" }, .{ "CHN", "cn" } }) |m| try iso2.put(arena, m[0], m[1]);

    // (国家, 英文名) → 各条记录，按文件顺序。
    var by = std.StringHashMapUnmanaged(std.ArrayList(usize)){};
    const a3p = places_tbl.col("ADM0_A3") orelse return fail("居民点数据里没有 ADM0_A3");
    const name_c = places_tbl.col("NAME") orelse return fail("居民点数据里没有 NAME");
    for (0..places_tbl.records.len) |i| {
        const key = try std.fmt.allocPrint(arena, "{s}\x1f{s}", .{ places_tbl.get(i, a3p).str(), places_tbl.get(i, name_c).str() });
        const gop = try by.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, i);
    }

    var b = Builder{
        .arena = arena,
        .t = &places_tbl,
        .country_ne = &country_ne,
        .iso2 = &iso2,
        .by = &by,
        .c = .{
            .a3 = a3p,
            .name = name_c,
            .name_en = places_tbl.col("NAME_EN") orelse return fail("居民点数据里没有 NAME_EN"),
            .name_zh = places_tbl.col("NAME_ZH") orelse return fail("居民点数据里没有 NAME_ZH"),
            .lon = places_tbl.col("LONGITUDE") orelse return fail("居民点数据里没有 LONGITUDE"),
            .lat = places_tbl.col("LATITUDE") orelse return fail("居民点数据里没有 LATITUDE"),
            .pop = places_tbl.col("POP_MAX") orelse return fail("居民点数据里没有 POP_MAX"),
            .feature = places_tbl.col("FEATURECLA") orelse return fail("居民点数据里没有 FEATURECLA"),
        },
    };

    // 首都：Natural Earth 里标为 Admin-0 capital 的点。
    for (0..places_tbl.records.len) |i| {
        const a3 = b.text(i, b.c.a3);
        const nm = b.text(i, b.c.name);
        if (std.mem.indexOf(u8, b.text(i, b.c.feature), "Admin-0 capital") == null or pairIn(&data.capital_skip, a3, nm)) continue;
        const kind: []const u8 = if (pairIn(&data.not_capital, a3, nm)) "城市" else "首都";
        var zh = b.text(i, b.c.name_zh);
        for (data.capital_zh) |c| {
            if (std.mem.eql(u8, c.country, a3) and std.mem.eql(u8, c.name, nm)) zh = c.zh;
        }
        const lon = b.lonOf(i) orelse return fail("居民点的经度读不了");
        const lat = b.latOf(i) orelse return fail("居民点的纬度读不了");
        try b.add(try b.placeId(a3, i, nm), zh, b.countryName(a3), lon, lat, kind, try b.aliasesOf(i, zh));
        try b.used.put(arena, try b.usedKey(a3, nm, lon), {});
    }

    // 城市：按国家列 Natural Earth 的英文名。
    for (data.cities) |group| {
        const a3 = group.country;
        for (group.items) |item| {
            const nm = item.name;
            const key = try std.fmt.allocPrint(arena, "{s}\x1f{s}", .{ a3, nm });
            var cands: []const usize = if (by.get(key)) |l| l.items else &.{};
            if (item.hint) |h| {
                var filtered: std.ArrayList(usize) = .empty;
                for (cands) |c| {
                    const lon = b.lonOf(c) orelse continue;
                    if (@abs(lon - h) < 0.05) try filtered.append(arena, c);
                }
                cands = filtered.items;
            }
            if (cands.len == 0) {
                try b.problems.append(arena, try std.fmt.allocPrint(arena, "找不到 {s} {s}", .{ a3, nm }));
                continue;
            }
            // 取人口最大的（并列时取先出现的）。
            var best = cands[0];
            var best_pop = popOf(&places_tbl, b.c.pop, best);
            for (cands[1..]) |c| {
                const p = popOf(&places_tbl, b.c.pop, c);
                if (p > best_pop) {
                    best = c;
                    best_pop = p;
                }
            }
            const lon = b.lonOf(best) orelse return fail("居民点的经度读不了");
            const lat = b.latOf(best) orelse return fail("居民点的纬度读不了");
            const ukey = try b.usedKey(a3, nm, lon);
            if (b.used.contains(ukey)) {
                // 已作为首都收录；有人工中文名时改名。
                if (item.zh) |zh| {
                    const lon4 = try compat.round(arena, lon, 4);
                    const lat4 = try compat.round(arena, lat, 4);
                    for (b.places.items) |*p| {
                        if (p.lon == lon4 and p.lat == lat4) p.name = zh;
                    }
                }
                continue;
            }
            try b.used.put(arena, ukey, {});
            const zh = item.zh orelse b.text(best, b.c.name_zh);
            try b.add(try b.placeId(a3, best, nm), zh, b.countryName(a3), lon, lat, "城市", try b.aliasesOf(best, zh));
        }
    }

    // 人工补充。
    for (data.manual) |m| {
        const country = if (upperAscii3(m.country)) b.countryName(m.country) else m.country;
        try b.add(m.id, m.name, country, m.lon, m.lat, m.kind, m.aliases);
    }

    // 自查：同名同国只留一个。
    for (b.places.items, 0..) |p, i| {
        for (b.places.items[i + 1 ..]) |q| {
            if (std.mem.eql(u8, p.name, q.name) and std.mem.eql(u8, p.country, q.country)) {
                try b.problems.append(arena, try std.fmt.allocPrint(arena, "重名：{s}（{s}） {s} {s}", .{ p.name, p.country, p.id, q.id }));
            }
        }
    }

    // 写出：与 json.dumps(places, ensure_ascii=False, indent=1) 相同。
    var aw: std.Io.Writer.Allocating = .init(arena);
    try writeJson(&aw.writer, arena, b.places.items);
    try sys.writeAtomic(io, arena, out_path, aw.written());

    for (b.problems.items) |p| std.debug.print("！{s}\n", .{p});
    std.debug.print("{d} 条 → {s}\n", .{ b.places.items.len, out_path });
    return 0;
}

fn writeJson(w: *std.Io.Writer, arena: Allocator, places: []const Place) !void {
    try w.writeAll("[");
    for (places, 0..) |p, i| {
        try w.writeAll(if (i == 0) "\n" else ",\n");
        try w.writeAll(" {\n  \"id\": ");
        try compat.jsonString(w, p.id);
        try w.writeAll(",\n  \"name\": ");
        try compat.jsonString(w, p.name);
        try w.writeAll(",\n  \"country\": ");
        try compat.jsonString(w, p.country);
        try w.writeAll(",\n  \"lon\": ");
        try compat.jsonFloat(arena, w, p.lon);
        try w.writeAll(",\n  \"lat\": ");
        try compat.jsonFloat(arena, w, p.lat);
        try w.writeAll(",\n  \"aliases\": ");
        if (p.aliases.len > 0) {
            try w.writeAll("[");
            for (p.aliases, 0..) |a, j| {
                try w.writeAll(if (j == 0) "\n   " else ",\n   ");
                try compat.jsonString(w, a);
            }
            try w.writeAll("\n  ]");
        } else try w.writeAll("[]");
        try w.writeAll(",\n  \"kind\": ");
        try compat.jsonString(w, p.kind);
        try w.writeAll("\n }");
    }
    try w.writeAll("\n]");
}

fn load(io: std.Io, arena: Allocator, src: []const u8, name: []const u8) !shp.Table {
    const shp_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.shp", .{ src, name, name });
    const dbf_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.dbf", .{ src, name, name });
    const shp_bytes = sys.readFile(io, arena, shp_path, 1 << 30) catch |e| {
        std.debug.print("读不了 {s}：{s}（原始数据目录用环境变量 MAPSRC 指定）\n", .{ shp_path, @errorName(e) });
        return e;
    };
    const dbf_bytes = try sys.readFile(io, arena, dbf_path, 1 << 30);
    return shp.parse(arena, shp_bytes, dbf_bytes);
}

fn fail(msg: []const u8) u8 {
    std.debug.print("{s}\n", .{msg});
    return 1;
}
