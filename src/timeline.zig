//! 时间线（T1～T4）：由配音的实测时长排出每个画面、每一句、每一步的起止。纯函数，可单独测试。

const std = @import("std");
const config = @import("config.zig");
const Allocator = std.mem.Allocator;

/// 句末标点（H4）：句号、问号、叹号一类停得长一点，逗号一类或没有标点停得短一点。
pub const Ending = enum { none, comma, stop };

pub const LineIn = struct {
    /// 这一句配音的实测时长（秒）。
    duration: f64,
    step: u32 = 1,
    /// 这一句之后的停顿（到下一句开口的总长），覆盖默认值，不加抖动。
    pause: ?f64 = null,
    /// 句长（读出来的字数）：越长停得越久。
    chars: u32 = 0,
    ending: Ending = .none,
    /// 引语（voice 为 quote）：前后各多停 pauses.quote。
    quote: bool = false,
    /// 句子文字的散列（textHash），算这一句之后停顿的固定抖动；null 时不抖。
    hash: ?u64 = null,
};

pub const SceneIn = struct {
    lines: []const LineIn,
    steps: u32 = 1,
    min_seconds: f64 = 0,
    /// 同一条稿件的画面写同一个 item；null 表示自成一条。
    item: ?[]const u8 = null,
    /// 这个画面是某一章（部分）的开头。
    chapter_start: bool = false,
    /// 画面开头到第一句开口的留白；null 用 pauses.lead。片头给片头动画与片头曲留 video.intro_lead（Z2），
    /// 转场画面给转场音效留 pauses.transition_lead。
    lead: ?f64 = null,
};

pub const LineOut = struct {
    scene: usize,
    index: usize,
    /// 全片里的起止（秒）。
    start: f64,
    end: f64,
};

pub const SceneOut = struct {
    start: f64,
    duration: f64,
    start_frame: u64,
    frames: u64,
    /// 第 k 步（下标 k-1）相对画面开头的起点（秒）。
    step_starts: []f64,
    /// 配音之外的静音区间（相对全片），成片检查用。
    lines_start: usize,
    lines_end: usize,
};

pub const Timeline = struct {
    fps: u32,
    scenes: []SceneOut,
    lines: []LineOut,
    total: f64,
    total_frames: u64,
};

/// 句末标点：去掉句尾的空白与右引号、右括号后看最后一个字。
pub fn endingOf(text: []const u8) Ending {
    var s = std.mem.trimEnd(u8, text, " \t\r\n");
    const closers = [_][]const u8{ "”", "’", "」", "』", "）", "》", "\"", "'", ")", "]", "】", "\u{3000}" };
    var changed = true;
    while (changed) {
        changed = false;
        for (closers) |c| if (std.mem.endsWith(u8, s, c)) {
            s = std.mem.trimEnd(u8, s[0 .. s.len - c.len], " \t");
            changed = true;
        };
    }
    const stops = [_][]const u8{ "。", "？", "！", "…", "?", "!", "．" };
    const commas = [_][]const u8{ "，", "、", "；", "：", "—", ",", ";", ":", "·" };
    for (stops) |c| if (std.mem.endsWith(u8, s, c)) return .stop;
    // 英文句号（数字里的小数点不会在句尾）。
    if (std.mem.endsWith(u8, s, ".")) return .stop;
    for (commas) |c| if (std.mem.endsWith(u8, s, c)) return .comma;
    return .none;
}

/// 句子文字的散列（停顿的固定抖动用）。
pub fn textHash(text: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(text);
}

/// 按散列算的固定抖动，落在 ±amp 之间；没有散列时为 0。
pub fn jitter(hash: ?u64, amp: f64) f64 {
    const h = hash orelse return 0;
    const u = @as(f64, @floatFromInt(h % 10007)) / 10006.0;
    return (u * 2 - 1) * amp;
}

/// 同一画面里这一句之后的停顿（不含引语的增量与抖动）：句号、问号一类占六成，句长占四成。
pub fn sentencePause(l: LineIn, p: config.Pauses) f64 {
    const punct: f64 = switch (l.ending) {
        .stop => 1.0,
        .none => 0.3,
        .comma => 0.0,
    };
    const len = std.math.clamp((@as(f64, @floatFromInt(l.chars)) - 8) / 24, 0, 1);
    return p.sentence_min + (p.sentence_max - p.sentence_min) * (0.6 * punct + 0.4 * len);
}

/// 两个画面之间的停顿：换一章用部分之间的停顿，同一条稿件用画面之间的停顿，其余用条间停顿；片尾之后留 tail。
fn gapAfter(scenes: []const SceneIn, i: usize, p: config.Pauses) f64 {
    if (i + 1 >= scenes.len) return p.tail;
    const next = scenes[i + 1];
    if (next.chapter_start) return p.part;
    const cur = scenes[i];
    if (cur.item != null and next.item != null and std.mem.eql(u8, cur.item.?, next.item.?)) return p.scene;
    return p.item;
}

