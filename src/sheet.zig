//! 联络表（R4）：用出片时渲染好的画面（不必编码）拼成几页缩略图。每个画面每一步一格：底图层叠文字层，
//! 格子下面写画面序号与编号、这一步在全片里的开始时间（时间码）和模板名。给人看，也给能看图的模型审片。
//!
//! 输入是 render 在时间线排好之后写的 `work/frames.json`（每个保留的画面：起止、每步起点、底图层与
//! 文字层的绝对路径）。缩略图用 ffmpeg 合成（并行，按画面文件缓存），版面由 Typst 排，一页最多 30 格。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const timeline = @import("timeline.zig");
const frames = @import("frames.zig");
const sys = @import("sys.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Failed = app_mod.Failed;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// frames.json 里的一个画面。
pub const Frame = struct {
    id: []const u8,
    template: []const u8,
    /// 全片里的起点与时长（秒）；第 k 步（下标 k）相对画面开头的起点。
    start: f64,
    duration: f64,
    step_starts: []const f64,
    /// 底图层（1 页或每步一页）与文字层（每步一页）的 PNG，绝对路径。
    bases: []const []const u8,
    overlays: []const []const u8,
};

pub const FramesFile = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    date: []const u8 = "",
    total: f64 = 0,
    scenes: []const Frame,
};

/// 出片时写 work/frames.json：每个保留的画面一项（`kept` 是保留画面在分镜里的下标，与时间线依次对应）。
pub fn writeFrames(arena: Allocator, io: Io, work: []const u8, sb: storyboard.Storyboard, tl: timeline.Timeline, kept: []const usize, results: []const ?frames.Rendered) !void {
    var list: std.ArrayList(Frame) = .empty;
    for (kept, 0..) |oi, k| {
        const r = results[oi] orelse continue;
        const x = tl.scenes[k];
        try list.append(arena, .{
            .id = sb.scenes[oi].id,
            .template = sb.scenes[oi].template.name,
            .start = x.start,
            .duration = x.duration,
            .step_starts = x.step_starts,
            .bases = r.bases,
            .overlays = r.overlays,
        });
    }
    const p = try std.fs.path.join(arena, &.{ work, "frames.json" });
    try sys.writeAtomic(io, arena, p, try common.stringifyPretty(arena, FramesFile{ .id = sb.id, .title = sb.title, .date = sb.date, .total = tl.total, .scenes = list.items }));
}

// ───────────────────────────── 缩略图 ─────────────────────────────

