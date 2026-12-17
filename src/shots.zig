//! 运镜与转场的安排（第二版 Y1、Y4、Y5、P4）：按保留下来的画面顺序，给每个画面定运镜与进入它的转场。
//! 纯函数，可单独测试。
//!
//! - 转场（Y1）：分镜写了 transition 就照写的；不写时按前后两个画面的模板：照片接照片硬切（新闻习惯），
//!   进入章节卡、段落转场（以及画成段落转场的、没有文字的主持卡）用品牌红条擦过，进入片尾叠化，
//!   文字卡之间推移，照片与文字卡之间叠化。转场画进后一个画面的开头，不改变时长与声音。
//! - 运镜（Y4）：照片画面不写 motion 时，在推、横移、拉、反向横移之间轮换，不会连续三个画面用同一种；
//!   幅度不超过每 10 秒 8%。推拉以图像的显著区域为中心（合成时估计）。
//! - 环境运动（Y5）：文字卡的底图层极慢地漂移，10 秒内不超过 1.5%。
//! - 用图（P4）：同一张图第二次出现时放大到 1.45 倍、按主体换一个取景（与第一次的重叠不超过一半）。

const std = @import("std");
const catalog = @import("catalog.zig");
const compose = @import("compose.zig");
const storyboard = @import("storyboard.zig");
const Allocator = std.mem.Allocator;

pub const In = struct {
    template: []const u8,
    motion: catalog.Motion = .none,
    motion_given: bool = false,
    transition: ?storyboard.Transition = null,
    duration: f64,
    /// 画面的主图（素材文件），用于判断第二次使用。
    image: ?[]const u8 = null,
    /// 主持卡有没有文字（没有文字的画成段落转场）。
    has_text: bool = true,
    /// 主图是竖幅（模板改用左图右文，不做大幅运镜）。
    portrait: bool = false,
};

pub const Out = struct {
    shot: compose.Shot,
    transition: compose.Transition,
};

/// 每 10 秒的最大幅度。
pub const max_motion_per_10s = 0.08;
pub const max_drift_per_10s = 0.015;
/// 第二次用同一张图时的放大倍数：取景面积不到一半（1/1.45² ≈ 0.48）。
pub const reuse_zoom = 1.45;