fn leadOf(s: SceneIn, p: config.Pauses) f64 {
    if (s.lines.len == 0) return 0;
    return @max(0, s.lead orelse p.lead);
}

/// 步切换比开口略早一点，画面先到、声音后到。
const step_lead = 0.1;
/// 换画面时，上一句说完到切换点至少留这么久（停顿再短也不在话音刚落时就切）。
const min_tail = 0.2;

pub fn build(arena: Allocator, scenes: []const SceneIn, pauses: config.Pauses, fps: u32) !Timeline {
    var outs = try arena.alloc(SceneOut, scenes.len);
    var lines: std.ArrayList(LineOut) = .empty;
    var frame: u64 = 0;
    const fpsf: f64 = @floatFromInt(fps);
    for (scenes, 0..) |s, i| {
        const start: f64 = @as(f64, @floatFromInt(frame)) / fpsf;
        var t: f64 = leadOf(s, pauses);
        const first_line = lines.items.len;
        var step_starts = try arena.alloc(f64, @max(1, s.steps));
        @memset(step_starts, -1);
        step_starts[0] = 0;
        for (s.lines, 0..) |l, j| {
            const k = @min(@max(l.step, 1), s.steps) - 1;
            if (step_starts[k] < 0) step_starts[k] = @max(0, t - step_lead);
            try lines.append(arena, .{ .scene = i, .index = j, .start = start + t, .end = start + t + l.duration });
            t += l.duration;
            const trailing = j + 1 == s.lines.len;
            // 下一句（可能在下一个画面）。
            const next: ?LineIn = if (!trailing) s.lines[j + 1] else blk: {
                var n = i + 1;
                while (n < scenes.len) : (n += 1) if (scenes[n].lines.len > 0) break :blk scenes[n].lines[0];
                break :blk null;
            };
            var gap: f64 = undefined;
            if (l.pause) |x| {
                gap = x;
            } else {
                gap = if (trailing) gapAfter(scenes, i, pauses) else sentencePause(l, pauses);
                if (l.quote) gap += pauses.quote;
                if (next) |nl| if (nl.quote) {
                    gap += pauses.quote;
                };
                gap += jitter(l.hash, pauses.jitter);
            }
            if (trailing) {
                // 停顿是到下一句开口的总长，下一个画面开头的留白从里面扣。
                const next_lead = if (i + 1 < scenes.len) leadOf(scenes[i + 1], pauses) else 0;
                const floor: f64 = if (l.pause != null) 0 else min_tail;
                gap = @max(floor, gap - next_lead);
            }
            t += @max(0, gap);
        }
        // 没有句子切进去的步（不应出现，校验已拦）按均分补上。
        for (step_starts, 0..) |*ss, k| {
            if (ss.* < 0) ss.* = if (k > 0) step_starts[k - 1] else 0;
        }
        const natural = t;
        const want = @max(natural, s.min_seconds);
        const frames: u64 = @max(1, @as(u64, @intFromFloat(@ceil(want * fpsf - 1e-6))));
        outs[i] = .{
            .start = start,
            .duration = @as(f64, @floatFromInt(frames)) / fpsf,
            .start_frame = frame,
            .frames = frames,
            .step_starts = step_starts,
            .lines_start = first_line,
            .lines_end = lines.items.len,
        };
        frame += frames;
    }
    return .{
        .fps = fps,
        .scenes = outs,
        .lines = lines.items,
        .total = @as(f64, @floatFromInt(frame)) / fpsf,
        .total_frames = frame,
    };
}

/// 配音之外、超过 `min` 秒的静音区间（全片时间），成片检查用来区分“停顿”与“意外静音”。
pub fn silences(arena: Allocator, tl: Timeline, min: f64) ![]const [2]f64 {
    var out: std.ArrayList([2]f64) = .empty;
    var cursor: f64 = 0;
    for (tl.lines) |l| {
        if (l.start - cursor >= min) try out.append(arena, .{ cursor, l.start });
        cursor = @max(cursor, l.end);
    }
    if (tl.total - cursor >= min) try out.append(arena, .{ cursor, tl.total });
    return out.items;
}

// ───────────────────────────── 时长调整（T4、A10） ─────────────────────────────

pub const FitIn = struct {
    seconds: f64,
    priority: u32 = 0,
    reserve: bool = false,
};

pub const Fit = struct {
    keep: []bool,
    total: f64,
    /// 调整后仍不在范围内。
    within: bool,
    dropped: usize,
    added: usize,
};

