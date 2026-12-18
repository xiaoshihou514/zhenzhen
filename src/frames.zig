//! 画面（V2、V4、V5、V6；第二版 Y2、R1）：把每个画面的数据写成 scene.json，调 typst 出底图层、
//! 固定层、逐个入场的元素与完整文字层的 PNG，读回元数据（元素、版式、溢出）。约定见
//! templates/video/lib/elements.typ。每个画面单独编译、并行进行，按内容散列缓存，只重做变了的画面（L4）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const sys = @import("sys.zig");
const mapview = @import("mapview.zig");
const compose = @import("compose.zig");
const numbers = @import("numbers.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Size = struct {
    width: u32,
    height: u32,

    /// 文字层的 ppi：页面是 1920pt 宽，ppi 72 时正好 1920 像素。
    pub fn overlayPpi(s: Size) f64 {
        return 72.0 * @as(f64, @floatFromInt(s.width)) / 1920.0;
    }
};

/// 一个文字框的版式（R1）：行数、末行字数、数字与单位被拆开、截断、文字占框面积的比例。
pub const TextMeta = struct {
    field: []const u8 = "",
    lines: ?i64 = null,
    last: ?i64 = null,
    broken: bool = false,
    truncated: bool = false,
    fill: ?f64 = null,
    step: ?i64 = null,

    /// 孤字成行：多于一行且末行不到两个字。
    pub fn orphan(m: TextMeta) bool {
        const l = m.lines orelse return false;
        const last = m.last orelse return false;
        return l > 1 and last < 2;
    }
};

/// 元素（Y2）的元数据，缓存在 meta.json 里。
pub const ElementMeta = struct {
    key: []const u8,
    page_step: usize,
    present: []const bool,
    anim: []const u8 = "up",
    delay: f64 = 0,
    at: ?f64 = null,
    until: ?f64 = null,
    exit: []const u8 = "fade",
};

pub const Rendered = struct {
    /// 底图层：1 页，或每步一页。
    bases: []const []const u8,
    /// 完整的文字层：每步一页（预览、封面、联络表用）。
    overlays: []const []const u8,
    /// 固定层：每步一页（没有包进元素的文字）。
    fixed: []const []const u8,
    elements: []const compose.Element,
    base_width: u32,
    base_height: u32,
    overflow: []const []const u8,
    layout: []const TextMeta,
    key: []const u8,
    cached: bool,
};

const Meta = struct {
    overflow: []const []const u8 = &.{},
    layout: []const TextMeta = &.{},
    elements: []const ElementMeta = &.{},
};

pub const Context = struct {
    arena: Allocator,
    io: Io,
    cfg: *const config.Config,
    env: config.Env,
    sb: *const storyboard.Storyboard,
    work: []const u8,
    size: Size,
    /// 模板文件内容的散列，进缓存键：模板一改，画面全部重做。
    templates_hash: []const u8,
    places: ?*const mapview.Places = null,
    /// 字幕烧进画面（Z1）：模板底部给字幕带让位。
    subtitles: bool = false,
    /// 片尾的说明要点（Z3）。
    credits: []const []const u8 = &.{},
};

/// 每个模板的底图层是不是每步一页（换图）。
pub fn basePerStep(t: *const catalog.Template) bool {
    return std.mem.eql(u8, t.name, "story");
}

pub fn templatesHash(arena: Allocator, io: Io, dir: []const u8) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "templates.typ", "lib/mapdraw.typ", "lib/elements.typ" }) |f| {
        const p = std.fs.path.join(arena, &.{ dir, f }) catch continue;
        const bytes = sys.readFile(io, arena, p, 8 << 20) catch continue;
        parts.append(arena, bytes) catch {};
    }
    return common.hashHex(arena, parts.items);
}

fn dateLabel(arena: Allocator, date: []const u8) []const u8 {
    if (date.len != 10) return date;
    const y = date[0..4];
    const m = std.fmt.parseInt(u32, date[5..7], 10) catch return date;
    const d = std.fmt.parseInt(u32, date[8..10], 10) catch return date;
    return std.fmt.allocPrint(arena, "{s}年{d}月{d}日", .{ y, m, d }) catch date;
}

// ───────────────────────────── 图片预处理 ─────────────────────────────

pub const ImageInfo = struct { file: []const u8, blur: []const u8, width: u32, height: u32 };