const ThumbJob = struct {
    io: Io,
    ffmpeg: []const u8,
    width: u32,
    height: u32,
    bases: []const []const u8,
    overlays: []const []const u8,
    outs: []const []const u8,
    failed: []bool,

    /// 底图层与文字层缩到格子大小再叠起来。
    fn work(job: ThumbJob, i: usize) void {
        if (sys.exists(job.io, job.outs[i])) return;
        var st = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer st.deinit();
        const a = st.allocator();
        const fc = std.fmt.allocPrint(a, "[0:v]scale={d}:{d}:flags=lanczos,format=rgb24[b];[1:v]scale={d}:{d}:flags=lanczos,format=rgba[o];[b][o]overlay=0:0:format=auto", .{ job.width, job.height, job.width, job.height }) catch {
            job.failed[i] = true;
            return;
        };
        const tmp = std.fmt.allocPrint(a, "{s}.tmp.jpg", .{job.outs[i]}) catch {
            job.failed[i] = true;
            return;
        };
        const r = sys.run(a, job.io, &.{ job.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", job.bases[i], "-i", job.overlays[i], "-filter_complex", fc, "-frames:v", "1", "-q:v", "3", tmp }, .{ .timeout_s = 120 });
        if (!r.ok) {
            sys.warn("联络表", "缩略图合成失败（{s}）：{s}", .{ job.overlays[i], r.describe(a) });
            job.failed[i] = true;
            return;
        }
        sys.rename(job.io, tmp, job.outs[i]) catch |e| {
            sys.warn("联络表", "缩略图改名失败（{s}）：{s}", .{ job.outs[i], @errorName(e) });
            job.failed[i] = true;
        };
    }
};

// ───────────────────────────── 版面 ─────────────────────────────

const Cell = struct {
    thumb: []const u8,
    /// 第几个画面（全片里从 1 数）与画面编号。
    n: usize,
    id: []const u8,
    /// 第几步（从 1 数）、共几步。
    step: usize,
    steps: usize,
    /// 这一步在全片里的开始时间。
    time: []const u8,
    template: []const u8,
};

/// 版面程序：前面由 Zig 加一行 `#let d = json("…")`。
const program =
    \\#let serif = ("Source Han Serif",)
    \\#let sans = ("Microsoft YaHei", "Source Han Serif")
    \\#let ink = rgb("#1d1a17")
    \\#let muted = rgb("#6b6359")
    \\#let red = rgb("#a3141c")
    \\#let cw = d.cell_width * 1pt
    \\#let ch = d.cell_height * 1pt
    \\#let gap = 14pt
    \\#set page(width: d.columns * cw + (d.columns - 1) * gap + 48pt, height: auto, margin: 24pt, fill: rgb("#ece4d2"))
    \\#set text(font: sans, size: 15pt, fill: ink, lang: "zh", region: "cn")
    \\#set par(leading: 0.4em, justify: false)
    \\#for (pi, cells) in d.pages.enumerate() {
    \\  if pi > 0 { pagebreak() }
    \\  grid(columns: (1fr, auto), align: (left + bottom, right + bottom),
    \\    text(font: serif, size: 24pt, weight: "bold", d.title),
    \\    text(size: 16pt, fill: muted, d.date + "　联络表　第 " + str(pi + 1) + "/" + str(d.pages.len()) + " 页"))
    \\  v(10pt)
    \\  grid(columns: (cw,) * d.columns, column-gutter: gap, row-gutter: gap,
    \\    ..cells.map(c => block(width: cw, breakable: false, {
    \\      block(width: cw, height: ch, stroke: 0.6pt + muted, image(c.thumb, width: cw, height: ch, fit: "stretch"))
    \\      v(4pt)
    \\      grid(columns: (1fr, auto),
    \\        text(weight: "bold", "#" + str(c.n) + " " + c.id),
    \\        text(weight: "bold", fill: red, c.time))
    \\      v(1pt)
    \\      text(size: 13pt, fill: muted, c.template + (if c.steps > 1 { "　第 " + str(c.step) + "/" + str(c.steps) + " 步" } else { "" }))
    \\    })))
    \\}
    \\
;

fn digits(n: usize) usize {
    return std.fmt.count("{d}", .{n});
}

/// Typst 的 `{0p}`：页数不到 10 时不补零，否则补到总页数的位数。
fn pageName(arena: Allocator, dir: []const u8, i: usize, total: usize) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/sheet-{d:0>[2]}.png", .{ dir, i, digits(total) });
}

fn join(a: Allocator, parts: []const []const u8) []const u8 {
    return std.fs.path.join(a, parts) catch parts[0];
}

