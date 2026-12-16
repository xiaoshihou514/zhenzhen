//! 画面（V2、V4、V5、V6）：把每个画面的数据写成 scene.json，调 typst 出底图层与文字层的 PNG，
//! 读回溢出记录。每个画面单独编译、并行进行，按内容散列缓存，只重做变了的画面（L4）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const sys = @import("sys.zig");
const mapview = @import("mapview.zig");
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

pub const Rendered = struct {
    /// 底图层：1 页，或每步一页。
    bases: []const []const u8,
    /// 文字层：每步一页。
    overlays: []const []const u8,
    base_width: u32,
    base_height: u32,
    overflow: []const []const u8,
    key: []const u8,
    cached: bool,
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
};

/// 每个模板的底图层是不是每步一页（换图）。
pub fn basePerStep(t: *const catalog.Template) bool {
    return std.mem.eql(u8, t.name, "story");
}

pub fn templatesHash(arena: Allocator, io: Io, dir: []const u8) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "templates.typ", "lib/mapdraw.typ" }) |f| {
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
pub fn sceneJson(ctx: *const Context, scene: storyboard.Scene, problems: *common.Problems) ![]const u8 {
    const data = try resolve(ctx, scene.template.fields, scene.data, problems);
    const sb = ctx.sb;
    const c = .{
        .brand = ctx.cfg.brand,
        .date = sb.date,
        .date_label = dateLabel(ctx.arena, sb.date),
        .title = sb.title,
        .program = sb.program,
        .ai_label = ctx.cfg.video.ai_label,
        .icon = config.expand(ctx.arena, ctx.env, ctx.cfg.paths.icon),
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
    const key = common.hashHex(arena, &.{ ctx.templates_hash, json_text, std.fmt.allocPrint(arena, "{d:.3}|{d:.3}", .{ ppi, base_ppi }) catch "" });
    const dir = try std.fmt.allocPrint(arena, "{s}/frames/{s}", .{ ctx.work, key });
    const base_pages: usize = if (basePerStep(scene.template)) scene.steps else 1;
    const bases = try arena.alloc([]const u8, base_pages);
    const overlays = try arena.alloc([]const u8, scene.steps);
    for (bases, 0..) |*b, i| b.* = try std.fmt.allocPrint(arena, "{s}/base-{d}.png", .{ dir, i + 1 });
    for (overlays, 0..) |*o, i| o.* = try std.fmt.allocPrint(arena, "{s}/overlay-{d}.png", .{ dir, i + 1 });
    const bw: u32 = @intFromFloat(@ceil(1920.0 * base_ppi / 72.0 - 1e-6));
    const bh: u32 = @intFromFloat(@ceil(1080.0 * base_ppi / 72.0 - 1e-6));
    const meta_path = try std.fmt.allocPrint(arena, "{s}/meta.json", .{dir});

    if (sys.readFile(ctx.io, arena, meta_path, 1 << 20)) |bytes| {
        const Meta = struct { overflow: []const []const u8 };
        if (json.parseFromSliceLeaky(Meta, arena, bytes, .{ .ignore_unknown_fields = true })) |m| {
            var all = true;
            for (bases) |b| all = all and sys.exists(ctx.io, b);
            for (overlays) |o| all = all and sys.exists(ctx.io, o);
            if (all) return .{ .bases = bases, .overlays = overlays, .base_width = bw, .base_height = bh, .overflow = m.overflow, .key = key, .cached = true };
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
    // 文字层。
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ typst, "compile" });
        try typstArgs(ctx, &argv);
        try argv.appendSlice(arena, &.{ "--input", "layer=overlay", "--ppi", try std.fmt.allocPrint(arena, "{d:.4}", .{ppi}), typ_path, try std.fmt.allocPrint(arena, "{s}/overlay-{{p}}.png", .{dir}) });
        const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 300 });
        if (!r.ok) {
            sys.warn("画面", "{s}（{s}）文字层渲染失败：{s}", .{ scene.id, scene.template.name, r.describe(arena) });
            return error.TypstFailed;
        }
    }
    // Typst 的页码文件名：页数不到 10 时是 1、2、3；更多时补零。统一改成不补零的。
    try normalizePageNames(ctx, dir, "base", base_pages);
    try normalizePageNames(ctx, dir, "overlay", scene.steps);
    // 溢出记录（V4）。
    var overflow: []const []const u8 = &.{};
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ typst, "query" });
        try typstArgs(ctx, &argv);
        try argv.appendSlice(arena, &.{ "--input", "layer=overlay", typ_path, "<zz-overflow>", "--field", "value" });
        const r = sys.run(arena, ctx.io, argv.items, .{ .timeout_s = 300 });
        if (r.ok) {
            overflow = json.parseFromSliceLeaky([]const []const u8, arena, r.stdout, .{}) catch &.{};
        }
    }
    try sys.writeAtomic(ctx.io, arena, meta_path, try common.stringify(arena, .{ .overflow = overflow, .template = scene.template.name, .scene = scene.id }));
    return .{ .bases = bases, .overlays = overlays, .base_width = bw, .base_height = bh, .overflow = overflow, .key = key, .cached = false };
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

test "日期写法" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("2026年12月6日", dateLabel(arena_state.allocator(), "2026-12-06"));
}
