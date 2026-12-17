//! 地图比对材料（M5、P1）：`zz map-review` 给每个视野出一张比对图与一份比对清单，供人对照
//! 自然资源部标准地图服务上同范围的标准地图逐项确认。比对图走成片的地图模板（templates/video 的
//! map 与 lib/mapdraw.typ），与片子里看到的一样。人确认后把视野数据的散列写进配置 maps.approved，
//! map 模板才对这个视野启用；数据一变，散列对不上，确认就失效（见 mapview.review）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const storyboard = @import("storyboard.zig");
const frames = @import("frames.zig");
const compose = @import("compose.zig");
const mapview = @import("mapview.zig");
const sys = @import("sys.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Failed = app_mod.Failed;
const Allocator = std.mem.Allocator;

/// 第一版 M1 对地图画法的要求，逐条比对（与 data/map/说明.md 第 5 节一致，改一处要同时改另一处）。
pub const checklist = [_][]const u8{
    "国界线与未定国界的画法（中印、中不边界，克什米尔）",
    "台湾岛、海南岛、钓鱼岛及其附属岛屿、赤尾屿等是否完整并与大陆同色",
    "南海诸岛附图：范围、断续线（十段线）的位置与形状、比例",
    "藏南、阿克赛钦的归属表示",
    "地名用字与称谓（data/map/说明.md 第 2 节的规则），尤其“中国台湾”“中国香港”“中国澳门”",
    "视野边缘是否截断了上述任何要素",
};

/// 去哪里查标准地图（只给网站与查法；编号必须由人查到后填写，程序不给、也不猜）。
pub const standard_map_site = "http://bzdt.ch.mnr.gov.cn/";

/// 个别视野另要留意的地方（处理数据时的取舍，供比对时参考）。
const Note = struct { slug: []const u8, notes: []const []const u8 };
const view_notes = [_]Note{
    .{ .slug = "zhongya", .notes = &.{
        "范围：哈萨克斯坦、乌兹别克斯坦、吉尔吉斯斯坦、塔吉克斯坦、土库曼斯坦全境，连同里海东岸与中国新疆西部（到乌鲁木齐以东）",
        "塔吉克斯坦以南的克什米尔北部必然入画；为使克什米尔的注记不被画面截断，画面南到约 32°N，含阿富汗、巴基斯坦北部与西藏西北部",
        "只含中国的一部分，按区域图处理，不附南海诸岛附图：请核对标准地图里同类区域图的做法",
        "中国与哈萨克斯坦、吉尔吉斯斯坦、塔吉克斯坦、阿富汗以及克什米尔地区的边界，尤其帕米尔一段",
        "里海、黑海按水域画；咸海、巴尔喀什湖、伊塞克湖等湖泊与别的视野一样不单独画（Natural Earth 的国家面里湖泊算陆地）",
    } },
};

fn notesFor(slug: []const u8) []const []const u8 {
    for (view_notes) |n| if (std.mem.eql(u8, n.slug, slug)) return n.notes;
    return &.{};
}

// ───────────────────────────── 视野数据里的事实（给比对清单作提示） ─────────────────────────────

pub const Facts = struct {
    projection: []const u8 = "",
    nominal_scale: f64 = 0,
    regions: []const []const u8 = &.{},
    region_ids: []const []const u8 = &.{},
    /// 各类界线的段数，按 mapdraw.typ 的画线顺序。
    lines: []const LineCount = &.{},
    labels: []const []const u8 = &.{},
    inset: ?[]const u8 = null,

    pub const LineCount = struct { kind: []const u8, count: usize };

    pub fn hasRegion(f: Facts, id: []const u8) bool {
        for (f.region_ids) |r| if (std.mem.eql(u8, r, id)) return true;
        return false;
    }

    pub fn lineCount(f: Facts, kind: []const u8) usize {
        for (f.lines) |l| if (std.mem.eql(u8, l.kind, kind)) return l.count;
        return 0;
    }
};

const line_kinds = [_][]const u8{ "国界", "未定界", "停火线", "军事分界线", "特别行政区界", "断续线", "海岸线" };

/// 从视野 JSON 里取出比对时要看的事实。
pub fn viewFacts(arena: Allocator, bytes: []const u8) Facts {
    var f: Facts = .{};
    const v = common.parse(arena, bytes) catch return f;
    const o = common.getObject(v) orelse return f;
    f.nominal_scale = common.num(o, "nominal_scale") orelse 0;
    if (common.field(o, "projection")) |pv| if (common.getObject(pv)) |p| {
        const kind = common.str(p, "kind") orelse "";
        const lon0 = common.num(p, "lon0") orelse 0;
        f.projection = if (std.mem.eql(u8, kind, "lcc"))
            std.fmt.allocPrint(arena, "兰伯特等角圆锥（中央经线 {d}°E，标准纬线 {d}°N、{d}°N）", .{ lon0, common.num(p, "lat1") orelse 0, common.num(p, "lat2") orelse 0 }) catch ""
        else
            std.fmt.allocPrint(arena, "Equal Earth（中央经线 {d}°E）", .{lon0}) catch "";
    };
    var names: std.ArrayList([]const u8) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    if (common.array(o, "regions")) |rs| for (rs) |r| {
        const ro = common.getObject(r) orelse continue;
        if (common.str(ro, "name")) |n| names.append(arena, n) catch {};
        if (common.str(ro, "id")) |n| ids.append(arena, n) catch {};
    };
    f.regions = names.items;
    f.region_ids = ids.items;
    var counts: std.ArrayList(Facts.LineCount) = .empty;
    const ls = common.array(o, "lines") orelse &.{};
    for (line_kinds) |k| {
        var n: usize = 0;
        for (ls) |l| if (common.getObject(l)) |lo| {
            if (std.mem.eql(u8, common.str(lo, "kind") orelse "", k)) n += 1;
        };
        if (n > 0) counts.append(arena, .{ .kind = k, .count = n }) catch {};
    }
    f.lines = counts.items;
    var labels: std.ArrayList([]const u8) = .empty;
    if (common.array(o, "labels")) |lb| for (lb) |l| if (common.getObject(l)) |lo| {
        if (common.str(lo, "text")) |t| labels.append(arena, t) catch {};
    };
    f.labels = labels.items;
    if (common.field(o, "inset")) |iv| if (common.getObject(iv)) |ino| {
        f.inset = common.str(ino, "name") orelse "附图";
    };
    return f;
}

/// 几个要素的大致位置（只用来提示它在不在画面里，不进成片）。
const Probe = struct { name: []const u8, lon: f64, lat: f64 };
const probes = [_]Probe{
    .{ .name = "台湾岛", .lon = 120.96, .lat = 23.7 },
    .{ .name = "钓鱼岛", .lon = 123.476, .lat = 25.743 },
    .{ .name = "海南岛", .lon = 109.8, .lat = 19.2 },
    .{ .name = "黄岩岛", .lon = 117.76, .lat = 15.15 },
    .{ .name = "曾母暗沙", .lon = 112.28, .lat = 3.97 },
    .{ .name = "藏南", .lon = 93.5, .lat = 27.8 },
    .{ .name = "阿克赛钦", .lon = 79.3, .lat = 35.2 },
};

fn inFrame(v: mapview.View, p: Probe) bool {
    const xy = v.project(p.lon, p.lat);
    return xy[0] >= 0 and xy[0] <= v.width and xy[1] >= 0 and xy[1] <= v.height;
}

fn probeNote(arena: Allocator, v: mapview.View, names: []const []const u8) []const u8 {
    var inside: std.ArrayList(u8) = .empty;
    var outside: std.ArrayList(u8) = .empty;
    for (names) |n| for (probes) |p| if (std.mem.eql(u8, p.name, n)) {
        const list = if (inFrame(v, p)) &inside else &outside;
        if (list.items.len > 0) list.appendSlice(arena, "、") catch {};
        list.appendSlice(arena, p.name) catch {};
    };
    if (inside.items.len == 0) return std.fmt.allocPrint(arena, "主图里没有{s}", .{outside.items}) catch "";
    if (outside.items.len == 0) return std.fmt.allocPrint(arena, "主图里有{s}", .{inside.items}) catch "";
    return std.fmt.allocPrint(arena, "主图里有{s}；没有{s}", .{ inside.items, outside.items }) catch "";
}

// ───────────────────────────── 比对清单 ─────────────────────────────

pub const Entry = struct {
    view: mapview.View,
    facts: Facts,
    status: mapview.Review,
    /// 比对图的文件名（与清单同目录）；没出成时为 null。
    image: ?[]const u8,
};

fn joinNames(arena: Allocator, list: []const []const u8) []const u8 {
    return std.mem.join(arena, "、", list) catch "";
}

/// 名义比例尺写成 1:9,967,039。
fn grouped(arena: Allocator, x: f64) []const u8 {
    const n: u64 = @intFromFloat(@max(0, @round(x)));
    const digits = std.fmt.allocPrint(arena, "{d}", .{n}) catch return "";
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) out.append(arena, ',') catch {};
        out.append(arena, c) catch {};
    }
    return out.items;
}