/// 图片转成 Typst 读得了的格式，量出宽高，另做一张模糊放大用的小图（V6）。按文件路径与大小缓存。
pub fn prepareImage(ctx: *const Context, file: []const u8) !ImageInfo {
    const size = sys.fileSize(ctx.io, file) orelse return error.ImageMissing;
    const key = common.hashHex(ctx.arena, &.{ file, std.fmt.allocPrint(ctx.arena, "{d}", .{size}) catch "" });
    const dir = try std.fs.path.join(ctx.arena, &.{ ctx.work, "images" });
    try sys.mkdirp(ctx.io, dir);
    const meta_path = try std.fmt.allocPrint(ctx.arena, "{s}/{s}.json", .{ dir, key });
    if (sys.readFile(ctx.io, ctx.arena, meta_path, 1 << 16)) |bytes| {
        if (json.parseFromSliceLeaky(ImageInfo, ctx.arena, bytes, .{})) |info| {
            if (sys.exists(ctx.io, info.file) and sys.exists(ctx.io, info.blur)) return info;
        } else |_| {}
    } else |_| {}

    const ext = std.ascii.lowerString(try ctx.arena.alloc(u8, std.fs.path.extension(file).len), std.fs.path.extension(file));
    var usable = file;
    if (!(std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg") or std.mem.eql(u8, ext, ".png"))) {
        usable = try std.fmt.allocPrint(ctx.arena, "{s}/{s}.jpg", .{ dir, key });
        const r = sys.run(ctx.arena, ctx.io, &.{ ctx.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", file, "-frames:v", "1", "-q:v", "3", usable }, .{ .timeout_s = 60 });
        if (!r.ok) return error.ImageConvertFailed;
    }
    const probe = sys.run(ctx.arena, ctx.io, &.{ ctx.cfg.paths.ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", usable }, .{ .timeout_s = 30 });
    if (!probe.ok) return error.ImageProbeFailed;
    var it = std.mem.tokenizeAny(u8, probe.stdout, ",\r\n ");
    const w = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
    const h = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
    if (w == 0 or h == 0) return error.ImageProbeFailed;
    const blur = try std.fmt.allocPrint(ctx.arena, "{s}/{s}.blur.jpg", .{ dir, key });
    const r = sys.run(ctx.arena, ctx.io, &.{ ctx.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", usable, "-frames:v", "1", "-vf", "scale=320:-2,gblur=sigma=10,eq=brightness=-0.05:saturation=0.8", "-q:v", "4", blur }, .{ .timeout_s = 60 });
    if (!r.ok) return error.ImageBlurFailed;
    const info: ImageInfo = .{ .file = usable, .blur = blur, .width = w, .height = h };
    try sys.writeAtomic(ctx.io, ctx.arena, meta_path, try common.stringify(ctx.arena, info));
    return info;
}

// ───────────────────────────── 画面数据 ─────────────────────────────

/// 把 data 里的素材编号换成素材内容（图片的文件、宽高、署名；图表的数据；地图的视野与标注坐标）。
/// 哪些字段是素材，按模板目录的声明来认（V1）。
fn resolve(ctx: *const Context, fields: []const catalog.Field, v: json.Value, problems: *common.Problems) !json.Value {
    const obj = common.getObject(v) orelse return v;
    var out: json.ObjectMap = .empty;
    var it = obj.iterator();
    while (it.next()) |e| {
        const f = blk: {
            for (fields) |f| if (std.mem.eql(u8, f.name, e.key_ptr.*)) break :blk f;
            break :blk null;
        };
        var val = e.value_ptr.*;
        if (f) |fd| switch (fd.kind) {
            .asset => if (val == .string) {
                val = try resolveAsset(ctx, val.string, problems);
            },
            .list => if (val == .array) {
                var arr = json.Array.init(ctx.arena);
                for (val.array.items) |item| try arr.append(try resolve(ctx, fd.fields, item, problems));
                val = .{ .array = arr };
            },
            else => {},
        };
        try out.put(ctx.arena, e.key_ptr.*, val);
    }
    return .{ .object = out };
}

fn resolveAsset(ctx: *const Context, id: []const u8, problems: *common.Problems) !json.Value {
    const a = ctx.sb.assets.get(id) orelse return .null;
    var o: json.ObjectMap = .empty;
    switch (a.kind) {
        .image => {
            const info = prepareImage(ctx, a.file.?) catch |e| {
                problems.add("素材“{s}”的图片处理失败（{s}）：{s}", .{ id, @errorName(e), a.file.? });
                return .null;
            };
            try o.put(ctx.arena, "file", .{ .string = info.file });
            try o.put(ctx.arena, "blur", .{ .string = info.blur });
            try o.put(ctx.arena, "width", .{ .integer = info.width });
            try o.put(ctx.arena, "height", .{ .integer = info.height });
            // 署名由程序从素材填（F3）。
            try o.put(ctx.arena, "credit", .{ .string = a.credit orelse "" });
        },
        .chart => {
            try o.put(ctx.arena, "type", .{ .string = a.chart_type orelse "bar" });
            try o.put(ctx.arena, "title", .{ .string = a.title orelse "" });
            if (a.unit) |u| try o.put(ctx.arena, "unit", .{ .string = u });
            if (a.source) |s| try o.put(ctx.arena, "source", .{ .string = s });
            var pts = json.Array.init(ctx.arena);
            for (a.points) |p| {
                var po: json.ObjectMap = .empty;
                try po.put(ctx.arena, "label", .{ .string = p.label });
                try po.put(ctx.arena, "value", .{ .float = p.value });
                try pts.append(.{ .object = po });
            }
            try o.put(ctx.arena, "points", .{ .array = pts });
        },
        .map => {
            const places = ctx.places orelse {
                problems.add("素材“{s}”：没有地图数据", .{id});
                return .null;
            };
            const view = places.view(a.view orelse "") orelse {
                problems.add("素材“{s}”：没有地图视野“{s}”", .{ id, a.view orelse "" });
                return .null;
            };
            try o.put(ctx.arena, "view_file", .{ .string = view.file });
            // 视野数据的散列进画面缓存键：数据一变，地图画面重画。
            try o.put(ctx.arena, "view_hash", .{ .string = view.hash });
            var hl = json.Array.init(ctx.arena);
            for (a.highlight) |h| try hl.append(.{ .string = h });
            try o.put(ctx.arena, "highlight", .{ .array = hl });
            var pins = json.Array.init(ctx.arena);
            for (a.pins) |name| {
                const place = places.locate(name) orelse continue;
                const xy = view.project(place.lon, place.lat);
                var po: json.ObjectMap = .empty;
                try po.put(ctx.arena, "x", .{ .float = xy[0] });
                try po.put(ctx.arena, "y", .{ .float = xy[1] });
                try po.put(ctx.arena, "label", .{ .string = place.name });
                try pins.append(.{ .object = po });
            }
            try o.put(ctx.arena, "pins", .{ .array = pins });
        },
    }
    return .{ .object = o };
}

/// 一个画面交给模板的 JSON。
/// 画面所在的章（深度报告的章节角标与章节卡的进度条用，Z4、Z5）：index 是第几个章节卡（从 1 起），
/// total 是章节卡的总数。分镜没有章节卡、画面在第一个章节卡之前、或所在的章不是由章节卡开头的（例如结语）时为 null。
pub const ChapterInfo = struct { index: usize, total: usize, title: []const u8 };

pub fn chapterOf(sb: *const storyboard.Storyboard, scene_id: []const u8) ?ChapterInfo {
    const si = sb.sceneIndex(scene_id) orelse return null;
    var total: usize = 0;
    for (sb.scenes) |s| {
        if (std.mem.eql(u8, s.template.name, "chapter")) total += 1;
    }
    if (total == 0) return null;
    // 所在的章：开始画面不晚于这个画面的最后一章。
    var start: ?usize = null;
    for (sb.chapters) |ch| {
        const k = sb.sceneIndex(ch.start) orelse continue;
        if (k <= si) start = k;
    }
    const k = start orelse return null;
    if (!std.mem.eql(u8, sb.scenes[k].template.name, "chapter")) return null;
    var index: usize = 0;
    for (sb.scenes[0 .. k + 1]) |s| {
        if (std.mem.eql(u8, s.template.name, "chapter")) index += 1;
    }
    const o = common.getObject(sb.scenes[k].data);
    const title = (if (o) |x| common.str(x, "title") else null) orelse "";
    return .{ .index = index, .total = total, .title = title };
}

/// 拆出的数字段能不能当“数字”大字排：只含阿拉伯数字、小数点与分隔、百分号、数级（万、亿、千、百）
/// 与范围的连接（至、到、-、–、—、~）。“18个月至两”这类夹着别的字的，整段当文字排。
fn plainNumber(s: []const u8) bool {
    var it = (std.unicode.Utf8View.init(s) catch return false).iterator();
    while (it.nextCodepointSlice()) |c| {
        if (c.len == 1) {
            if (std.mem.indexOfScalar(u8, "0123456789.,% -~+", c[0]) == null) return false;
            continue;
        }
        for ([_][]const u8{ "万", "亿", "千", "百", "至", "到", "–", "—", "～", "％", "\u{2009}", "\u{a0}" }) |ok| {
            if (std.mem.eql(u8, c, ok)) break;
        } else return false;
    }
    return true;
}

/// 数字卡的值拆成数字与单位（B1）：数据里每个带字符串 value 的对象多一个
/// `parts: {prefix, number, unit, suffix}`（四段拼起来等于 value；值里没有数字、或数字段夹着别的字时不加）。
fn addParts(arena: Allocator, v: json.Value) !json.Value {
    switch (v) {
        .object => |o| {
            var out: json.ObjectMap = .empty;
            var it = o.iterator();
            while (it.next()) |e| try out.put(arena, e.key_ptr.*, try addParts(arena, e.value_ptr.*));
            if (o.get("value")) |val| if (val == .string) if (numbers.splitDisplay(val.string)) |sp| if (plainNumber(sp.number)) {
                var p: json.ObjectMap = .empty;
                try p.put(arena, "prefix", .{ .string = sp.prefix });
                try p.put(arena, "number", .{ .string = sp.number });
                try p.put(arena, "unit", .{ .string = sp.unit });
                try p.put(arena, "suffix", .{ .string = sp.suffix });
                try out.put(arena, "parts", .{ .object = p });
            };
            return .{ .object = out };
        },
        .array => |a| {
            var arr = json.Array.init(arena);
            for (a.items) |x| try arr.append(try addParts(arena, x));
            return .{ .array = arr };
        },
        else => return v,
    }
}

pub fn sceneJson(ctx: *const Context, scene: storyboard.Scene, problems: *common.Problems) ![]const u8 {
    const data = try addParts(ctx.arena, try resolve(ctx, scene.template.fields, scene.data, problems));
    const sb = ctx.sb;
    const c = .{
        .brand = ctx.cfg.brand,
        .date = sb.date,
        .date_label = dateLabel(ctx.arena, sb.date),
        .title = sb.title,
        .program = sb.program,
        .ai_label = ctx.cfg.video.ai_label,
        .icon = config.expand(ctx.arena, ctx.env, ctx.cfg.paths.icon),
        .subtitles = ctx.subtitles,
        .look = @tagName(sb.lookOf(ctx.cfg.*)),
        .credits = if (std.mem.eql(u8, scene.template.name, "outro")) ctx.credits else &[_][]const u8{},
        .chapter = chapterOf(sb, scene.id),
    };
    return common.stringify(ctx.arena, .{
        .template = scene.template.name,
        .steps = scene.steps,
        .base_pages = if (basePerStep(scene.template)) scene.steps else 1,
        .data = data,
        .ctx = c,
    });
}

// ───────────────────────────── 渲染 ─────────────────────────────

fn typstArgs(ctx: *const Context, list: *std.ArrayList([]const u8)) !void {
    const fonts = config.expand(ctx.arena, ctx.env, ctx.cfg.paths.fonts);
    try list.appendSlice(ctx.arena, &.{ "--root", "/" });
    if (sys.exists(ctx.io, fonts)) {
        // 只用自带的三种静态字体；系统的 Noto CJK 会被当作可变字体（V3）。
        try list.appendSlice(ctx.arena, &.{ "--font-path", fonts, "--ignore-system-fonts" });
    }
}

/// 渲染一个画面（或命中缓存）。`json_text` 是 sceneJson 的结果。
pub fn renderScene(ctx: *const Context, scene: storyboard.Scene, json_text: []const u8) !Rendered {
    const arena = ctx.arena;
    const base_scale = ctx.cfg.video.base_scale;
    const ppi = ctx.size.overlayPpi();
    const base_ppi = ppi * base_scale;
    const key = common.hashHex(arena, &.{ ctx.templates_hash, json_text, std.fmt.allocPrint(arena, "{d:.3}|{d:.3}|v2", .{ ppi, base_ppi }) catch "" });
    const dir = try std.fmt.allocPrint(arena, "{s}/frames/{s}", .{ ctx.work, key });
    const steps: usize = scene.steps;
    const base_pages: usize = if (basePerStep(scene.template)) steps else 1;
    const bases = try arena.alloc([]const u8, base_pages);
    for (bases, 0..) |*b, i| b.* = try std.fmt.allocPrint(arena, "{s}/base-{d}.png", .{ dir, i + 1 });
    const bw: u32 = @intFromFloat(@ceil(1920.0 * base_ppi / 72.0 - 1e-6));
    const bh: u32 = @intFromFloat(@ceil(1080.0 * base_ppi / 72.0 - 1e-6));
    const meta_path = try std.fmt.allocPrint(arena, "{s}/meta.json", .{dir});

    if (sys.readFile(ctx.io, arena, meta_path, 4 << 20)) |bytes| {
        if (json.parseFromSliceLeaky(Meta, arena, bytes, .{ .ignore_unknown_fields = true })) |m| {
            const r = try assemble(ctx, dir, key, steps, bases, bw, bh, m, true);
            var all = true;
            for (bases) |b| all = all and sys.exists(ctx.io, b);
            for (r.fixed) |o| all = all and sys.exists(ctx.io, o);
            for (r.overlays) |o| all = all and sys.exists(ctx.io, o);
            for (r.elements) |e| all = all and sys.exists(ctx.io, e.page);
            if (all) return r;
        } else |_| {}
    } else |_| {}

    try sys.mkdirp(ctx.io, dir);
    const json_path = try std.fmt.allocPrint(arena, "{s}/scene.json", .{dir});
    try sys.writeAtomic(ctx.io, arena, json_path, json_text);
    const tdir = config.expand(arena, ctx.env, ctx.cfg.paths.templates);
    const typ_path = try std.fmt.allocPrint(arena, "{s}/scene.typ", .{dir});
    const typ = try std.fmt.allocPrint(arena, "#import \"{s}/templates.typ\": scene\n#scene(json(\"{s}\"))\n", .{ sys.absolute(ctx.io, arena, tdir), json_path });
    try sys.writeAtomic(ctx.io, arena, typ_path, typ);
    const typst = ctx.cfg.paths.typst;

    // 元数据：元素、版式、溢出（elements 层只排版、不出图）。
    var meta: Meta = .{};
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ typst, "query" });
        try typstArgs(ctx, &argv);
        try argv.appendSlice(arena, &.{ "--input", "layer=elements", typ_path, "<zz-meta>", "--field", "value" });
        const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 300, .stdout_limit = 16 << 20 });
        if (!r.ok) {
            sys.warn("画面", "{s}（{s}）排版失败：{s}", .{ scene.id, scene.template.name, r.describe(arena) });
            return error.TypstFailed;
        }
        meta = try parseMeta(arena, r.stdout, steps);
    }
    // 底图层。
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ typst, "compile" });
        try typstArgs(ctx, &argv);
        try argv.appendSlice(arena, &.{ "--input", "layer=base", "--ppi", try std.fmt.allocPrint(arena, "{d:.4}", .{base_ppi}), typ_path, try std.fmt.allocPrint(arena, "{s}/base-{{p}}.png", .{dir}) });
        const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 300 });
        if (!r.ok) {
            sys.warn("画面", "{s}（{s}）底图层渲染失败：{s}", .{ scene.id, scene.template.name, r.describe(arena) });
            return error.TypstFailed;
        }
    }
    // 文字层：固定层、元素、完整文字层，一次编译出全部页。
    {
        var parts: std.ArrayList([2]json.Value) = .empty;
        for (meta.elements) |e| try parts.append(arena, .{ .{ .integer = @intCast(e.page_step + 1) }, .{ .string = e.key } });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ typst, "compile" });
        try typstArgs(ctx, &argv);
        try argv.appendSlice(arena, &.{ "--input", "layer=parts", "--input", try std.fmt.allocPrint(arena, "parts={s}", .{try common.stringify(arena, parts.items)}), "--ppi", try std.fmt.allocPrint(arena, "{d:.4}", .{ppi}), typ_path, try std.fmt.allocPrint(arena, "{s}/part-{{p}}.png", .{dir}) });
        const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 300 });
        if (!r.ok) {
            sys.warn("画面", "{s}（{s}）文字层渲染失败：{s}", .{ scene.id, scene.template.name, r.describe(arena) });
            return error.TypstFailed;
        }
    }
    // Typst 的页码文件名：页数不到 10 时是 1、2、3；更多时补零。统一改成不补零的。
    try normalizePageNames(ctx, dir, "base", base_pages);
    try normalizePageNames(ctx, dir, "part", 2 * steps + meta.elements.len);
    try sys.writeAtomic(ctx.io, arena, meta_path, try common.stringify(arena, .{ .overflow = meta.overflow, .layout = meta.layout, .elements = meta.elements, .template = scene.template.name, .scene = scene.id }));
    return assemble(ctx, dir, key, steps, bases, bw, bh, meta, false);
}