/// 照片画面：底图层是照片，硬切相接。
pub fn isPhoto(template: []const u8) bool {
    return eq(template, "story") or eq(template, "front-page");
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// 进入画面时像段落转场（Z4、Z6）：章节卡、段落转场、没有文字的主持卡。
fn isSegmentLike(x: In) bool {
    return eq(x.template, "chapter") or eq(x.template, "segment") or (eq(x.template, "anchor") and !x.has_text);
}

pub fn defaultSeconds(k: compose.TransitionKind) f64 {
    return switch (k) {
        .cut => 0,
        .push => 0.4,
        .wipe => 0.5,
        .dissolve => 0.5,
    };
}

/// 进入 next 的转场。
pub fn transitionFor(prev: ?In, next: In) compose.Transition {
    const p = prev orelse return .{};
    const kind: compose.TransitionKind = if (next.transition) |t|
        std.meta.stringToEnum(compose.TransitionKind, @tagName(t)).?
    else if (isSegmentLike(next))
        .wipe
    else if (eq(next.template, "outro"))
        .dissolve
    else if (isPhoto(p.template) and isPhoto(next.template))
        .cut
    else if (!isPhoto(p.template) and !isPhoto(next.template))
        .push
    else
        .dissolve;
    var secs = defaultSeconds(kind);
    if (kind == .dissolve and eq(next.template, "outro")) secs = 0.6;
    // 太短的画面不做转场（转场最多占画面的三分之一）。
    if (secs > next.duration / 3) return .{};
    return .{ .kind = kind, .seconds = secs };
}

const rotation = [_]compose.Shot.Kind{ .@"push-in", .@"pan-left", .@"pull-out", .@"pan-right" };

fn kindOf(m: catalog.Motion) compose.Shot.Kind {
    return switch (m) {
        .none => .still,
        .@"push-in" => .@"push-in",
        .@"pull-out" => .@"pull-out",
        .@"pan-left" => .@"pan-left",
        .@"pan-right" => .@"pan-right",
    };
}

/// 运镜的幅度：按时长限制在每 10 秒 max 以内，最多 cap。
fn amountFor(kind: compose.Shot.Kind, duration: f64, cap: f64) f64 {
    const per: f64 = switch (kind) {
        .drift => max_drift_per_10s,
        else => max_motion_per_10s,
    };
    const limit = per * duration / 10;
    return @max(0, @min(cap, limit));
}

pub fn plan(arena: Allocator, ins: []const In, zoom_cap: f64) ![]Out {
    const out = try arena.alloc(Out, ins.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var auto_count: usize = 0;
    for (ins, 0..) |x, i| {
        var shot: compose.Shot = .{};
        if (x.motion_given) {
            shot.kind = kindOf(x.motion);
            shot.auto_focus = isPhoto(x.template);
        } else if (eq(x.template, "front-page")) {
            shot.kind = .@"push-in";
            shot.auto_focus = true;
        } else if (isPhoto(x.template) and !x.portrait) {
            shot.kind = rotation[auto_count % rotation.len];
            auto_count += 1;
            shot.auto_focus = true;
        } else {
            shot.kind = .drift;
        }
        shot.amount = switch (shot.kind) {
            .still => 0,
            .drift => amountFor(.drift, x.duration, 0.03),
            .@"pan-left", .@"pan-right" => amountFor(shot.kind, x.duration, 0.06),
            else => amountFor(shot.kind, x.duration, @max(0, zoom_cap - 1)),
        };
        if (x.image) |img| {
            if (isPhoto(x.template)) {
                const gop = try seen.getOrPut(arena, img);
                if (gop.found_existing) {
                    // 第二次用：放大换取景（P4）。
                    shot.zoom = reuse_zoom;
                    shot.auto_focus = true;
                    if (shot.kind == .drift) shot.kind = .@"push-in";
                }
            }
        }
        out[i] = .{ .shot = shot, .transition = transitionFor(if (i > 0) ins[i - 1] else null, x) };
    }
    return out;
}

/// 只按分镜与（估计的）时间线定转场的名字（validate 的节奏指标用；不看图片尺寸）。
pub fn transitionNames(arena: Allocator, scenes: []const storyboard.Scene, durations: []const f64, keep: []const bool) ![]const []const u8 {
    var ins: std.ArrayList(In) = .empty;
    var k: usize = 0;
    for (scenes, keep) |s, kept| {
        if (!kept) continue;
        if (k >= durations.len) break;
        const o = if (s.data == .object) s.data.object else null;
        const text = if (o) |x| (if (x.get("text")) |v| (if (v == .string) v.string else "") else "") else "";
        try ins.append(arena, .{
            .template = s.template.name,
            .motion = s.motion,
            .motion_given = s.motion_given,
            .transition = s.transition,
            .duration = durations[k],
            .has_text = text.len > 0 or (o != null and o.?.get("follow") != null),
        });
        k += 1;
    }
    const out = try plan(arena, ins.items, 1.08);
    const names = try arena.alloc([]const u8, out.len);
    for (out, names) |x, *n| n.* = @tagName(x.transition.kind);
    return names;
}

test "转场的默认值" {
    const story: In = .{ .template = "story", .duration = 6 };
    const figures: In = .{ .template = "figures", .duration = 8 };
    const chapter: In = .{ .template = "chapter", .duration = 5 };
    const empty_anchor: In = .{ .template = "anchor", .duration = 4, .has_text = false };
    try std.testing.expectEqual(compose.TransitionKind.cut, transitionFor(null, story).kind);
    try std.testing.expectEqual(compose.TransitionKind.cut, transitionFor(story, story).kind);
    try std.testing.expectEqual(compose.TransitionKind.push, transitionFor(figures, figures).kind);
    try std.testing.expectEqual(compose.TransitionKind.dissolve, transitionFor(story, figures).kind);
    try std.testing.expectEqual(compose.TransitionKind.wipe, transitionFor(figures, chapter).kind);
    try std.testing.expectEqual(compose.TransitionKind.wipe, transitionFor(story, empty_anchor).kind);
    // 分镜写了的照写。
    var given = story;
    given.transition = .dissolve;
    try std.testing.expectEqual(compose.TransitionKind.dissolve, transitionFor(story, given).kind);
    // 太短的画面不做转场。
    try std.testing.expectEqual(compose.TransitionKind.cut, transitionFor(figures, .{ .template = "figures", .duration = 0.9 }).kind);
}

test "运镜轮换、幅度上限、第二次用图" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ins = [_]In{
        .{ .template = "story", .duration = 5, .image = "a.jpg" },
        .{ .template = "story", .duration = 20, .image = "b.jpg" },
        .{ .template = "figures", .duration = 10 },
        .{ .template = "story", .duration = 5, .image = "c.jpg" },
        .{ .template = "story", .duration = 5, .image = "a.jpg" },
        .{ .template = "story", .duration = 5, .motion = .@"pan-left", .motion_given = true },
    };
    const out = try plan(a, &ins, 1.08);
    // 不会连续三个画面用同一种。
    for (2..out.len) |i| {
        const k = out[i].shot.kind;
        try std.testing.expect(!(k == out[i - 1].shot.kind and k == out[i - 2].shot.kind));
    }
    // 5 秒最多推 4%；20 秒受 zoom 上限 8% 限制。
    try std.testing.expectApproxEqAbs(@as(f64, 0.04), out[0].shot.amount, 1e-9);
    try std.testing.expect(out[1].shot.amount <= 0.08 + 1e-9);
    // 文字卡漂移：10 秒 1.5%。
    try std.testing.expectEqual(compose.Shot.Kind.drift, out[2].shot.kind);
    try std.testing.expectApproxEqAbs(@as(f64, 0.015), out[2].shot.amount, 1e-9);
    // a.jpg 第二次：放大换取景。
    try std.testing.expectEqual(@as(f64, 1), out[0].shot.zoom);
    try std.testing.expectEqual(reuse_zoom, out[4].shot.zoom);
    // 写了 motion 的照写。
    try std.testing.expectEqual(compose.Shot.Kind.@"pan-left", out[5].shot.kind);
}