/// 每一条清单项下面附的“数据里的情况”。
fn hint(arena: Allocator, i: usize, e: Entry) []const u8 {
    const f = e.facts;
    const v = e.view;
    return switch (i) {
        0 => blk: {
            var parts: std.ArrayList(u8) = .empty;
            for (f.lines) |l| {
                if (std.mem.eql(u8, l.kind, "海岸线") or std.mem.eql(u8, l.kind, "断续线")) continue;
                if (parts.items.len > 0) parts.appendSlice(arena, "、") catch {};
                parts.print(arena, "{s} {d} 段", .{ l.kind, l.count }) catch {};
            }
            const kas = if (f.hasRegion("KAS")) "；克什米尔单独成区（不着色），两控制区沿停火线与同中国接壤处有印、巴色带" else "；画面里没有克什米尔";
            break :blk std.fmt.allocPrint(arena, "数据里：{s}{s}", .{ if (parts.items.len > 0) parts.items else "没有界线", kas }) catch "";
        },
        1 => blk: {
            const tw = if (f.hasRegion("TWN")) "数据里有“中国台湾”区域（中国的下级区域），比对图着色“中国”时一并着色" else "数据里没有台湾岛";
            break :blk std.fmt.allocPrint(arena, "{s}；{s}", .{ tw, probeNote(arena, v, &.{ "台湾岛", "钓鱼岛", "海南岛" }) }) catch "";
        },
        2 => if (f.inset) |name|
            std.fmt.allocPrint(arena, "有附图“{s}”（画面右下角）；主图里断续线 {d} 段", .{ name, f.lineCount("断续线") }) catch ""
        else if (f.lineCount("断续线") > 0)
            std.fmt.allocPrint(arena, "没有附图，南海诸岛在主图里表示：断续线 {d} 段；{s}", .{ f.lineCount("断续线"), probeNote(arena, v, &.{ "黄岩岛", "曾母暗沙" }) }) catch ""
        else
            "本视野不含南海诸岛（数据里没有断续线，也没有附图），可记“不涉及”",
        3 => std.fmt.allocPrint(arena, "{s}（位置只是大致的提示点）", .{probeNote(arena, v, &.{ "藏南", "阿克赛钦" })}) catch "",
        4 => std.fmt.allocPrint(arena, "区域名（成片里只在着色时显示）共 {d} 个：{s}；注记：{s}", .{ f.regions.len, joinNames(arena, f.regions), if (f.labels.len > 0) joinNames(arena, f.labels) else "无" }) catch "",
        else => "四条边与四个角都要看，附图的边框也算",
    };
}