/// 由元数据拼出各层文件的路径。
fn assemble(ctx: *const Context, dir: []const u8, key: []const u8, steps: usize, bases: []const []const u8, bw: u32, bh: u32, m: Meta, cached: bool) !Rendered {
    const arena = ctx.arena;
    const page = struct {
        fn f(a: Allocator, d: []const u8, i: usize) ![]const u8 {
            return std.fmt.allocPrint(a, "{s}/part-{d}.png", .{ d, i });
        }
    }.f;
    const fixed = try arena.alloc([]const u8, steps);
    const overlays = try arena.alloc([]const u8, steps);
    const n_el = m.elements.len;
    for (0..steps) |k| {
        fixed[k] = try page(arena, dir, k + 1);
        overlays[k] = try page(arena, dir, steps + n_el + k + 1);
    }
    const els = try arena.alloc(compose.Element, n_el);
    for (m.elements, 0..) |e, i| {
        els[i] = .{
            .key = e.key,
            .page = try page(arena, dir, steps + i + 1),
            .page_step = e.page_step,
            .present = e.present,
            .anim = std.meta.stringToEnum(compose.Anim, e.anim) orelse .up,
            .delay = e.delay,
            .at = e.at,
            .until = e.until,
            .exit = std.meta.stringToEnum(compose.Exit, e.exit) orelse .fade,
        };
    }
    return .{ .bases = bases, .overlays = overlays, .fixed = fixed, .elements = els, .base_width = bw, .base_height = bh, .overflow = m.overflow, .layout = m.layout, .key = key, .cached = cached };
}

