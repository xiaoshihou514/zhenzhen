//! 不出片的命令：模板目录、工具说明、分镜校验、播音稿检查、读法、数字、地名、出处检查、图表。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const storyboard = @import("storyboard.zig");
const reading = @import("reading.zig");
const numbers = @import("numbers.zig");
const evidence = @import("evidence.zig");
const timeline = @import("timeline.zig");
const lint = @import("lint.zig");
const shots = @import("shots.zig");
const config = @import("config.zig");
const audio = @import("audio.zig");
const tools = @import("tools.zig");
const mapview = @import("mapview.zig");
const utf8 = @import("utf8.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Failed = app_mod.Failed;

// ───────────────────────────── 模板目录与工具 ─────────────────────────────

/// 有条件启用的模板现在能不能用（地图：有没有经人确认、数据未变的视野）。
fn availability(app: *App) catalog.Availability {
    return .{ .maps = mapview.anyApproved(app.arena, app.io, &app.cfg, app.env) };
}

pub fn catalogCmd(app: *App) !Reply {
    const format = app.str("format") orelse "json";
    const include_disabled = app.flag("include_disabled");
    const av = availability(app);
    var aw: std.Io.Writer.Allocating = .init(app.arena);
    if (std.mem.eql(u8, format, "markdown")) {
        try catalog.markdown(&aw.writer, include_disabled, av);
        return app.ok(.{ .ok = true, .markdown = aw.written() });
    }
    if (!std.mem.eql(u8, format, "json")) return app.fail("format 只能是 json 或 markdown，实际是“{s}”", .{format});
    var s: json.Stringify = .{ .writer = &aw.writer };
    try catalog.writeCatalogJson(&s, include_disabled, av);
    const templates = try common.parse(app.arena, aw.written());
    return app.ok(.{ .ok = true, .templates = templates });
}

pub fn schemaCmd(app: *App) !Reply {
    const av = availability(app);
    var out: std.ArrayList(tools.Out) = .empty;
    if (app.str("tool")) |name| {
        const t = tools.find(name) orelse {
            var names: std.ArrayList([]const u8) = .empty;
            for (tools.tools) |x| try names.append(app.arena, x.name);
            return app.fail("没有工具“{s}”（可用：{s}）", .{ name, try std.mem.join(app.arena, "、", names.items) });
        };
        try out.append(app.arena, try tools.describe(app.arena, t, av));
    } else {
        for (tools.tools) |t| try out.append(app.arena, try tools.describe(app.arena, t, av));
    }
    return app.ok(.{ .ok = true, .tools = out.items });
}

// ───────────────────────────── 分镜校验（F2） ─────────────────────────────

/// 由每句的时长排时间线（校验时用估计时长，出片时用实测时长）。每句另带停顿要用的上下文（H4：句长、
/// 句末标点、是否引语、文字的散列）；片头画面开头留 video.intro_lead（Z2），转场画面留 pauses.transition_lead。
pub fn sceneInputs(arena: std.mem.Allocator, cfg: config.Config, sb: storyboard.Storyboard, durations: []const []const f64, keep: []const bool) ![]timeline.SceneIn {
    var out: std.ArrayList(timeline.SceneIn) = .empty;
    // 章节起点：被删掉的画面开的章，挪到它之后第一个保留的画面。
    var starts = try arena.alloc(bool, sb.scenes.len);
    @memset(starts, false);
    for (sb.chapters) |ch| {
        var i = sb.sceneIndex(ch.start) orelse continue;
        while (i < sb.scenes.len and !keep[i]) i += 1;
        if (i < sb.scenes.len) starts[i] = true;
    }
    for (sb.scenes, 0..) |s, i| {
        if (!keep[i]) continue;
        const lines = try arena.alloc(timeline.LineIn, s.lines.len);
        for (s.lines, 0..) |l, j| lines[j] = .{
            .duration = durations[i][j],
            .step = l.step,
            .pause = l.pause,
            .chars = @intFromFloat(@min(10000, utf8.spokenLen(l.speech orelse l.text))),
            .ending = timeline.endingOf(l.text),
            .quote = std.mem.eql(u8, l.voice, "quote"),
            .hash = timeline.textHash(l.text),
        };
        const name = s.template.name;
        const lead: ?f64 = if (std.mem.eql(u8, name, "opening"))
            cfg.video.intro_lead
        else if (audio.isTransition(name, audio.hasText(s.data)))
            cfg.pauses.transition_lead
        else
            null;
        try out.append(arena, .{ .lines = lines, .steps = s.steps, .min_seconds = s.min_seconds, .item = s.item, .chapter_start = starts[i] and i > 0, .lead = lead });
    }
    return out.items;
}

pub fn validateCmd(app: *App) !Reply {
    const r = try app.loadStoryboard();
    const sb = r.sb;
    var warnings: std.ArrayList([]const u8) = .empty;
    var durations = try app.arena.alloc([]f64, sb.scenes.len);
    var keep = try app.arena.alloc(bool, sb.scenes.len);
    var n_lines: usize = 0;
    var reserves: usize = 0;
    for (sb.scenes, 0..) |s, i| {
        keep[i] = !s.reserve;
        if (s.reserve) reserves += 1;
        durations[i] = try app.arena.alloc(f64, s.lines.len);
        for (s.lines, 0..) |l, j| {
            n_lines += 1;
            durations[i][j] = app.estimate(l.text, l.speech, l.voice);
            // 播音稿的机械检查：校验时只作提醒，提交工具另行把关。
            const text = l.speech orelse l.text;
            const rep = try reading.checkSpeech(app.arena, text, app.lexicon(), app.rateFor(l.voice));
            for (rep.problems) |p| try warnings.append(app.arena, try std.fmt.allocPrint(app.arena, "scenes[{d}].lines[{d}]（{s}）：{s}", .{ i, j, s.id, p }));
        }
    }
    const tl = try timeline.build(app.arena, try sceneInputs(app.arena, app.cfg, sb, durations, keep), app.cfg.pauses, sb.fps);
    if (sb.target) |t| {
        const lo = t.seconds * (1 - t.tolerance);
        const hi = t.seconds * (1 + t.tolerance);
        if (tl.total < lo or tl.total > hi) {
            try warnings.append(app.arena, try std.fmt.allocPrint(app.arena, "估计总时长约 {d:.0} 秒，不在目标 {d:.0}～{d:.0} 秒之内（出片时按优先级删减或补候补，见 priority 与 reserve）", .{ tl.total, lo, hi }));
        }
    }
    if (sb.chapters.len == 0) try warnings.append(app.arena, "没有写章节（chapters）；出片时整片算一章");
    // 质量提示与节奏指标（R2、R3）：按估计的时间线算，出片后 render 给实际值。
    const est = try app.arena.alloc(f64, tl.scenes.len);
    for (tl.scenes, est) |x, *d| d.* = x.duration;
    const quality = try lint.review(app.arena, app.io, &app.cfg, sb, tl, keep, try shots.transitionNames(app.arena, sb.scenes, est, keep), true);
    return app.ok(.{
        .ok = true,
        .id = sb.id,
        .scenes = sb.scenes.len,
        .reserve_scenes = reserves,
        .lines = n_lines,
        .estimated_seconds = @round(tl.total * 10) / 10,
        .warnings = warnings.items,
        .hints = quality.hints,
        .metrics = quality.metrics,
    });
}

// ───────────────────────────── 播音稿、读法、数字 ─────────────────────────────

pub fn checkSpeechCmd(app: *App) !Reply {
    const text = try app.need("text", "播音稿");
    const role = app.str("voice") orelse "anchor";
    const rep = try reading.checkSpeech(app.arena, text, app.lexicon(), app.rateFor(role));
    return app.ok(.{
        .ok = true,
        .passed = rep.problems.len == 0,
        .seconds = @round((rep.seconds + app.cfg.speech.line_overhead) * 10) / 10,
        .chars = rep.chars,
        .speech = rep.speech,
        .problems = rep.problems,
        .warnings = rep.warnings,
    });
}

pub fn readingCmd(app: *App) !Reply {
    const text = try app.need("text", "显示文字");
    const conv = try reading.convert(app.arena, text, app.lexicon());
    const Seg = struct { text: []const u8, speech: []const u8 };
    var segs: std.ArrayList(Seg) = .empty;
    for (conv.speech.segments, conv.identity) |s, id| {
        if (id) continue;
        try segs.append(app.arena, .{ .text = text[s.text_start..s.text_end], .speech = conv.speech.text[s.speech_start..s.speech_end] });
    }
    return app.ok(.{ .ok = true, .speech = conv.speech.text, .changes = segs.items });
}

pub fn numbersCmd(app: *App) !Reply {
    const text = try app.need("text", "文字");
    const ns = try numbers.extract(app.arena, text);
    const N = struct {
        text: []const u8,
        value: f64,
        kind: []const u8,
        precision: f64,
        approx: bool,
        /// 计量单位的写法、量纲、换算到基本单位的值与币种（O1）；没有单位时省略。
        unit: ?[]const u8 = null,
        dim: ?[]const u8 = null,
        base: ?f64 = null,
        currency: ?[]const u8 = null,
    };
    var out: std.ArrayList(N) = .empty;
    for (ns) |n| {
        var item: N = .{ .text = text[n.start..n.end], .value = n.value, .kind = @tagName(n.kind), .precision = n.precision, .approx = n.approx };
        const u = std.mem.trim(u8, text[n.end..@max(n.end, n.unit_end)], " \t-");
        if (u.len > 0) item.unit = u;
        if (n.dim != .none) {
            item.dim = @tagName(n.dim);
            item.base = n.base();
        }
        if (n.currency.len > 0) item.currency = n.currency;
        try out.append(app.arena, item);
    }
    return app.ok(.{ .ok = true, .numbers = out.items });
}

// ───────────────────────────── 地名（K2 locate） ─────────────────────────────

pub fn locateCmd(app: *App) !Reply {
    const q = try app.need("place", "地名");
    const places = app.places();
    if (places.list.len == 0) return app.fail("地名库是空的：请先生成 data/places.json（zzdev map-places，见 data/map/说明.md）", .{});
    if (places.locate(q)) |p| {
        const vname = app.str("view") orelse return app.ok(.{ .ok = true, .id = p.id, .name = p.name, .country = p.country, .kind = p.kind, .lon = p.lon, .lat = p.lat });
        const v = places.view(vname) orelse {
            var names: std.ArrayList([]const u8) = .empty;
            for (places.views) |x| try names.append(app.arena, x.slug);
            return app.fail("没有地图视野“{s}”（可用：{s}）", .{ vname, try std.mem.join(app.arena, "、", names.items) });
        };
        const xy = v.project(p.lon, p.lat);
        const inside = xy[0] >= 0 and xy[1] >= 0 and xy[0] <= v.width and xy[1] <= v.height;
        return app.ok(.{ .ok = true, .id = p.id, .name = p.name, .country = p.country, .kind = p.kind, .lon = p.lon, .lat = p.lat, .view = v.slug, .x = @round(xy[0] * 10) / 10, .y = @round(xy[1] * 10) / 10, .in_view = inside });
    }
    const sug = places.suggest(q, 6);
    var names: std.ArrayList([]const u8) = .empty;
    for (sug) |p| try names.append(app.arena, p.name);
    const msg = if (names.items.len > 0)
        try std.fmt.allocPrint(app.arena, "地名库里查不到“{s}”；相近的有：{s}", .{ q, try std.mem.join(app.arena, "、", names.items) })
    else
        try std.fmt.allocPrint(app.arena, "地名库里查不到“{s}”；地图上不能标这个地点，请换用查得到的地名或不标注", .{q});
    return .{ .ok = false, .body = try common.stringify(app.arena, .{ .ok = false, .problems = &[_][]const u8{msg}, .suggestions = names.items }) };
}

// ───────────────────────────── 出处检查（G1～G5） ─────────────────────────────

pub const Check = struct {
    where: []const u8 = "",
    kind: []const u8,
    text: []const u8 = "",
    verdict: []const u8,
    reason: []const u8,
    /// 不符时原文里换算后对得上的写法（O3，例如“360万千瓦”）；没有时不输出。
    suggestion: ?[]const u8 = null,
};

fn verdictName(v: evidence.Verdict) []const u8 {
    return @tagName(v);
}

fn missingNote(app: *App, missing: []const []const u8) []const u8 {
    if (missing.len == 0) return "";
    return std.fmt.allocPrint(app.arena, "（取不到原文：{s}）", .{std.mem.join(app.arena, "、", missing) catch ""}) catch "";
}

/// 一句话里的数字都要在原文里找到（G3）。
fn checkSentence(app: *App, text: []const u8, refs: []const []const u8) !evidence.Result {
    var missing: std.ArrayList([]const u8) = .empty;
    const srcs = app.sourcesFor(refs, &missing);
    if (refs.len == 0) {
        // 没有出处：句中有要核对的数字时记“无法判断”。
        const r = try evidence.checkSentence(app.arena, text, &.{.{ .id = "", .text = "" }});
        if (r.verdict == .holds) return r;
        return .{ .verdict = .unknown, .reason = "句中有数字，但没有写出处（refs）" };
    }
    var r = try evidence.checkSentence(app.arena, text, srcs);
    if (r.verdict != .holds and missing.items.len > 0) r.reason = try std.fmt.allocPrint(app.arena, "{s}{s}", .{ r.reason, missingNote(app, missing.items) });
    return r;
}

/// 原文片段（G2）在哪一份原文里；再看显示的数字是否与片段相符（G3）。
fn checkSnippet(app: *App, shown: ?[]const u8, snippet: []const u8, refs: []const []const u8) !evidence.Result {
    var missing: std.ArrayList([]const u8) = .empty;
    const srcs = app.sourcesFor(refs, &missing);
    if (srcs.len == 0) return .{ .verdict = .unknown, .reason = try std.fmt.allocPrint(app.arena, "没有可用的原文，无法核对片段{s}", .{missingNote(app, missing.items)}) };
    var found: ?[]const u8 = null;
    for (srcs) |s| {
        if (try evidence.snippetIn(app.arena, snippet, s.text)) {
            found = s.id;
            break;
        }
    }
    if (found == null) return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(app.arena, "原文片段不在原文里（去掉空白差异后也找不到）：“{s}”{s}", .{ snippet, missingNote(app, missing.items) }) };
    if (shown) |t| {
        const r = try evidence.checkSentence(app.arena, t, &.{.{ .id = "片段", .text = snippet }});
        if (r.verdict == .mismatch) return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(app.arena, "“{s}”与原文片段不符：{s}", .{ t, r.reason }), .suggestion = r.suggestion };
    }
    return .{ .verdict = .holds, .reason = try std.fmt.allocPrint(app.arena, "原文片段出现在“{s}”里", .{found.?}) };
}