/// 写比对清单（Markdown）：每个视野一节。
pub fn writeChecklist(arena: Allocator, w: *std.Io.Writer, entries: []const Entry, date: []const u8) !void {
    try w.print("# 地图视野比对清单\n\n生成日期：{s}（`zz map-review`）。\n\n", .{date});
    try w.writeAll(
        \\地图在人逐项比对、确认之前不能用（第一版 M5，第二版 P1）。做法：
        \\
        \\1. 看每个视野的比对图（与成片里的地图画法相同：1920×1080，左上角是片头标识与日期；有中国的视野把“中国”着色，
        \\   中国台湾、中国香港、中国澳门随之同色；不标地点、不加标题）。
        \\2. 到自然资源部“标准地图服务”网站找同范围的标准地图，把编号填在该节里，逐条比对下面的清单并勾选。
        \\3. 一个视野全部通过后，把该节末尾的配置写进 `config/zhenzhen.json`（或 `~/.config/zhenzhen/config.json`）的
        \\   `maps.approved`，并在 `data/map/说明.md` 第 5 节记下核对人、日期与所用标准地图的审图号。
        \\
        \\散列是视野数据文件（`data/map/views/<视野>.json`）的 SHA-256，可以用 `sha256sum` 自己核对。数据一变（重新生成、
        \\手改），散列就对不上，确认自动失效，要重新出材料、重新比对。比对图的画法由 `templates/video/lib/mapdraw.typ` 决定，
        \\改了它也应重新比对。
        \\
        \\| 视野 | 名称 | 状态 | 散列（前 16 位） | 比对图 |
        \\| --- | --- | --- | --- | --- |
        \\
    );
    for (entries) |e| {
        try w.print("| `{s}` | {s} | {s} | `{s}` | {s} |\n", .{ e.view.slug, e.view.name, e.status.label(), e.view.hash[0..@min(16, e.view.hash.len)], e.image orelse "（没出成）" });
    }
    for (entries) |e| {
        const v = e.view;
        const f = e.facts;
        try w.print("\n## {s}（{s}）\n\n", .{ v.name, v.slug });
        if (e.image) |img| try w.print("![{s}]({s})\n\n", .{ v.name, img }) else try w.writeAll("（比对图没有出成，见 zz 的报错）\n\n");
        try w.print("- 数据：`data/map/views/{s}`\n", .{std.fs.path.basename(v.file)});
        try w.print("- 散列（SHA-256）：`{s}`\n", .{v.hash});
        try w.print("- 状态：{s}\n", .{e.status.label()});
        if (f.projection.len > 0) try w.print("- 投影：{s}；名义比例尺约 1:{s}（按 1920 像素宽的画面约 0.5 米宽估算）\n", .{ f.projection, grouped(arena, f.nominal_scale) });
        try w.print("- 附图：{s}\n", .{f.inset orelse "无"});
        const notes = notesFor(v.slug);
        if (notes.len > 0) {
            try w.writeAll("\n本视野另要留意：\n\n");
            for (notes) |n| try w.print("- {s}\n", .{n});
        }
        try w.writeAll("\n### 比对清单（第一版 M1）\n\n");
        for (checklist, 0..) |item, i| {
            try w.print("- [ ] {d}. {s}\n  - {s}\n", .{ i + 1, item, hint(arena, i, e) });
        }
        try w.writeAll("\n### 标准地图\n\n");
        try w.writeAll("- 自然资源部标准地图服务上同范围的标准地图编号：＿＿＿＿＿＿（待人查填）\n");
        try w.print("- 去哪里查：自然资源部“标准地图服务”网站 <{s}>，在中国地图、世界地图等分类里找覆盖同一范围的标准地图，" ++
            "记下图上的审图号（形如 GS(年份)编号号）。必须是在网站上查到的编号，不要凭记忆或推测填写。\n", .{standard_map_site});
        try w.writeAll("\n### 结论\n\n");
        try w.writeAll("- [ ] 全部通过\n- 不通过的条目与问题：＿＿＿＿＿＿\n- 核对人：＿＿＿＿　日期：＿＿＿＿\n");
        try w.writeAll("- 全部通过后写进配置（只对上面这个散列的数据有效）：\n\n");
        try w.print("```json\n{{\"maps\": {{\"approved\": {{\"{s}\": \"{s}\"}}}}}}\n```\n", .{ v.slug, v.hash });
    }
}