/// 时长超出时按优先级删画面（数字大的先删，同级从后往前；优先级 0 不删），
/// 时长不够时按优先级补候补画面（数字小的先补，同级从前往后）。纯函数。
pub fn fit(arena: Allocator, items: []const FitIn, min: f64, max: f64) !Fit {
    var keep = try arena.alloc(bool, items.len);
    var total: f64 = 0;
    for (items, 0..) |it, i| {
        keep[i] = !it.reserve;
        if (keep[i]) total += it.seconds;
    }
    var dropped: usize = 0;
    var added: usize = 0;
    if (total > max) {
        while (total > max) {
            var best: ?usize = null;
            for (items, 0..) |it, i| {
                if (!keep[i] or it.priority == 0) continue;
                if (best == null or it.priority >= items[best.?].priority) best = i;
            }
            const b = best orelse break;
            keep[b] = false;
            total -= items[b].seconds;
            dropped += 1;
        }
    } else if (total < min) {
        while (total < min) {
            var best: ?usize = null;
            for (items, 0..) |it, i| {
                if (keep[i] or !it.reserve) continue;
                if (total + it.seconds > max) continue;
                if (best == null or it.priority < items[best.?].priority) best = i;
            }
            const b = best orelse break;
            keep[b] = true;
            total += items[b].seconds;
            added += 1;
        }
    }
    return .{ .keep = keep, .total = total, .within = total >= min - 1e-9 and total <= max + 1e-9, .dropped = dropped, .added = added };
}

// ───────────────────────────── 测试 ─────────────────────────────

const P: config.Pauses = .{};

test "画面时长 = 留白 + 各句时长 + 停顿，按帧取整，不少于最短时长" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{
        .{ .lines = &.{ .{ .duration = 2.0, .ending = .stop, .chars = 32 }, .{ .duration = 1.5, .step = 2 } }, .steps = 2 },
        .{ .lines = &.{.{ .duration = 1.0 }}, .min_seconds = 4, .chapter_start = true },
    };
    const tl = try build(arena, &scenes, P, 25);
    // 第一个画面：0.15 + 2.0 + 0.5（长句、句号）+ 1.5 + (1.75 - 0.15)（章节之间，扣掉下一个画面的留白）= 5.75，取整到帧是 5.76
    try std.testing.expectApproxEqAbs(@as(f64, 5.76), tl.scenes[0].duration, 1e-9);
    try std.testing.expectEqual(@as(u64, 144), tl.scenes[0].frames);
    try std.testing.expectApproxEqAbs(@as(f64, 0.15 + 2.0 + 0.5 - 0.1), tl.scenes[0].step_starts[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), tl.scenes[1].duration, 1e-9);
    try std.testing.expectApproxEqAbs(tl.scenes[0].duration, tl.scenes[1].start, 1e-9);
    try std.testing.expectApproxEqAbs(tl.scenes[0].duration + 0.15, tl.lines[2].start, 1e-9);
    // 章节之间：上一句说完到下一句开口约 1.75 秒（按帧取整最多多一帧）。
    try std.testing.expectApproxEqAbs(@as(f64, 1.75), tl.lines[2].start - tl.lines[1].end, 0.041);
    try std.testing.expectApproxEqAbs(@as(f64, 9.76), tl.total, 1e-9);
}

test "句间停顿随句末标点与句长变，抖动固定且在范围内" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.35), sentencePause(.{ .duration = 1, .ending = .comma, .chars = 4 }, P), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), sentencePause(.{ .duration = 1, .ending = .stop, .chars = 40 }, P), 1e-9);
    const mid = sentencePause(.{ .duration = 1, .ending = .none, .chars = 20 }, P);
    try std.testing.expect(mid > 0.35 and mid < 0.5);
    // 句号比逗号停得久，长句比短句停得久。
    try std.testing.expect(sentencePause(.{ .duration = 1, .ending = .stop, .chars = 10 }, P) > sentencePause(.{ .duration = 1, .ending = .comma, .chars = 10 }, P));
    try std.testing.expect(sentencePause(.{ .duration = 1, .ending = .stop, .chars = 30 }, P) > sentencePause(.{ .duration = 1, .ending = .stop, .chars = 10 }, P));
    var seen_neg = false;
    var seen_pos = false;
    for ([_][]const u8{ "一", "二", "三", "四", "五", "六", "七", "八" }) |t| {
        const j = jitter(textHash(t), 0.05);
        try std.testing.expect(@abs(j) <= 0.05 + 1e-12);
        try std.testing.expectEqual(j, jitter(textHash(t), 0.05));
        if (j < 0) seen_neg = true;
        if (j > 0) seen_pos = true;
    }
    try std.testing.expect(seen_neg and seen_pos);
    try std.testing.expectEqual(@as(f64, 0), jitter(null, 0.05));
}