/// 读 `typst query … <zz-meta>` 的结果：元素按 key 合并（记下出现在哪几步），版式与溢出照抄。
pub fn parseMeta(arena: Allocator, bytes: []const u8, steps: usize) !Meta {
    const v = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return error.BadMeta;
    if (v != .array) return error.BadMeta;
    var els: std.ArrayList(ElementMeta) = .empty;
    var layout: std.ArrayList(TextMeta) = .empty;
    var overflow: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const kind = common.str(o, "kind") orelse continue;
        if (std.mem.eql(u8, kind, "el")) {
            const key = common.str(o, "key") orelse continue;
            const step_i = common.int(o, "step") orelse 1;
            if (step_i < 1 or step_i > steps) continue;
            const step: usize = @intCast(step_i - 1);
            const existing = for (els.items) |*e| {
                if (std.mem.eql(u8, e.key, key)) break e;
            } else null;
            if (existing) |e| {
                @constCast(e.present)[step] = true;
                continue;
            }
            const present = try arena.alloc(bool, steps);
            @memset(present, false);
            present[step] = true;
            try els.append(arena, .{
                .key = key,
                .page_step = step,
                .present = present,
                .anim = common.str(o, "anim") orelse "up",
                .delay = common.num(o, "delay") orelse 0,
                .at = common.num(o, "at"),
                .until = common.num(o, "until"),
                .exit = common.str(o, "exit") orelse "fade",
            });
        } else if (std.mem.eql(u8, kind, "text")) {
            try layout.append(arena, json.parseFromValueLeaky(TextMeta, arena, item, .{ .ignore_unknown_fields = true }) catch continue);
        } else if (std.mem.eql(u8, kind, "overflow")) {
            try overflow.append(arena, common.str(o, "field") orelse "");
        }
    }
    return .{ .overflow = overflow.items, .layout = layout.items, .elements = els.items };
}