fn checkQuote(app: *App, text: []const u8, refs: []const []const u8) !evidence.Result {
    var missing: std.ArrayList([]const u8) = .empty;
    const srcs = app.sourcesFor(refs, &missing);
    var r = try evidence.checkQuote(app.arena, text, srcs);
    if (r.verdict != .holds and missing.items.len > 0) r.reason = try std.fmt.allocPrint(app.arena, "{s}{s}", .{ r.reason, missingNote(app, missing.items) });
    return r;
}

/// 图表的一个数据点：片段在原文里，数值按单位换算后与片段相符。
pub fn checkPoint(app: *App, value: f64, unit: ?[]const u8, snippet: ?[]const u8, ref: ?[]const u8) !evidence.Result {
    const sn = snippet orelse return .{ .verdict = .unknown, .reason = "没有给出原文片段（evidence）" };
    const id = ref orelse return .{ .verdict = .unknown, .reason = "没有给出出处编号（source）" };
    const text = app.source(id) orelse return .{ .verdict = .unknown, .reason = try std.fmt.allocPrint(app.arena, "取不到出处“{s}”的原文", .{id}) };
    return evidence.checkValueWithUnit(app.arena, value, unit orelse "", sn, text);
}

fn add(app: *App, list: *std.ArrayList(Check), where: []const u8, kind: []const u8, text: []const u8, r: evidence.Result) !void {
    try list.append(app.arena, .{ .where = where, .kind = kind, .text = text, .verdict = verdictName(r.verdict), .reason = r.reason, .suggestion = r.suggestion });
}