// ───────────────────────────── 命令 ─────────────────────────────

fn lessView(_: void, a: mapview.View, b: mapview.View) bool {
    const oa = mapview.orderOf(a.slug);
    const ob = mapview.orderOf(b.slug);
    if (oa != ob) return oa < ob;
    return std.mem.lessThan(u8, a.slug, b.slug);
}

/// `{"out": 目录, "views"?: ["zhongya", …]}`：给每个视野出比对图 `<out>/<视野>.png`，比对清单 `<out>/checklist.md`。
pub fn mapReviewCmd(app: *App) !Reply {
    const a = app.arena;
    const io = app.io;
    const out_dir = sys.absolute(io, a, app.expand(try app.need("out", "放比对图与比对清单的目录")));
    try sys.mkdirp(io, out_dir);
    const places = app.places();

    // 选视野：默认全部。
    var all: std.ArrayList(mapview.View) = .empty;
    try all.appendSlice(a, places.views);
    std.mem.sort(mapview.View, all.items, {}, lessView);
    if (all.items.len == 0) return app.fail("没有地图视野：{s} 里没有视野文件（配置 paths.maps）", .{app.expand(app.cfg.paths.maps)});
    var chosen: std.ArrayList(mapview.View) = .empty;
    const wanted = app_mod.stringList(a, common.field(app.req, "views"));
    if (wanted.len == 0) {
        try chosen.appendSlice(a, all.items);
    } else for (wanted) |name| {
        const v = places.view(name) orelse {
            var slugs: std.ArrayList([]const u8) = .empty;
            for (all.items) |x| try slugs.append(a, x.slug);
            return app.fail("没有地图视野“{s}”（可用：{s}）", .{ name, joinNames(a, slugs.items) });
        };
        for (chosen.items) |c| {
            if (std.mem.eql(u8, c.slug, v.slug)) break;
        } else try chosen.append(a, v);
    }
    std.mem.sort(mapview.View, chosen.items, {}, lessView);

    // 每个视野一个地图画面：不标地点、不加标题；有中国的着色“中国”，便于核对同色。
    var assets: json.ObjectMap = .empty;
    var scenes = json.Array.init(a);
    for (chosen.items) |v| {
        const aid = try std.fmt.allocPrint(a, "map-{s}", .{v.slug});
        var asset: json.ObjectMap = .empty;
        try asset.put(a, "kind", .{ .string = "map" });
        try asset.put(a, "view", .{ .string = v.slug });
        var hl = json.Array.init(a);
        if (v.hasRegion("CHN")) try hl.append(.{ .string = "中国" });
        try asset.put(a, "highlight", .{ .array = hl });
        try asset.put(a, "pins", .{ .array = json.Array.init(a) });
        try assets.put(a, aid, .{ .object = asset });
        var data: json.ObjectMap = .empty;
        try data.put(a, "map", .{ .string = aid });
        var scene: json.ObjectMap = .empty;
        try scene.put(a, "id", .{ .string = v.slug });
        try scene.put(a, "template", .{ .string = "map" });
        try scene.put(a, "data", .{ .object = data });
        try scene.put(a, "steps", .{ .integer = 1 });
        try scene.put(a, "min_seconds", .{ .integer = 1 });
        try scenes.append(.{ .object = scene });
    }
    const date = sys.today(a);
    var top: json.ObjectMap = .empty;
    try top.put(a, "version", .{ .integer = storyboard.current_version });
    try top.put(a, "id", .{ .string = "map-review" });
    try top.put(a, "title", .{ .string = "地图比对" });
    try top.put(a, "date", .{ .string = date });
    try top.put(a, "assets", .{ .object = assets });
    try top.put(a, "scenes", .{ .array = scenes });
    var opts = app.options(out_dir);
    opts.require_bookends = false;
    opts.max_scene_seconds = null;
    opts.map_review = true;
    const sb = storyboard.load(a, .{ .object = top }, opts, &app.problems) orelse return Failed;

    const tdir = app.expand(app.cfg.paths.templates);
    const ctx: frames.Context = .{
        .arena = a,
        .io = io,
        .cfg = &app.cfg,
        .env = app.env,
        .sb = &sb,
        .work = app.expand("$ZZ_HOME/cache/map-review"),
        .size = .{ .width = 1920, .height = 1080 },
        .templates_hash = frames.templatesHash(a, io, tdir),
        .places = places,
    };
    const n = sb.scenes.len;
    const jsons = try a.alloc([]const u8, n);
    for (sb.scenes, 0..) |s, i| jsons[i] = try frames.sceneJson(&ctx, s, &app.problems);
    if (!app.problems.ok()) return Failed;
    const results = try a.alloc(?frames.Rendered, n);
    const errors = try a.alloc(?[]const u8, n);
    @memset(results, null);
    @memset(errors, null);
    const t0 = sys.now();
    const cpus = std.Thread.getCpuCount() catch 4;
    frames.renderAll(.{ .ctx = &ctx, .scenes = sb.scenes, .jsons = jsons, .results = results, .errors = errors }, @max(1, @min(n, cpus / 2)));
    sys.log("地图比对", "{d} 个视野的比对图渲染完，用时 {d:.1} 秒", .{ n, sys.now() - t0 });

    const Out = struct { slug: []const u8, name: []const u8, file: []const u8, sha256: []const u8, status: []const u8, approved: bool, image: ?[]const u8, checklist: []const u8 };
    const checklist_path = try std.fs.path.join(a, &.{ out_dir, "checklist.md" });
    var entries: std.ArrayList(Entry) = .empty;
    var outs: std.ArrayList(Out) = .empty;
    for (chosen.items, 0..) |v, i| {
        var image: ?[]const u8 = null;
        if (results[i]) |r| {
            const name = try std.fmt.allocPrint(a, "{s}.png", .{v.slug});
            const png = try std.fs.path.join(a, &.{ out_dir, name });
            var still_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer still_arena.deinit();
            if (compose.still(still_arena.allocator(), io, app.cfg.paths.ffmpeg, r.bases[0], r.base_width, r.base_height, r.overlays[0], 1920, 1080, png)) {
                image = name;
            } else |e| app.problems.add("视野 {s}：合成比对图失败：{s}", .{ v.slug, @errorName(e) });
        } else app.problems.add("视野 {s}：比对图渲染失败：{s}（Typst 的报错见标准错误）", .{ v.slug, errors[i] orelse "原因不明" });
        const bytes: []const u8 = sys.readFile(io, a, v.file, 64 << 20) catch "";
        const status = mapview.review(&app.cfg, v.slug, v.hash);
        try entries.append(a, .{ .view = v, .facts = viewFacts(a, bytes), .status = status, .image = image });
        try outs.append(a, .{
            .slug = v.slug,
            .name = v.name,
            .file = v.file,
            .sha256 = v.hash,
            .status = status.label(),
            .approved = status == .approved,
            .image = if (image) |nm| try std.fs.path.join(a, &.{ out_dir, nm }) else null,
            .checklist = checklist_path,
        });
    }
    var aw: std.Io.Writer.Allocating = .init(a);
    try writeChecklist(a, &aw.writer, entries.items, date);
    try sys.writeAtomic(io, a, checklist_path, aw.written());
    sys.log("地图比对", "比对清单：{s}", .{checklist_path});
    const ok = app.problems.ok();
    return .{ .ok = ok, .body = try common.stringify(a, .{
        .ok = ok,
        .problems = app.problems.slice(),
        .out = out_dir,
        .checklist = checklist_path,
        .views = outs.items,
        .note = "逐项比对通过后，把视野的 sha256 写进配置 maps.approved（视野名 → 散列）；数据一变确认就失效",
    }) };
}

