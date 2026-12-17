//! 节奏指标（R3）：非文字画面的时长占比、不同照片数、最长的无非文字画面段、文字卡静止时长占比、
//! 60 秒内重复用图、各模板时长占比、转场数、平均画面时长，以及需求第 2 节的目标是否达到。
//!
//! 输入与质量提示相同（lint.Scene）：validate 给估算值，render 给实际值。纯函数。

const std = @import("std");
const lint = @import("lint.zig");
const Allocator = std.mem.Allocator;

/// 最长的一段连续文字卡。
pub const Run = struct {
    seconds: f64 = 0,
    /// 全片里的起止（秒）与首尾画面。
    start: f64 = 0,
    end: f64 = 0,
    from: []const u8 = "",
    to: []const u8 = "",
};

pub const Share = struct { template: []const u8, seconds: f64, share: f64 };

/// 一项目标：`value` 与 `goal` 按 `op`（">=" 或 "<="）比较。
pub const Target = struct { metric: []const u8, op: []const u8, goal: f64, value: f64, passed: bool };

pub const Metrics = struct {
    /// 时间线是估计的（validate）还是配音后的实际值（render）。
    estimated: bool,
    /// briefing（简报）或 deep（深度报告：有 chapter 模板的画面）；目标按它取。
    program: []const u8,
    duration: f64,
    scenes: usize,
    mean_scene_seconds: f64,
    /// 非文字画面（照片、地图、图表、示意图、带照片的人物卡等）的时长与占比。
    visual_seconds: f64,
    visual_share: f64,
    /// 不同的照片（素材文件）数；头版的版面图不算。
    photos: usize,
    /// 没有任何非文字画面的稿件（同一 item 的画面里没有照片、地图、图表等）。
    items_without_visual: []const []const u8,
    /// 最长的无非文字画面段。
    longest_text_run: Run,
    /// 文字卡上一步超过 12 秒的，整步算静止；占全片的比例。
    static_seconds: f64,
    static_share: f64,
    /// 同一张图 60 秒内又出现的次数。
    image_repeats: usize,
    /// 不是硬切（cut）的场间转场数。
    transitions: usize,
    /// 文字卡之间、进入章节（段落）处仍是硬切的地方。
    hard_cuts: usize,
    /// 各模板的时长占比，从大到小。
    templates: []const Share,
    targets: []const Target,
    /// 目标是否全部达到。
    passed: bool,
};

fn r1(x: f64) f64 {
    return @round(x * 10) / 10;
}

fn r3(x: f64) f64 {
    return @round(x * 1000) / 1000;
}

fn byShare(_: void, a: Share, b: Share) bool {
    if (a.seconds != b.seconds) return a.seconds > b.seconds;
    return std.mem.lessThan(u8, a.template, b.template);
}

fn target(list: *std.ArrayList(Target), arena: Allocator, metric: []const u8, op: []const u8, goal: f64, value: f64) !void {
    const passed = if (std.mem.eql(u8, op, ">=")) value >= goal - 1e-9 else value <= goal + 1e-9;
    try list.append(arena, .{ .metric = metric, .op = op, .goal = goal, .value = value, .passed = passed });
}