/// 烧进画面的字幕（Z1）：每条一页整幅透明图。按内容缓存。返回每条的图片路径。
pub fn renderCues(ctx: *const Context, texts: []const []const u8) ![]const []const u8 {
    const arena = ctx.arena;
    if (texts.len == 0) return &.{};
    const ppi = ctx.size.overlayPpi();
    const json_text = try common.stringify(arena, .{ .cues = texts });
    const key = common.hashHex(arena, &.{ ctx.templates_hash, json_text, std.fmt.allocPrint(arena, "{d:.3}", .{ppi}) catch "" });
    const dir = try std.fmt.allocPrint(arena, "{s}/cues/{s}", .{ ctx.work, key });
    const pages = try arena.alloc([]const u8, texts.len);
    for (pages, 0..) |*p, i| p.* = try std.fmt.allocPrint(arena, "{s}/cue-{d}.png", .{ dir, i + 1 });
    var all = true;
    for (pages) |p| all = all and sys.exists(ctx.io, p);
    if (all) return pages;
    try sys.mkdirp(ctx.io, dir);
    const json_path = try std.fmt.allocPrint(arena, "{s}/cues.json", .{dir});
    try sys.writeAtomic(ctx.io, arena, json_path, json_text);
    const tdir = config.expand(arena, ctx.env, ctx.cfg.paths.templates);
    const typ_path = try std.fmt.allocPrint(arena, "{s}/cues.typ", .{dir});
    try sys.writeAtomic(ctx.io, arena, typ_path, try std.fmt.allocPrint(arena, "#import \"{s}/templates.typ\": subtitles\n#subtitles(json(\"{s}\"))\n", .{ sys.absolute(ctx.io, arena, tdir), json_path }));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ ctx.cfg.paths.typst, "compile" });
    try typstArgs(ctx, &argv);
    try argv.appendSlice(arena, &.{ "--ppi", try std.fmt.allocPrint(arena, "{d:.4}", .{ppi}), typ_path, try std.fmt.allocPrint(arena, "{s}/cue-{{p}}.png", .{dir}) });
    const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 600 });
    if (!r.ok) {
        sys.warn("字幕", "字幕渲染失败：{s}", .{r.describe(arena)});
        return error.TypstFailed;
    }
    try normalizePageNames(ctx, dir, "cue", texts.len);
    return pages;
}