// ───────────────────────────── 测试 ─────────────────────────────

const sample_view =
    \\{"name":"中亚","slug":"zhongya","width":1920,"height":1080,"nominal_scale":9967039,
    \\ "projection":{"kind":"lcc","lon0":67.0,"lat0":44.0,"lat1":37.0,"lat2":51.0,"k":2454.557868,"x0":910.8923,"y0":540.0807},
    \\ "regions":[{"id":"CHN","name":"中国","polygons":[]},{"id":"KAZ","name":"哈萨克斯坦","polygons":[]},{"id":"KAS","name":"克什米尔","polygons":[]}],
    \\ "lines":[{"kind":"国界","points":[]},{"kind":"国界","points":[]},{"kind":"未定界","points":[]},{"kind":"海岸线","points":[]}],
    \\ "labels":[{"text":"里海","kind":"海域","x":1,"y":2},{"text":"克什米尔","kind":"地区","x":1,"y":2}]}
;

test "视野事实：投影、区域、界线、注记" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = viewFacts(arena, sample_view);
    try std.testing.expectEqual(@as(usize, 3), f.regions.len);
    try std.testing.expect(f.hasRegion("KAS"));
    try std.testing.expectEqual(@as(usize, 2), f.lineCount("国界"));
    try std.testing.expectEqual(@as(usize, 0), f.lineCount("断续线"));
    try std.testing.expect(f.inset == null);
    try std.testing.expect(std.mem.indexOf(u8, f.projection, "67°E") != null);
    try std.testing.expectEqualStrings("9,967,039", grouped(arena, f.nominal_scale));
    try std.testing.expectEqualStrings("1,000", grouped(arena, 1000));
    try std.testing.expectEqualStrings("999", grouped(arena, 999));
}