pub fn compute(arena: Allocator, scenes: []const lint.Scene, estimated: bool) !Metrics {
    var total: f64 = 0;
    var visual_secs: f64 = 0;
    var static_secs: f64 = 0;
    var longest: Run = .{};
    var cur: ?Run = null;
    var deep = false;
    var transitions: usize = 0;
    var hard_cuts: usize = 0;
    var tmpl: std.StringArrayHashMapUnmanaged(f64) = .empty;
    var photos: std.StringHashMapUnmanaged(void) = .empty;
    // 稿件 → 有没有非文字画面（按第一次出现的先后）。
    var items: std.StringArrayHashMapUnmanaged(bool) = .empty;

    for (scenes, 0..) |s, i| {
        total += s.duration;
        const gop = try tmpl.getOrPut(arena, s.template);
        gop.value_ptr.* = (if (gop.found_existing) gop.value_ptr.* else 0) + s.duration;
        if (std.mem.eql(u8, s.template, "chapter")) deep = true;
        const vis = lint.visual(s);
        if (vis) {
            visual_secs += s.duration;
            cur = null;
        } else {
            var r = cur orelse Run{ .start = s.start, .from = s.id };
            r.end = s.end();
            r.to = s.id;
            r.seconds = r.end - r.start;
            cur = r;
            if (r.seconds > longest.seconds) longest = r;
            for (0..s.steps()) |k| {
                const len = s.stepEnd(k) - s.stepStart(k);
                if (len > lint.static_limit) static_secs += len;
            }
        }
        if (!std.mem.eql(u8, s.template, "front-page")) {
            for (s.images) |im| try photos.put(arena, im.file, {});
        }
        if (s.item) |it| {
            const g = try items.getOrPut(arena, it);
            g.value_ptr.* = (g.found_existing and g.value_ptr.*) or vis;
        }
        if (i > 0) {
            if (!std.mem.eql(u8, s.transition, "cut")) {
                transitions += 1;
            } else if (s.chapter_start or (!vis and !lint.visual(scenes[i - 1]))) {
                hard_cuts += 1;
            }
        }
    }

    var shares: std.ArrayList(Share) = .empty;
    var it = tmpl.iterator();
    while (it.next()) |e| try shares.append(arena, .{ .template = e.key_ptr.*, .seconds = e.value_ptr.*, .share = if (total > 0) e.value_ptr.* / total else 0 });
    std.mem.sort(Share, shares.items, {}, byShare);
    for (shares.items) |*x| {
        x.seconds = r1(x.seconds);
        x.share = r3(x.share);
    }

    var missing: std.ArrayList([]const u8) = .empty;
    var iit = items.iterator();
    while (iit.next()) |e| if (!e.value_ptr.*) try missing.append(arena, e.key_ptr.*);

    const repeats = (try lint.imageRepeats(arena, scenes)).len;
    const visual_share = if (total > 0) visual_secs / total else 0;
    const static_share = if (total > 0) static_secs / total else 0;

    // 需求第 2 节的目标。
    var targets: std.ArrayList(Target) = .empty;
    if (deep) {
        try target(&targets, arena, "visual_share", ">=", 0.35, r3(visual_share));
        try target(&targets, arena, "photos", ">=", 12, @floatFromInt(photos.count()));
        try target(&targets, arena, "longest_text_run", "<=", 90, r1(longest.seconds));
        try target(&targets, arena, "static_share", "<=", 0.10, r3(static_share));
    } else {
        try target(&targets, arena, "visual_share", ">=", 0.45, r3(visual_share));
        try target(&targets, arena, "items_without_visual", "<=", 0, @floatFromInt(missing.items.len));
        try target(&targets, arena, "longest_text_run", "<=", 60, r1(longest.seconds));
        try target(&targets, arena, "static_share", "<=", 0.05, r3(static_share));
    }
    try target(&targets, arena, "image_repeats", "<=", 0, @floatFromInt(repeats));
    try target(&targets, arena, "hard_cuts", "<=", 0, @floatFromInt(hard_cuts));
    var passed = true;
    for (targets.items) |t| passed = passed and t.passed;

    longest.seconds = r1(longest.seconds);
    longest.start = r1(longest.start);
    longest.end = r1(longest.end);
    return .{
        .estimated = estimated,
        .program = if (deep) "deep" else "briefing",
        .duration = r1(total),
        .scenes = scenes.len,
        .mean_scene_seconds = if (scenes.len > 0) r1(total / @as(f64, @floatFromInt(scenes.len))) else 0,
        .visual_seconds = r1(visual_secs),
        .visual_share = r3(visual_share),
        .photos = photos.count(),
        .items_without_visual = missing.items,
        .longest_text_run = longest,
        .static_seconds = r1(static_secs),
        .static_share = r3(static_share),
        .image_repeats = repeats,
        .transitions = transitions,
        .hard_cuts = hard_cuts,
        .templates = shares.items,
        .targets = targets.items,
        .passed = passed,
    };
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

test "节奏指标：占比、最长文字段、静止、重复用图、模板占比、转场" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var s0 = try lint.testScene(a, 0, "open", "opening", "{}", 0, 10, 1);
    s0.item = null;
    var s1 = try lint.testScene(a, 1, "p1", "story", "{}", 10, 20, 1);
    s1.images = &.{.{ .asset = "i1", .file = "/x/1.jpg" }};
    s1.item = "A01";
    var s2 = try lint.testScene(a, 2, "f1", "figures", "{}", 30, 30, 2);
    s2.step_starts = &.{ 0, 14 }; // 14 秒、16 秒：都算静止
    s2.item = "A01";
    var s3 = try lint.testScene(a, 3, "a1", "anchor", "{}", 60, 10, 1);
    s3.item = "A02";
    s3.transition = "push";
    var s4 = try lint.testScene(a, 4, "p2", "story", "{}", 70, 10, 1);
    s4.images = &.{.{ .asset = "i1", .file = "/x/1.jpg" }};
    var s5 = try lint.testScene(a, 5, "fp", "front-page", "{}", 80, 20, 1);
    s5.images = &.{.{ .asset = "page", .file = "/x/page.png" }};
    var s6 = try lint.testScene(a, 6, "out", "outro", "{}", 100, 8, 1);
    s6.chapter_start = true;
    const m = try compute(a, &.{ s0, s1, s2, s3, s4, s5, s6 }, true);
    try testing.expectEqualStrings("briefing", m.program);
    try testing.expectApproxEqAbs(@as(f64, 108), m.duration, 1e-9);
    try testing.expectEqual(@as(usize, 7), m.scenes);
    try testing.expectApproxEqAbs(@as(f64, 15.4), m.mean_scene_seconds, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 50), m.visual_seconds, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.463), m.visual_share, 1e-9);
    // 头版的版面图不算照片。
    try testing.expectEqual(@as(usize, 1), m.photos);
    // A02 只有一张主持卡。
    try testing.expectEqual(@as(usize, 1), m.items_without_visual.len);
    try testing.expectEqualStrings("A02", m.items_without_visual[0]);
    try testing.expectApproxEqAbs(@as(f64, 40), m.longest_text_run.seconds, 1e-9);
    try testing.expectEqualStrings("f1", m.longest_text_run.from);
    try testing.expectEqualStrings("a1", m.longest_text_run.to);
    try testing.expectApproxEqAbs(@as(f64, 30), m.longest_text_run.start, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 30), m.static_seconds, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.278), m.static_share, 1e-9);
    // p1 的图 40 秒后在 p2 又出现。
    try testing.expectEqual(@as(usize, 1), m.image_repeats);
    // a1 用了推移；进入片尾（开章）是硬切；f1 前面是照片，不算。
    try testing.expectEqual(@as(usize, 1), m.transitions);
    try testing.expectEqual(@as(usize, 1), m.hard_cuts);
    // story 与 figures 都是 30 秒：同样长时按模板名排。
    try testing.expectEqualStrings("figures", m.templates[0].template);
    try testing.expectApproxEqAbs(@as(f64, 30), m.templates[0].seconds, 1e-9);
    try testing.expectEqualStrings("story", m.templates[1].template);
    try testing.expectApproxEqAbs(@as(f64, 0.278), m.templates[1].share, 1e-9);
    try testing.expect(!m.passed);
    for (m.targets) |t| {
        if (std.mem.eql(u8, t.metric, "visual_share")) try testing.expect(t.passed);
        if (std.mem.eql(u8, t.metric, "longest_text_run")) try testing.expect(t.passed);
        if (std.mem.eql(u8, t.metric, "static_share")) try testing.expect(!t.passed);
    }
}

test "有章节卡的是深度报告，目标按深度报告取" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const ch = try lint.testScene(a, 0, "ch1", "chapter", "{}", 0, 4, 1);
    var c = try lint.testScene(a, 1, "c", "chart", "{}", 4, 10, 2);
    c.transition = "wipe";
    const m = try compute(a, &.{ ch, c }, false);
    try testing.expectEqualStrings("deep", m.program);
    try testing.expect(!m.estimated);
    try testing.expectApproxEqAbs(@as(f64, 10.0 / 14.0), m.visual_share, 1e-3);
    try testing.expectEqual(@as(usize, 0), m.hard_cuts);
    try testing.expectEqual(@as(usize, 1), m.transitions);
    var photos_goal: f64 = 0;
    for (m.targets) |t| if (std.mem.eql(u8, t.metric, "photos")) {
        photos_goal = t.goal;
    };
    try testing.expectApproxEqAbs(@as(f64, 12), photos_goal, 1e-9);
}