fn checkItem(app: *App, item: json.Value, where: []const u8, out: *std.ArrayList(Check)) !void {
    const o = common.getObject(item) orelse return app.fail("{s}：检查项应当是对象", .{where});
    const kind = common.str(o, "kind") orelse "sentence";
    const refs = app_mod.stringList(app.arena, common.field(o, "refs"));
    const text = common.str(o, "text") orelse "";
    if (std.mem.eql(u8, kind, "sentence")) {
        try add(app, out, where, kind, text, try checkSentence(app, text, refs));
    } else if (std.mem.eql(u8, kind, "quote")) {
        try add(app, out, where, kind, text, try checkQuote(app, text, refs));
    } else if (std.mem.eql(u8, kind, "snippet")) {
        const sn = common.str(o, "evidence") orelse return app.fail("{s}：snippet 检查要写 evidence", .{where});
        try add(app, out, where, kind, sn, try checkSnippet(app, if (text.len > 0) text else null, sn, refs));
    } else if (std.mem.eql(u8, kind, "value")) {
        const v = common.num(o, "value") orelse return app.fail("{s}：value 检查要写数值 value", .{where});
        const ref = if (refs.len > 0) refs[0] else common.str(o, "source");
        try add(app, out, where, kind, text, try checkPoint(app, v, common.str(o, "unit"), common.str(o, "evidence"), ref));
    } else return app.fail("{s}.kind：只能是 sentence、quote、snippet、value，实际是“{s}”", .{ where, kind });
}