/// 封面（B9）：本期片名、节目名、日期，配主图（image 是 resolveAsset 的结果，可以是 null）。出一张 PNG。
pub fn renderCover(ctx: *const Context, image: json.Value, out_png: []const u8) !void {
    const arena = ctx.arena;
    const sb = ctx.sb;
    const json_text = try common.stringify(arena, .{
        .title = sb.title,
        .program = sb.program,
        .brand = ctx.cfg.brand,
        .date_label = dateLabel(arena, sb.date),
        .icon = config.expand(arena, ctx.env, ctx.cfg.paths.icon),
        .ai_label = ctx.cfg.video.ai_label,
        .look = @tagName(sb.lookOf(ctx.cfg.*)),
        .image = image,
    });
    const dir = try std.fmt.allocPrint(arena, "{s}/cover", .{ctx.work});
    try sys.mkdirp(ctx.io, dir);
    const json_path = try std.fmt.allocPrint(arena, "{s}/cover.json", .{dir});
    try sys.writeAtomic(ctx.io, arena, json_path, json_text);
    const tdir = config.expand(arena, ctx.env, ctx.cfg.paths.templates);
    const typ_path = try std.fmt.allocPrint(arena, "{s}/cover.typ", .{dir});
    try sys.writeAtomic(ctx.io, arena, typ_path, try std.fmt.allocPrint(arena, "#import \"{s}/templates.typ\": cover\n#cover(json(\"{s}\"))\n", .{ sys.absolute(ctx.io, arena, tdir), json_path }));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ ctx.cfg.paths.typst, "compile" });
    try typstArgs(ctx, &argv);
    try argv.appendSlice(arena, &.{ "--ppi", "72", typ_path, out_png });
    const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 120 });
    if (!r.ok) {
        sys.warn("封面", "封面渲染失败：{s}", .{r.describe(arena)});
        return error.TypstFailed;
    }
}

