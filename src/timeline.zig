//! 时间线（T1～T4）：由配音的实测时长排出每个画面、每一句、每一步的起止。纯函数，可单独测试。

const std = @import("std");
const config = @import("config.zig");
const Allocator = std.mem.Allocator;

pub const LineIn = struct {
    /// 这一句配音的实测时长（秒）。
    duration: f64,
    step: u32 = 1,
    /// 这一句之后的停顿，覆盖默认值。
    pause: ?f64 = null,
};

pub const SceneIn = struct {
    lines: []const LineIn,
    steps: u32 = 1,
    min_seconds: f64 = 0,
    /// 同一条稿件的画面写同一个 item；null 表示自成一条。
    item: ?[]const u8 = null,
    /// 这个画面是某一章（部分）的开头。
    chapter_start: bool = false,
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

/// 两个画面之间的停顿：同一条稿件用句间停顿，换一章用部分之间的停顿，其余用条间停顿。
fn gapAfter(scenes: []const SceneIn, i: usize, p: config.Pauses) f64 {
    if (i + 1 >= scenes.len) return p.item;
    const next = scenes[i + 1];
    if (next.chapter_start) return p.part;
    const cur = scenes[i];
    if (cur.item != null and next.item != null and std.mem.eql(u8, cur.item.?, next.item.?)) return p.sentence;
    return p.item;
}

/// 步切换比开口略早一点，画面先到、声音后到。
const step_lead = 0.1;

pub fn build(arena: Allocator, scenes: []const SceneIn, pauses: config.Pauses, fps: u32) !Timeline {
    var outs = try arena.alloc(SceneOut, scenes.len);
    var lines: std.ArrayList(LineOut) = .empty;
    var frame: u64 = 0;
    const fpsf: f64 = @floatFromInt(fps);
    for (scenes, 0..) |s, i| {
        const start: f64 = @as(f64, @floatFromInt(frame)) / fpsf;
        var t: f64 = if (s.lines.len > 0) pauses.lead else 0;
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
            t += l.pause orelse if (trailing) gapAfter(scenes, i, pauses) else pauses.sentence;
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

test "画面时长 = 各句时长 + 停顿，按帧取整，不少于最短时长" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{
        .{ .lines = &.{ .{ .duration = 2.0 }, .{ .duration = 1.5, .step = 2 } }, .steps = 2 },
        .{ .lines = &.{.{ .duration = 1.0 }}, .min_seconds = 4, .chapter_start = true },
    };
    const tl = try build(arena, &scenes, P, 25);
    // 第一个画面：0.15 + 2.0 + 0.25 + 1.5 + 1.2（下一个画面开新章）= 5.1，取整到帧是 5.12
    try std.testing.expectApproxEqAbs(@as(f64, 5.12), tl.scenes[0].duration, 1e-9);
    try std.testing.expectEqual(@as(u64, 128), tl.scenes[0].frames);
    try std.testing.expectApproxEqAbs(@as(f64, 0.15 + 2.0 + 0.25 - 0.1), tl.scenes[0].step_starts[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), tl.scenes[1].duration, 1e-9);
    try std.testing.expectApproxEqAbs(tl.scenes[0].duration, tl.scenes[1].start, 1e-9);
    try std.testing.expectApproxEqAbs(tl.scenes[0].duration + 0.15, tl.lines[2].start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 9.12), tl.total, 1e-9);
}

test "同一条稿件的画面之间用句间停顿" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenes = [_]SceneIn{
        .{ .lines = &.{.{ .duration = 1.0 }}, .item = "A05" },
        .{ .lines = &.{.{ .duration = 1.0 }}, .item = "A05" },
        .{ .lines = &.{.{ .duration = 1.0 }}, .item = "A06" },
    };
    const tl = try build(arena, &scenes, P, 25);
    try std.testing.expectApproxEqAbs(@as(f64, 1.4), tl.scenes[0].duration, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.96), tl.scenes[1].duration, 1e-9); // 1.95 取整到帧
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