/// 整部分镜：带出处的句子、画面数据里的原文片段与引语、图表的数据点。
pub fn checkStoryboard(app: *App, sb: storyboard.Storyboard, out: *std.ArrayList(Check)) !void {
    const a = app.arena;
    for (sb.scenes, 0..) |s, i| {
        var scene_refs: std.ArrayList([]const u8) = .empty;
        for (s.lines, 0..) |l, j| {
            for (l.refs) |r| try scene_refs.append(a, r);
            const where = try std.fmt.allocPrint(a, "scenes[{d}].lines[{d}]（{s}）", .{ i, j, s.id });
            const r = try checkSentence(app, l.text, l.refs);
            if (l.refs.len == 0 and r.verdict == .holds) continue;
            try add(app, out, where, "sentence", l.text, r);
        }
        const data = common.getObject(s.data) orelse continue;
        const base = try std.fmt.allocPrint(a, "scenes[{d}].data（{s}）", .{ i, s.id });
        // 引语卡：中文引语逐字出现在原文里；译文无法逐字核对。
        if (std.mem.eql(u8, s.template.name, "quote")) {
            if (common.str(data, "text")) |q| {
                const translated = common.boolean(data, "translated") orelse false;
                if (!translated) try add(app, out, try std.fmt.allocPrint(a, "{s}.text", .{base}), "quote", q, try checkQuote(app, q, scene_refs.items));
            }
            if (common.str(data, "evidence")) |sn| try add(app, out, try std.fmt.allocPrint(a, "{s}.evidence", .{base}), "snippet", sn, try checkSnippet(app, null, sn, scene_refs.items));
        }
        // 列表里带 evidence 的项：数字卡的 value、大事记的 text、各方说法的 says。
        var it = data.iterator();
        while (it.next()) |e| {
            const arr = switch (e.value_ptr.*) {
                .array => |x| x.items,
                else => continue,
            };
            for (arr, 0..) |item, k| {
                const io = common.getObject(item) orelse continue;
                const sn = common.str(io, "evidence") orelse continue;
                const shown = common.str(io, "value") orelse common.str(io, "text");
                const where = try std.fmt.allocPrint(a, "{s}.{s}[{d}]", .{ base, e.key_ptr.*, k });
                try add(app, out, where, "snippet", shown orelse sn, try checkSnippet(app, shown, sn, scene_refs.items));
            }
        }
    }
    // 图表素材的每个数据点。
    var ait = sb.assets.iterator();
    while (ait.next()) |e| {
        const asset = e.value_ptr.*;
        if (asset.kind != .chart) continue;
        for (asset.points, 0..) |p, k| {
            const where = try std.fmt.allocPrint(a, "assets.{s}.points[{d}]（{s}）", .{ e.key_ptr.*, k, p.label });
            try add(app, out, where, "value", p.label, try checkPoint(app, p.value, asset.unit, p.evidence, p.source));
        }
    }
}