/// 主图：第一个 story 画面的图，没有时用头版。
pub fn mainImage(ctx: *const Context, problems: *common.Problems) json.Value {
    for ([_][]const u8{ "story", "front-page" }) |tname| {
        for (ctx.sb.scenes) |s| {
            if (!std.mem.eql(u8, s.template.name, tname)) continue;
            const o = common.getObject(s.data) orelse continue;
            const id = common.str(o, if (std.mem.eql(u8, tname, "story")) "image" else "page") orelse continue;
            return resolveAsset(ctx, id, problems) catch .null;
        }
    }
    return .null;
}

fn normalizePageNames(ctx: *const Context, dir: []const u8, prefix: []const u8, pages: usize) !void {
    if (pages < 10) return;
    const width = std.fmt.count("{d}", .{pages});
    var i: usize = 1;
    while (i <= pages) : (i += 1) {
        const padded = try std.fmt.allocPrint(ctx.arena, "{s}/{s}-{d:0>[3]}.png", .{ dir, prefix, i, width });
        const plain = try std.fmt.allocPrint(ctx.arena, "{s}/{s}-{d}.png", .{ dir, prefix, i });
        if (!std.mem.eql(u8, padded, plain) and sys.exists(ctx.io, padded)) try sys.rename(ctx.io, padded, plain);
    }
}