test "比对清单：每个视野一节，M1 各条可勾选，标准地图编号留空待填" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v: mapview.View = .{
        .name = "中亚",
        .slug = "zhongya",
        .file = "/x/data/map/views/zhongya.json",
        .projection = .{ .lcc = .{ .lon0 = 67.0, .lat0 = 44.0, .lat1 = 37.0, .lat2 = 51.0, .scale = 2454.557868, .x0 = 910.8923, .y0 = 540.0807 } },
        .regions = &.{},
        .hash = "fbc338fa5c5bfb62cdb7769300549ac1598348fe4ca02c86d1dd12df4cd5cf50",
    };
    const entries = [_]Entry{.{ .view = v, .facts = viewFacts(arena, sample_view), .status = .unreviewed, .image = "zhongya.png" }};
    var aw: std.Io.Writer.Allocating = .init(arena);
    try writeChecklist(arena, &aw.writer, &entries, "2026-12-17");
    const md = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, md, "## 中亚（zhongya）") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "![中亚](zhongya.png)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "- 数据：`data/map/views/zhongya.json`\n") != null);
    // M1 各条都在，都可勾选。
    for (checklist, 0..) |item, i| {
        const line = try std.fmt.allocPrint(arena, "- [ ] {d}. {s}", .{ i + 1, item });
        try std.testing.expect(std.mem.indexOf(u8, md, line) != null);
    }
    // 标准地图编号只留空，写明去哪里查；不出现任何编造的审图号。
    try std.testing.expect(std.mem.indexOf(u8, md, "标准地图编号：＿＿＿＿＿＿（待人查填）") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, standard_map_site) != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "GS(2") == null);
    // 配置片段带上这份数据的散列。
    try std.testing.expect(std.mem.indexOf(u8, md, "{\"maps\": {\"approved\": {\"zhongya\": \"fbc338fa5c5bfb62cdb7769300549ac1598348fe4ca02c86d1dd12df4cd5cf50\"}}}") != null);
    // 由数据得出的提示：克什米尔、没有南海诸岛、阿克赛钦在画面里。
    try std.testing.expect(std.mem.indexOf(u8, md, "克什米尔单独成区") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "可记“不涉及”") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "主图里有阿克赛钦") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "本视野另要留意") != null);
}