pub fn evidenceCmd(app: *App) !Reply {
    var out: std.ArrayList(Check) = .empty;
    if (app.str("related")) |sentence| {
        const k: usize = @intCast(@max(1, @min(20, common.int(app.req, "k") orelse 3)));
        var srcs: std.ArrayList(evidence.Source) = .empty;
        const refs = app_mod.stringList(app.arena, common.field(app.req, "refs"));
        if (refs.len > 0) {
            var missing: std.ArrayList([]const u8) = .empty;
            try srcs.appendSlice(app.arena, app.sourcesFor(refs, &missing));
        } else if (common.field(app.req, "sources")) |sv| if (common.getObject(sv)) |so| {
            var it = so.iterator();
            while (it.next()) |e| if (e.value_ptr.* == .string) try srcs.append(app.arena, .{ .id = e.key_ptr.*, .text = e.value_ptr.string });
        };
        if (srcs.items.len == 0) return app.fail("没有原文：related 要配合 sources，或 refs 加 sources_dir", .{});
        const ps = try evidence.related(app.arena, sentence, srcs.items, k);
        const P = struct { source: []const u8, score: f64, text: []const u8 };
        var list: std.ArrayList(P) = .empty;
        for (ps) |p| try list.append(app.arena, .{ .source = p.source, .score = @round(p.score * 1000) / 1000, .text = p.text });
        return app.ok(.{ .ok = true, .passages = list.items });
    }
    if (common.array(app.req, "items")) |items| {
        for (items, 0..) |item, i| try checkItem(app, item, try std.fmt.allocPrint(app.arena, "items[{d}]", .{i}), &out);
    } else if (common.field(app.req, "storyboard") != null or common.field(app.req, "scenes") != null) {
        const r = try app.loadStoryboard();
        try checkStoryboard(app, r.sb, &out);
    } else return app.fail("请求要写 items（检查项）、storyboard（整部分镜）或 related（找相关段落）之一", .{});
    var mismatch: usize = 0;
    var unknown: usize = 0;
    for (out.items) |c| {
        if (std.mem.eql(u8, c.verdict, "mismatch")) mismatch += 1;
        if (std.mem.eql(u8, c.verdict, "unknown")) unknown += 1;
    }
    return app.ok(.{ .ok = true, .passed = mismatch == 0, .mismatch = mismatch, .unknown = unknown, .results = out.items });
}