pub const Job = struct {
    ctx: *const Context,
    scenes: []const storyboard.Scene,
    jsons: []const []const u8,
    results: []?Rendered,
    errors: []?[]const u8,
};

/// 并行渲染全部画面。Context 里的 arena 必须是线程安全的。
pub fn renderAll(job: Job, threads: usize) void {
    const Work = struct {
        fn run(j: Job, i: usize) void {
            const r = renderScene(j.ctx, j.scenes[i], j.jsons[i]) catch |e| {
                j.errors[i] = @errorName(e);
                j.results[i] = null;
                return;
            };
            j.results[i] = r;
        }
    };
    sys.parallelFor(threads, job.scenes.len, job, Work.run);
}

test "画面元数据：元素按 key 合并、版式与溢出" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const q =
        \\[{"kind":"el","key":"title","step":1,"anim":"fade","delay":0,"at":null,"until":null,"exit":"fade"},
        \\ {"kind":"text","field":"items[0].label","lines":2,"last":1,"broken":false,"truncated":false,"fill":0.4},
        \\ {"kind":"el","key":"card-0","step":1,"anim":"up","delay":0.1,"at":null,"until":null,"exit":"fade"},
        \\ {"kind":"el","key":"title","step":2,"anim":"fade","delay":0,"at":null,"until":null,"exit":"fade"},
        \\ {"kind":"el","key":"card-1","step":2,"anim":"up","delay":0,"at":0.3,"until":6,"exit":"fade"},
        \\ {"kind":"overflow","field":"items[1].note"}]
    ;
    const m = try parseMeta(a, q, 2);
    try std.testing.expectEqual(@as(usize, 3), m.elements.len);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, m.elements[0].present);
    try std.testing.expectEqualSlices(bool, &.{ false, true }, m.elements[2].present);
    try std.testing.expectEqual(@as(usize, 1), m.elements[2].page_step);
    try std.testing.expectEqual(@as(?f64, 6), m.elements[2].until);
    try std.testing.expectEqual(@as(f64, 0.1), m.elements[1].delay);
    try std.testing.expect(m.layout[0].orphan());
    try std.testing.expectEqualStrings("items[1].note", m.overflow[0]);
}

test "数字卡的值拆成数字与单位" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v = try json.parseFromSliceLeaky(json.Value, a, "{\"items\":[{\"value\":\"约360万千瓦\",\"label\":\"装机\"},{\"value\":\"哈吉、乌吉\"},{\"value\":\"18个月至两年\"},{\"value\":\"105%至123%\"}]}", .{});
    const out = try addParts(a, v);
    const items = out.object.get("items").?.array.items;
    const p = items[0].object.get("parts").?.object;
    try std.testing.expectEqualStrings("约", p.get("prefix").?.string);
    try std.testing.expectEqualStrings("360万", p.get("number").?.string);
    try std.testing.expectEqualStrings("千瓦", p.get("unit").?.string);
    try std.testing.expect(items[1].object.get("parts") == null);
    try std.testing.expect(items[2].object.get("parts") == null);
    try std.testing.expectEqualStrings("105%至123", items[3].object.get("parts").?.object.get("number").?.string);
}

test "日期写法" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("2026年12月6日", dateLabel(arena_state.allocator(), "2026-12-06"));
}