test "句末标点" {
    try std.testing.expectEqual(Ending.stop, endingOf("你好。"));
    try std.testing.expectEqual(Ending.stop, endingOf("他说：“明天见。”"));
    try std.testing.expectEqual(Ending.stop, endingOf("真的吗？ "));
    try std.testing.expectEqual(Ending.stop, endingOf("Hello."));
    try std.testing.expectEqual(Ending.comma, endingOf("首先，"));
    try std.testing.expectEqual(Ending.comma, endingOf("原因有三："));
    try std.testing.expectEqual(Ending.none, endingOf("第一"));
    try std.testing.expectEqual(Ending.none, endingOf("增长3.5"));
}

test "画面之间：同一条稿件 0.8 秒、不同条目 1.0 秒，引语前后各加 0.2 秒，分镜的 pause 优先" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{
        .{ .lines = &.{.{ .duration = 1.0 }}, .item = "X" },
        .{ .lines = &.{.{ .duration = 1.0 }}, .item = "X" },
        .{ .lines = &.{.{ .duration = 1.0, .quote = true }}, .item = "Y" },
        .{ .lines = &.{ .{ .duration = 1.0, .ending = .comma }, .{ .duration = 1.0, .quote = true }, .{ .duration = 1.0, .pause = 0.3 } }, .item = "Z" },
        .{ .lines = &.{.{ .duration = 1.0 }} },
    };
    const tl = try build(arena, &scenes, P, 25);
    const gap = struct {
        fn f(t: Timeline, i: usize) f64 {
            return t.lines[i + 1].start - t.lines[i].end;
        }
    }.f;
    const frame = 0.041;
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), gap(tl, 0), frame);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 + 0.2), gap(tl, 1), frame); // 下一句是引语
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 + 0.2), gap(tl, 2), frame); // 这一句是引语
    try std.testing.expectApproxEqAbs(@as(f64, 0.35 + 0.2), gap(tl, 3), 1e-9); // 同一画面，逗号、短句，下一句是引语
    try std.testing.expectApproxEqAbs(sentencePause(.{ .duration = 1 }, P) + 0.2, gap(tl, 4), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), gap(tl, 5), frame); // 分镜写的 pause
}

test "片头留白（Z2）与转场留白；有意的静音从 0 秒开始" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{
        .{ .lines = &.{ .{ .duration = 2.0 }, .{ .duration = 1.0, .step = 2 } }, .steps = 2, .lead = 3.5, .min_seconds = 6 },
        .{ .lines = &.{.{ .duration = 1.0 }}, .lead = 0.7, .chapter_start = true },
        .{ .lines = &.{.{ .duration = 1.0 }} },
    };
    const tl = try build(arena, &scenes, P, 25);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), tl.lines[0].start, 1e-9);
    try std.testing.expectEqual(@as(f64, 0), tl.scenes[0].step_starts[0]);
    try std.testing.expect(tl.scenes[0].step_starts[1] > 3.5 + 2.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), tl.lines[2].start - tl.scenes[1].start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.75), tl.lines[2].start - tl.lines[1].end, 0.041);
    const s = try silences(arena, tl, 2.5);
    try std.testing.expect(s.len >= 1);
    try std.testing.expectEqual(@as(f64, 0), s[0][0]);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), s[0][1], 1e-9);
}

test "同样的输入，同样的结果" {
    var a1 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a1.deinit();
    const scenes = [_]SceneIn{.{ .lines = &.{ .{ .duration = 1.234 }, .{ .duration = 0.777 } } }};
    const x = try build(a1.allocator(), &scenes, P, 25);
    const y = try build(a1.allocator(), &scenes, P, 25);
    try std.testing.expectEqual(x.total_frames, y.total_frames);
    try std.testing.expectEqual(x.lines[1].start, y.lines[1].start);
}

test "超时从优先级高的删起，不够时补候补" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = [_]FitIn{
        .{ .seconds = 10 },
        .{ .seconds = 5, .priority = 2 },
        .{ .seconds = 5, .priority = 2 },
        .{ .seconds = 5, .priority = 1 },
        .{ .seconds = 4, .reserve = true, .priority = 1 },
    };
    const f = try fit(arena, &items, 18, 21);
    try std.testing.expect(f.within);
    try std.testing.expect(!f.keep[2]); // 同级从后往前删
    try std.testing.expect(f.keep[1]);
    try std.testing.expectEqual(@as(usize, 1), f.dropped);

    const g = try fit(arena, &items, 28, 30);
    try std.testing.expect(g.keep[4]);
    try std.testing.expectEqual(@as(usize, 1), g.added);
}

test "静音区间" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{.{ .lines = &.{.{ .duration = 1.0 }}, .min_seconds = 6 }};
    const tl = try build(arena, &scenes, P, 25);
    const s = try silences(arena, tl, 2.5);
    try std.testing.expectEqual(@as(usize, 1), s.len);
    try std.testing.expectApproxEqAbs(@as(f64, 1.15), s[0][0], 1e-9);
}