// ───────────────────────────── 图表（K2 make_chart） ─────────────────────────────

pub fn makeChartCmd(app: *App) !Reply {
    const a = app.arena;
    // 结构按分镜素材的同一套规则查（V1）。
    var copy: json.ObjectMap = .empty;
    try copy.put(a, "kind", .{ .string = "chart" });
    for ([_][]const u8{ "type", "title", "unit", "source", "points" }) |k| {
        if (common.field(app.req, k)) |v| try copy.put(a, k, v);
    }
    const dummy = app.options(".");
    const before = app.problems.slice().len;
    const asset = storyboard.parseAsset(a, "chart", .{ .object = copy }, "图表", dummy, ".", &app.problems) orelse return Failed;
    if (app.problems.slice().len > before) return Failed;
    var warnings: std.ArrayList([]const u8) = .empty;
    var checks: std.ArrayList(Check) = .empty;
    for (asset.points, 0..) |p, i| {
        const where = try std.fmt.allocPrint(a, "points[{d}]（{s}）", .{ i, p.label });
        if (p.source == null) app.problems.add("{s}.source：缺少出处编号", .{where});
        if (p.evidence == null) app.problems.add("{s}.evidence：缺少原文片段", .{where});
        if (p.source == null or p.evidence == null) continue;
        if (app.source(p.source.?) == null) {
            app.problems.add("{s}.source：取不到出处“{s}”的原文（请求里给 sources 或 sources_dir）", .{ where, p.source.? });
            continue;
        }
        const r = try checkPoint(app, p.value, asset.unit, p.evidence, p.source);
        try add(app, &checks, where, "value", p.label, r);
        switch (r.verdict) {
            .holds => {},
            .mismatch => app.problems.add("{s}：{s}", .{ where, r.reason }),
            .unknown => try warnings.append(a, try std.fmt.allocPrint(a, "{s}：{s}（不算不符，交核查）", .{ where, r.reason })),
        }
    }
    if (!app.problems.ok()) return Failed;
    const canonical = try common.stringify(a, json.Value{ .object = copy });
    const id = try std.fmt.allocPrint(a, "chart-{s}", .{common.hashHex(a, &.{canonical})[0..10]});
    return app.ok(.{ .ok = true, .id = id, .asset = json.Value{ .object = copy }, .checks = checks.items, .warnings = warnings.items });
}