pub fn sheetCmd(app: *App) !Reply {
    const a = app.arena;
    const io = app.io;
    const work = if (app.str("work")) |w|
        sys.absolute(io, a, app.expand(w))
    else if (app.str("out")) |o|
        join(a, &.{ sys.absolute(io, a, app.expand(o)), "work" })
    else
        return app.fail("请求要写 out（出片目录）或 work（出片目录下的 work 目录）", .{});
    const fpath = join(a, &.{ work, "frames.json" });
    const bytes = sys.readFile(io, a, fpath, 64 << 20) catch
        return app.fail("读不了 {s}：先出片（render，草稿也行；时间线排好以后写这个文件）", .{fpath});
    const ff = json.parseFromSliceLeaky(FramesFile, a, bytes, .{ .ignore_unknown_fields = true }) catch |e|
        return app.fail("{s} 格式不对（{s}）：重新出片即可", .{ fpath, @errorName(e) });

    // 只出部分画面。
    const wanted = app_mod.stringList(a, common.field(app.req, "scenes"));
    for (wanted) |id| {
        const found = for (ff.scenes) |fr| {
            if (std.mem.eql(u8, fr.id, id)) break true;
        } else false;
        if (!found) {
            var ids: std.ArrayList([]const u8) = .empty;
            for (ff.scenes) |fr| try ids.append(a, fr.id);
            app.problems.add("scenes：成片里没有画面“{s}”（被删的画面不在成片里；有的是：{s}）", .{ id, try std.mem.join(a, "、", ids.items) });
        }
    }
    if (!app.problems.ok()) return Failed;

    const columns: usize = @intCast(std.math.clamp(common.int(app.req, "columns") orelse 5, 1, 8));
    const cell_width: u32 = @intCast(std.math.clamp(common.int(app.req, "cell_width") orelse 384, 160, 960));
    const cell_height: u32 = cell_width * 9 / 16 / 2 * 2;
    const per_page_req: usize = @intCast(std.math.clamp(common.int(app.req, "per_page") orelse 30, 1, 30));
    const per_page = @max(1, per_page_req / columns) * columns;

    // 每个画面每一步一格。
    const thumb_dir = join(a, &.{ work, "sheet", "thumbs" });
    try sys.mkdirp(io, thumb_dir);
    var cells: std.ArrayList(Cell) = .empty;
    var bases: std.ArrayList([]const u8) = .empty;
    var overlays: std.ArrayList([]const u8) = .empty;
    var outs: std.ArrayList([]const u8) = .empty;
    // 内容相同的画面（例如几张一样的卡）共用一张缩略图，只做一次。
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var owner: std.ArrayList(usize) = .empty;
    var n_scenes: usize = 0;
    for (ff.scenes, 1..) |fr, n| {
        if (wanted.len > 0 and !inList(wanted, fr.id)) continue;
        if (fr.bases.len == 0 or fr.overlays.len == 0) continue;
        n_scenes += 1;
        for (fr.overlays, 0..) |ov, k| {
            const base = fr.bases[@min(k, fr.bases.len - 1)];
            for ([_][]const u8{ base, ov }) |p| {
                if (!sys.exists(io, p)) app.problems.add("画面 {s} 的文件不在了：{s}（work/frames 被清理过？重新出片即可）", .{ fr.id, p });
            }
            const thumb = try std.fmt.allocPrint(a, "{s}/{s}.jpg", .{ thumb_dir, common.hashHex(a, &.{ base, ov, try std.fmt.allocPrint(a, "{d}", .{cell_width}) }) });
            const t = fr.start + (if (k < fr.step_starts.len) fr.step_starts[k] else 0);
            try cells.append(a, .{ .thumb = thumb, .n = n, .id = fr.id, .step = k + 1, .steps = fr.overlays.len, .time = common.clock(a, t), .template = fr.template });
            if (seen.contains(thumb)) continue;
            try seen.put(a, thumb, {});
            try bases.append(a, base);
            try overlays.append(a, ov);
            try outs.append(a, thumb);
            try owner.append(a, cells.items.len - 1);
        }
    }
    if (!app.problems.ok()) return Failed;
    if (cells.items.len == 0) return app.fail("没有可拼的画面：{s} 里没有画面", .{fpath});

    const failed = try a.alloc(bool, outs.items.len);
    @memset(failed, false);
    const t0 = sys.now();
    sys.parallelFor(@max(1, (std.Thread.getCpuCount() catch 4) / 2), outs.items.len, ThumbJob{
        .io = io,
        .ffmpeg = app.cfg.paths.ffmpeg,
        .width = cell_width,
        .height = cell_height,
        .bases = bases.items,
        .overlays = overlays.items,
        .outs = outs.items,
        .failed = failed,
    }, ThumbJob.work);
    for (failed, owner.items) |f, c| if (f) app.problems.add("画面 {s} 第 {d} 步的缩略图没有做出来（ffmpeg 的报错见标准错误）", .{ cells.items[c].id, cells.items[c].step });
    if (!app.problems.ok()) return Failed;

    // 分页排版。
    var pages: std.ArrayList([]const Cell) = .empty;
    var i: usize = 0;
    while (i < cells.items.len) : (i += per_page) try pages.append(a, cells.items[i..@min(i + per_page, cells.items.len)]);
    const doc = try common.stringify(a, .{
        .title = ff.title,
        .date = ff.date,
        .columns = columns,
        .cell_width = cell_width,
        .cell_height = cell_height,
        .pages = pages.items,
    });
    const key = common.hashHex(a, &.{ doc, program });
    const dest = if (app.str("dest")) |d| sys.absolute(io, a, app.expand(d)) else join(a, &.{ work, "sheet", key[0..12] });
    try sys.mkdirp(io, dest);
    const doc_path = join(a, &.{ dest, "sheet.json" });
    var files: std.ArrayList([]const u8) = .empty;
    for (1..pages.items.len + 1) |p| try files.append(a, try pageName(a, dest, p, pages.items.len));
    var cached = if (sys.readFile(io, a, doc_path, 64 << 20)) |old| std.mem.eql(u8, old, doc) else |_| false;
    for (files.items) |f| cached = cached and sys.exists(io, f);
    if (!cached) {
        try sys.writeAtomic(io, a, doc_path, doc);
        const typ_path = join(a, &.{ dest, "sheet.typ" });
        try sys.writeAtomic(io, a, typ_path, try std.fmt.allocPrint(a, "#let d = json(\"{s}\")\n{s}", .{ doc_path, program }));
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ app.cfg.paths.typst, "compile", "--root", "/" });
        const fonts = app.expand(app.cfg.paths.fonts);
        if (sys.exists(io, fonts)) try argv.appendSlice(a, &.{ "--font-path", fonts, "--ignore-system-fonts" });
        try argv.appendSlice(a, &.{ "--ppi", "72", typ_path, try std.fmt.allocPrint(a, "{s}/sheet-{{0p}}.png", .{dest}) });
        const r = sys.run(a, io, argv.items, .{ .timeout_s = 600 });
        if (!r.ok) return app.fail("联络表排版失败（typst）：{s}", .{r.describe(a)});
        for (files.items) |f| if (!sys.exists(io, f)) app.problems.add("联络表少了一页：{s}", .{f});
        if (!app.problems.ok()) return Failed;
    }
    sys.log("联络表", "{d} 个画面、{d} 格、{d} 页{s}，用时 {d:.1} 秒", .{ n_scenes, cells.items.len, pages.items.len, if (cached) "（缓存）" else "", sys.now() - t0 });
    return app.ok(.{
        .ok = true,
        .pages = files.items,
        .scenes = n_scenes,
        .cells = cells.items.len,
        .columns = columns,
        .per_page = per_page,
        .cell_width = cell_width,
        .cached = cached,
        .frames = fpath,
    });
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

test "页名与 Typst 的 {0p} 一致" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    try std.testing.expectEqualStrings("/d/sheet-3.png", try pageName(a, "/d", 3, 9));
    try std.testing.expectEqualStrings("/d/sheet-03.png", try pageName(a, "/d", 3, 12));
}

test "frames.json 读写" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const text = try common.stringify(a, FramesFile{ .title = "t", .scenes = &.{.{ .id = "s01", .template = "story", .start = 1.5, .duration = 4, .step_starts = &.{ 0, 2 }, .bases = &.{"/w/b-1.png"}, .overlays = &.{ "/w/o-1.png", "/w/o-2.png" } }} });
    const back = try json.parseFromSliceLeaky(FramesFile, a, text, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 1), back.scenes.len);
    try std.testing.expectEqualStrings("/w/o-2.png", back.scenes[0].overlays[1]);
    try std.testing.expectApproxEqAbs(@as(f64, 2), back.scenes[0].step_starts[1], 1e-9);
}
