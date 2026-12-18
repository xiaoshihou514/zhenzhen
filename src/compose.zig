//! 合成画面（V5、C1；第二版 Y1、Y2、Y4、Y5、Z1）：底图层按镜头逐帧取样（双线性，亚像素平滑，避开
//! zoompan 的抖动），叠上固定的文字层、逐个入场的元素与烧进画面的字幕；转场画进后一段的开头。
//! 逐帧写给 ffmpeg 编码。每个画面编一段，几段并行；各段参数一致，拼接时不重新编码。

const std = @import("std");
const config = @import("config.zig");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Image = struct {
    w: u32,
    h: u32,
    /// RGBA，非预乘。
    px: []u8,
};

/// 用 ffmpeg 把 PNG/JPEG 解成 RGBA；尺寸不对时顺便缩放到指定尺寸。
pub fn loadImage(arena: Allocator, io: Io, ffmpeg: []const u8, path: []const u8, w: u32, h: u32) !Image {
    const vf = try std.fmt.allocPrint(arena, "scale={d}:{d}:flags=lanczos", .{ w, h });
    const r = sys.run(arena, io, &.{ ffmpeg, "-nostdin", "-loglevel", "error", "-i", path, "-vf", vf, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgba", "-" }, .{ .timeout_s = 120, .stdout_limit = 128 << 20 });
    if (!r.ok) {
        sys.warn("合成", "解不开图片 {s}：{s}", .{ path, r.describe(arena) });
        return error.DecodeFailed;
    }
    if (r.stdout.len != @as(usize, w) * h * 4) return error.DecodeFailed;
    return .{ .w = w, .h = h, .px = r.stdout };
}

pub const Encoder = enum {
    libx264,
    h264_vaapi,
    h264_nvenc,
};

pub const EncodeSettings = struct {
    encoder: Encoder,
    crf: u32,
    fps: u32,
    draft: bool,
    vaapi_device: []const u8,
    threads: u32,
};

/// 编码参数。各段参数必须一致，拼接时才能不重新编码。
pub fn encoderArgs(arena: Allocator, s: EncodeSettings, list: *std.ArrayList([]const u8)) !void {
    const gop = try std.fmt.allocPrint(arena, "{d}", .{s.fps * 2});
    const q = try std.fmt.allocPrint(arena, "{d}", .{s.crf});
    const color = [_][]const u8{ "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv" };
    switch (s.encoder) {
        .libx264 => {
            try list.appendSlice(arena, &.{ "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p", "-c:v", "libx264", "-preset", if (s.draft) "ultrafast" else "veryfast", "-crf", q, "-profile:v", "high", "-level:v", "4.1", "-g", gop, "-sc_threshold", "0", "-threads", try std.fmt.allocPrint(arena, "{d}", .{s.threads}) });
        },
        .h264_vaapi => {
            try list.appendSlice(arena, &.{ "-vaapi_device", s.vaapi_device, "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=nv12,hwupload", "-c:v", "h264_vaapi", "-qp", q, "-profile:v", "high", "-g", gop, "-bf", "0" });
        },
        .h264_nvenc => {
            try list.appendSlice(arena, &.{ "-vf", "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p", "-c:v", "h264_nvenc", "-preset", "p5", "-rc", "vbr", "-cq", q, "-b:v", "0", "-profile:v", "high", "-g", gop, "-bf", "0" });
        },
    }
    try list.appendSlice(arena, &color);
}

/// 依次试 h264_nvenc、h264_vaapi、libx264，用第一个能编出一小段的（C1）。
pub fn pickEncoder(arena: Allocator, io: Io, cfg: *const config.Config, draft: bool) Encoder {
    if (!std.mem.eql(u8, cfg.video.encoder, "auto")) {
        return std.meta.stringToEnum(Encoder, cfg.video.encoder) orelse .libx264;
    }
    if (draft) return .libx264;
    for ([_]Encoder{ .h264_nvenc, .h264_vaapi }) |e| {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(arena, &.{ cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=gray:s=320x240:r=25:d=0.4" }) catch continue;
        if (e == .h264_vaapi) {
            // -vaapi_device 必须在输入之前。
            argv.items.len = 3;
            argv.appendSlice(arena, &.{ "-vaapi_device", cfg.video.vaapi_device, "-f", "lavfi", "-i", "color=c=gray:s=320x240:r=25:d=0.4", "-vf", "format=nv12,hwupload", "-c:v", "h264_vaapi" }) catch continue;
        } else {
            argv.appendSlice(arena, &.{ "-c:v", "h264_nvenc" }) catch continue;
        }
        argv.appendSlice(arena, &.{ "-f", "null", "-" }) catch continue;
        const r = sys.run(arena, io, argv.items, .{ .timeout_s = 30 });
        if (r.ok) return e;
    }
    return .libx264;
}

// ───────────────────────────── 镜头 ─────────────────────────────

/// 镜头：放大倍数与取景中心（按底图的比例，0～1）。
pub const Cam = struct {
    z: f64 = 1,
    cx: f64 = 0.5,
    cy: f64 = 0.5,

    pub fn lerp(a: Cam, b: Cam, t: f64) Cam {
        return .{ .z = a.z + (b.z - a.z) * t, .cx = a.cx + (b.cx - a.cx) * t, .cy = a.cy + (b.cy - a.cy) * t };
    }

    pub fn eql(a: Cam, b: Cam) bool {
        return @abs(a.z - b.z) < 1e-9 and @abs(a.cx - b.cx) < 1e-9 and @abs(a.cy - b.cy) < 1e-9;
    }
};

/// 运镜（Y4、Y5、P4、B10）。起止镜头由 camFor 按种类、幅度与主体位置算出。
pub const Shot = struct {
    kind: Kind = .still,
    /// 推拉：放大倍数的变化；横移：取景中心移动的距离（按画面宽度）；漂移：放大倍数的变化。
    amount: f64 = 0,
    /// 起始的放大倍数（第二次用同一张图时放大换一个取景，P4）。
    zoom: f64 = 1,
    /// 主体位置；null 时按图像的显著区域估计（只对推拉与放大取景有用）。
    focus: ?[2]f64 = null,
    /// 是否估计主体位置。文字卡不估计。
    auto_focus: bool = false,

    pub const Kind = enum { still, @"push-in", @"pull-out", @"pan-left", @"pan-right", drift };
};

fn ease(u: f64) f64 {
    // 两头缓、中间匀的余弦曲线。
    return 0.5 - 0.5 * @cos(std.math.pi * std.math.clamp(u, 0, 1));
}

fn easeOut(u: f64) f64 {
    const v = 1 - std.math.clamp(u, 0, 1);
    return 1 - v * v * v;
}

/// 冲过头一点再回来（落下的元素轻轻一弹）：0 → 约 1.1 → 1。
fn easeOutBack(u: f64) f64 {
    const c1 = 1.70158;
    const c3 = c1 + 1;
    const v = std.math.clamp(u, 0, 1) - 1;
    return 1 + c3 * v * v * v + c1 * v * v;
}

/// 起止镜头。focus 是主体位置（0～1）；推拉朝主体收拢一半，横移的终点靠近主体。
pub fn camFor(s: Shot, focus: [2]f64) [2]Cam {
    const z0 = @max(1.0, s.zoom);
    const toward = struct {
        fn f(z: f64, c: f64) f64 {
            // 取景中心朝主体移动一半，但不越出底图（放大倍数 z 时中心只能在 [1/2z, 1-1/2z]）。
            const lo = 0.5 / z;
            return std.math.clamp(0.5 + (c - 0.5) * 0.5, lo, 1 - lo);
        }
    }.f;
    switch (s.kind) {
        .still => {
            const c: Cam = .{ .z = z0, .cx = toward(z0, focus[0]), .cy = toward(z0, focus[1]) };
            return .{ c, c };
        },
        .drift => {
            // 极慢的漂移：轻微放大，中心略向右上移（Y5）。
            const a: Cam = .{ .z = z0, .cx = 0.5, .cy = 0.5 };
            const z1 = z0 + s.amount;
            return .{ a, .{ .z = z1, .cx = 0.5 + s.amount * 0.6, .cy = 0.5 - s.amount * 0.3 } };
        },
        .@"push-in", .@"pull-out" => {
            const z1 = z0 + s.amount;
            const near: Cam = .{ .z = z1, .cx = toward(z1, focus[0]), .cy = toward(z1, focus[1]) };
            const far: Cam = .{ .z = z0, .cx = toward(z0, focus[0]), .cy = toward(z0, focus[1]) };
            return if (s.kind == .@"push-in") .{ far, near } else .{ near, far };
        },
        .@"pan-left", .@"pan-right" => {
            // 横移要有余量：放大到中心能移动 amount 的程度。
            const half = s.amount / 2;
            const z = @max(z0, 1.0 / (1.0 - s.amount - 0.004));
            const cy = toward(z, focus[1]);
            const a: Cam = .{ .z = z, .cx = 0.5 + half, .cy = cy };
            const b: Cam = .{ .z = z, .cx = 0.5 - half, .cy = cy };
            return if (s.kind == .@"pan-left") .{ a, b } else .{ b, a };
        },
    }
}

/// 估计主体位置：缩到小图，按亮度梯度的能量取加权中心，再往画面中心收一些。没有明显主体时是中心。
pub fn focusOf(img: Image) [2]f64 {
    const gw: usize = 64;
    const gh: usize = 36;
    var g: [gh][gw]f32 = undefined;
    const sx = @as(f64, @floatFromInt(img.w)) / @as(f64, @floatFromInt(gw));
    const sy = @as(f64, @floatFromInt(img.h)) / @as(f64, @floatFromInt(gh));
    for (0..gh) |y| {
        for (0..gw) |x| {
            const px: usize = @min(img.w - 1, @as(u32, @intFromFloat((@as(f64, @floatFromInt(x)) + 0.5) * sx)));
            const py: usize = @min(img.h - 1, @as(u32, @intFromFloat((@as(f64, @floatFromInt(y)) + 0.5) * sy)));
            const i = (py * img.w + px) * 4;
            g[y][x] = 0.299 * @as(f32, @floatFromInt(img.px[i])) + 0.587 * @as(f32, @floatFromInt(img.px[i + 1])) + 0.114 * @as(f32, @floatFromInt(img.px[i + 2]));
        }
    }
    var sum: f64 = 0;
    var mx: f64 = 0;
    var my: f64 = 0;
    for (1..gh - 1) |y| {
        for (1..gw - 1) |x| {
            const e: f64 = @abs(g[y][x + 1] - g[y][x - 1]) + @abs(g[y + 1][x] - g[y - 1][x]);
            const w = e * e;
            sum += w;
            mx += w * (@as(f64, @floatFromInt(x)) + 0.5) / @as(f64, @floatFromInt(gw));
            my += w * (@as(f64, @floatFromInt(y)) + 0.5) / @as(f64, @floatFromInt(gh));
        }
    }
    if (sum <= 1e-6) return .{ 0.5, 0.5 };
    return .{ 0.5 + (mx / sum - 0.5) * 0.7, 0.5 + (my / sum - 0.5) * 0.7 };
}

// ───────────────────────────── 画面描述 ─────────────────────────────

/// 入场动画。rise、drop 是纸模沙盘风格（docs/三维风格/）用的：rise 自下而上露出（柱子长出来），
/// drop 从上方落下、轻轻一弹（卡片、图钉）。
pub const Anim = enum { up, fade, wipe, scale, rise, drop, none };
pub const Exit = enum { fade, none };

/// 单独入场的元素（Y2，见 templates/video/lib/elements.typ）。
pub const Element = struct {
    key: []const u8,
    /// 只显示这个元素（与固定层）的那一页。
    page: []const u8,
    /// page 是按第几步（下标）排的：减去那一步的固定层，剩下的就是元素本身。
    page_step: usize,
    /// 每一步有没有它（长度等于步数）。
    present: []const bool,
    anim: Anim = .up,
    delay: f64 = 0,
    /// 按时间入场、退场（相对画面开头，秒），不看步。
    at: ?f64 = null,
    until: ?f64 = null,
    exit: Exit = .fade,
};

pub const Scene = struct {
    bases: []const []const u8,
    base_width: u32,
    base_height: u32,
    /// 固定层：每步一页（没有包进元素的文字，例如报头）。
    fixed: []const []const u8,
    elements: []const Element = &.{},
    /// 第 k 步相对画面开头的起点（秒）。
    step_starts: []const f64,
    frames: u64,
    shot: Shot = .{},
};

pub const TransitionKind = enum { cut, dissolve, wipe, push };

pub const Transition = struct {
    kind: TransitionKind = .cut,
    seconds: f64 = 0,
};

/// 烧进画面的一条字幕（Z1）：相对画面开头的起止，与只画了这条字幕的整页透明图。
pub const Cue = struct { start: f64, end: f64, page: []const u8 };

/// 动效的时长与颜色。
pub const Look = struct {
    /// 换步时固定层的交叉淡入。
    crossfade: f64 = 0.3,
    /// 同一步里相邻两个元素的入场间隔（Y2）。
    stagger: f64 = 0.08,
    exit: f64 = 0.25,
    /// 品牌红（擦除转场的色条）。
    brand: [3]u8 = .{ 0xa3, 0x14, 0x1c },
};

pub const ClipSpec = struct {
    out: []const u8,
    width: u32,
    height: u32,
    scene: Scene,
    /// 前一个画面：转场时要画出它的最后一帧（Y1）。
    prev: ?Scene = null,
    transition: Transition = .{},
    subtitles: []const Cue = &.{},
    look: Look = .{},
    settings: EncodeSettings,
    ffmpeg: []const u8,
    log_path: []const u8,
};

fn animSeconds(a: Anim) f64 {
    return switch (a) {
        .up => 0.5,
        .fade => 0.4,
        .wipe => 0.5,
        .scale => 0.45,
        .rise => 0.6,
        .drop => 0.55,
        .none => 0,
    };
}

// ───────────────────────────── 图层 ─────────────────────────────

/// 预乘 RGBA 的图层，只存不透明部分的外接框。
const Layer = struct {
    x0: u32 = 0,
    y0: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    px: []u8 = &.{},

    fn empty(l: Layer) bool {
        return l.w == 0 or l.h == 0;
    }
};

/// 从整页 RGBA 裁出外接框并预乘。keep(i) 为假的像素当作透明。
fn cropLayer(arena: Allocator, img: Image, other: ?Image) !Layer {
    const W = img.w;
    const H = img.h;
    var x0: u32 = W;
    var y0: u32 = H;
    var x1: u32 = 0;
    var y1: u32 = 0;
    const keep = try arena.alloc(bool, @as(usize, W) * H);
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const i = @as(usize, y) * W + x;
            const p = img.px[i * 4 ..][0..4];
            var k = p[3] > 0;
            if (k) if (other) |o| {
                // 与固定层相同的像素不属于元素。
                const q = o.px[i * 4 ..][0..4];
                var same = true;
                inline for (0..4) |c| {
                    const d = @as(i32, p[c]) - @as(i32, q[c]);
                    if (d > 2 or d < -2) same = false;
                }
                k = !same;
            };
            keep[i] = k;
            if (k) {
                x0 = @min(x0, x);
                y0 = @min(y0, y);
                x1 = @max(x1, x + 1);
                y1 = @max(y1, y + 1);
            }
        }
    }
    if (x1 <= x0 or y1 <= y0) return .{};
    const lw = x1 - x0;
    const lh = y1 - y0;
    const px = try arena.alloc(u8, @as(usize, lw) * lh * 4);
    var yy: u32 = 0;
    while (yy < lh) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < lw) : (xx += 1) {
            const si = (@as(usize, y0 + yy) * W + x0 + xx);
            const di = (@as(usize, yy) * lw + xx) * 4;
            if (!keep[si]) {
                @memset(px[di..][0..4], 0);
                continue;
            }
            const s = img.px[si * 4 ..][0..4];
            const a: u32 = s[3];
            inline for (0..3) |c| px[di + c] = @intCast((@as(u32, s[c]) * a + 127) / 255);
            px[di + 3] = s[3];
        }
    }
    return .{ .x0 = x0, .y0 = y0, .w = lw, .h = lh, .px = px };
}

inline fn div255(x: u32) u32 {
    return (x + 1 + (x >> 8)) >> 8;
}

/// 怎么画一个图层：不透明度、位移（像素）、以外接框中心为准的缩放、从左往右露出的比例。
/// reveal：从左往右露出的比例；reveal_up：从下往上露出的比例。
const Draw = struct { alpha: f32 = 1, dx: f32 = 0, dy: f32 = 0, scale: f32 = 1, reveal: f32 = 1, reveal_up: f32 = 1 };

/// 把预乘图层叠到 RGB 上。
fn drawLayer(dst: []u8, W: u32, H: u32, l: Layer, d: Draw) void {
    if (l.empty() or d.alpha <= 0.002 or d.reveal <= 0 or d.reveal_up <= 0) return;
    const k: u32 = @intFromFloat(@round(std.math.clamp(d.alpha, 0, 1) * 255));
    const simple = @abs(d.scale - 1) < 1e-4 and @abs(d.dx - @round(d.dx)) < 1e-3 and @abs(d.dy - @round(d.dy)) < 1e-3;
    const reveal_w: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(l.w)) * std.math.clamp(d.reveal, 0, 1)));
    // 从下往上露出：只画第 top_row 行及以下。
    const top_row: u32 = l.h - @as(u32, @intFromFloat(@ceil(@as(f32, @floatFromInt(l.h)) * std.math.clamp(d.reveal_up, 0, 1))));
    if (simple) {
        const ox: i64 = @as(i64, l.x0) + @as(i64, @intFromFloat(@round(d.dx)));
        const oy: i64 = @as(i64, l.y0) + @as(i64, @intFromFloat(@round(d.dy)));
        var y: u32 = top_row;
        while (y < l.h) : (y += 1) {
            const ty = oy + y;
            if (ty < 0 or ty >= H) continue;
            const srow = l.px[@as(usize, y) * l.w * 4 ..];
            const drow = dst[@as(usize, @intCast(ty)) * W * 3 ..];
            var x: u32 = 0;
            while (x < reveal_w) : (x += 1) {
                const tx = ox + x;
                if (tx < 0 or tx >= W) continue;
                const s = srow[@as(usize, x) * 4 ..][0..4];
                if (s[3] == 0) continue;
                blend(drow[@as(usize, @intCast(tx)) * 3 ..][0..3], s, k);
            }
        }
        return;
    }
    // 一般情形：按目标像素反算到图层里双线性取样。
    const cx = @as(f32, @floatFromInt(l.x0)) + @as(f32, @floatFromInt(l.w)) / 2;
    const cy = @as(f32, @floatFromInt(l.y0)) + @as(f32, @floatFromInt(l.h)) / 2;
    const hw = @as(f32, @floatFromInt(l.w)) / 2 * d.scale;
    const hh = @as(f32, @floatFromInt(l.h)) / 2 * d.scale;
    const tx0: i64 = @intFromFloat(@floor(cx - hw + d.dx));
    const tx1: i64 = @intFromFloat(@ceil(cx + hw + d.dx));
    const ty0: i64 = @intFromFloat(@floor(cy - hh + d.dy));
    const ty1: i64 = @intFromFloat(@ceil(cy + hh + d.dy));
    var ty: i64 = @max(0, ty0);
    while (ty < @min(@as(i64, H), ty1 + 1)) : (ty += 1) {
        const sy = (@as(f32, @floatFromInt(ty)) + 0.5 - d.dy - cy) / d.scale + cy - @as(f32, @floatFromInt(l.y0)) - 0.5;
        if (sy <= -1 or sy >= @as(f32, @floatFromInt(l.h))) continue;
        if (top_row > 0 and sy < @as(f32, @floatFromInt(top_row))) continue;
        const iy: i64 = @intFromFloat(@floor(sy));
        const wy = sy - @as(f32, @floatFromInt(iy));
        var tx: i64 = @max(0, tx0);
        while (tx < @min(@as(i64, W), tx1 + 1)) : (tx += 1) {
            const sx = (@as(f32, @floatFromInt(tx)) + 0.5 - d.dx - cx) / d.scale + cx - @as(f32, @floatFromInt(l.x0)) - 0.5;
            if (sx <= -1 or sx >= @as(f32, @floatFromInt(l.w))) continue;
            if (sx >= @as(f32, @floatFromInt(reveal_w))) continue;
            const ix: i64 = @intFromFloat(@floor(sx));
            const wx = sx - @as(f32, @floatFromInt(ix));
            var acc: [4]f32 = .{ 0, 0, 0, 0 };
            inline for (.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |o| {
                const px = ix + o[0];
                const py = iy + o[1];
                if (px >= 0 and py >= 0 and px < l.w and py < l.h) {
                    const wgt = (if (o[0] == 1) wx else 1 - wx) * (if (o[1] == 1) wy else 1 - wy);
                    const s = l.px[(@as(usize, @intCast(py)) * l.w + @as(usize, @intCast(px))) * 4 ..][0..4];
                    inline for (0..4) |c| acc[c] += wgt * @as(f32, @floatFromInt(s[c]));
                }
            }
            if (acc[3] < 0.5) continue;
            const s: [4]u8 = .{ @intFromFloat(@round(acc[0])), @intFromFloat(@round(acc[1])), @intFromFloat(@round(acc[2])), @intFromFloat(@round(acc[3])) };
            blend(dst[(@as(usize, @intCast(ty)) * W + @as(usize, @intCast(tx))) * 3 ..][0..3], &s, k);
        }
    }
}

/// 预乘的源像素 s 按不透明度 k（0～255）叠到 RGB 的 d 上。
inline fn blend(d: *[3]u8, s: *const [4]u8, k: u32) void {
    const a = div255(@as(u32, s[3]) * k);
    const inv = 255 - a;
    inline for (0..3) |c| {
        const v = div255(@as(u32, s[c]) * k) + div255(@as(u32, d[c]) * inv);
        d[c] = @intCast(@min(255, v));
    }
}

// ───────────────────────────── 底图取样 ─────────────────────────────

/// 取样用的临时数组（每列的源坐标与权重）。
const Scratch = struct {
    xi: []u32,
    xw: []u16,
};

/// 按镜头从底图取样，写成 RGB（out 长度 w*h*3）。双线性，定点运算。
fn sample(base: Image, cam: Cam, w: u32, h: u32, sc: Scratch, out: []u8) void {
    const bw: f64 = @floatFromInt(base.w);
    const bh: f64 = @floatFromInt(base.h);
    const z = @max(1.0, cam.z);
    const vw = bw / z;
    const vh = bh / z;
    const left = std.math.clamp(cam.cx * bw - vw / 2, 0, bw - vw);
    const top = std.math.clamp(cam.cy * bh - vh / 2, 0, bh - vh);
    const sx = vw / @as(f64, @floatFromInt(w));
    const sy = vh / @as(f64, @floatFromInt(h));
    const maxx: f64 = @floatFromInt(base.w - 1);
    const maxy: f64 = @floatFromInt(base.h - 1);
    for (sc.xi, sc.xw, 0..) |*xi, *xw, i| {
        const fx = std.math.clamp(left + (@as(f64, @floatFromInt(i)) + 0.5) * sx - 0.5, 0, maxx);
        const f = @floor(fx);
        xi.* = @intFromFloat(f);
        xw.* = @intFromFloat(@round((fx - f) * 256));
    }
    const stride = @as(usize, base.w) * 4;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const fy = std.math.clamp(top + (@as(f64, @floatFromInt(y)) + 0.5) * sy - 0.5, 0, maxy);
        const y0: usize = @intFromFloat(@floor(fy));
        const y1: usize = @min(y0 + 1, base.h - 1);
        const wy: u32 = @intFromFloat(@round((fy - @floor(fy)) * 256));
        const row0 = base.px[y0 * stride ..];
        const row1 = base.px[y1 * stride ..];
        const orow = out[@as(usize, y) * w * 3 ..];
        for (sc.xi, sc.xw, 0..) |x0, wx16, x| {
            const x1: usize = @min(x0 + 1, base.w - 1);
            const wx: u32 = wx16;
            inline for (0..3) |c| {
                const a: u32 = row0[x0 * 4 + c];
                const b: u32 = row0[x1 * 4 + c];
                const cc: u32 = row1[x0 * 4 + c];
                const d: u32 = row1[x1 * 4 + c];
                const top_v = a * (256 - wx) + b * wx;
                const bot_v = cc * (256 - wx) + d * wx;
                orow[x * 3 + c] = @intCast((top_v * (256 - wy) + bot_v * wy + 32768) >> 16);
            }
        }
    }
}

fn lerpInto(dst: []u8, a: []const u8, b: []const u8, t: f32) void {
    const k: u32 = @intFromFloat(@round(std.math.clamp(t, 0, 1) * 256));
    for (dst, a, b) |*d, x, y| {
        d.* = @intCast((@as(u32, x) * (256 - k) + @as(u32, y) * k + 128) >> 8);
    }
}

// ───────────────────────────── 画面状态 ─────────────────────────────

/// 读进内存的一个画面：底图、固定层、元素、字幕，按时间合成任意一帧。
const Loaded = struct {
    sc: Scene,
    w: u32,
    h: u32,
    fps: f64,
    bases: []Image,
    fixed: []Layer,
    /// 第 k 步的固定层与前一步相同（换步时不必交叉淡入）。
    fixed_same: []bool,
    els: []Layer,
    /// 元素在第 s 步入场时的先后次序（同一步入场的按文档顺序错开）。
    rank: [][]u32,
    cams: [2]Cam,
    cues: []Layer,
    cue_times: []const Cue,
    /// 第一步元素入场前的等待（让转场先走完）。
    lead: f64,
    look: Look,

    fn load(arena: Allocator, io: Io, ffmpeg: []const u8, sc: Scene, w: u32, h: u32, fps: f64, cues: []const Cue, lead: f64, look: Look) !Loaded {
        const bases = try arena.alloc(Image, sc.bases.len);
        for (sc.bases, 0..) |p, i| bases[i] = try loadImage(arena, io, ffmpeg, p, sc.base_width, sc.base_height);
        const steps = sc.fixed.len;
        const fixed_full = try arena.alloc(Image, steps);
        for (sc.fixed, 0..) |p, i| fixed_full[i] = try loadImage(arena, io, ffmpeg, p, w, h);
        const fixed = try arena.alloc(Layer, steps);
        const fixed_same = try arena.alloc(bool, steps);
        for (fixed_full, 0..) |img, i| {
            fixed[i] = try cropLayer(arena, img, null);
            fixed_same[i] = i > 0 and std.mem.eql(u8, img.px, fixed_full[i - 1].px);
        }
        const els = try arena.alloc(Layer, sc.elements.len);
        for (sc.elements, 0..) |e, i| {
            const page = try loadImage(arena, io, ffmpeg, e.page, w, h);
            els[i] = try cropLayer(arena, page, if (e.page_step < steps) fixed_full[e.page_step] else null);
        }
        const rank = try arena.alloc([]u32, sc.elements.len);
        for (rank) |*r| {
            r.* = try arena.alloc(u32, steps);
            @memset(r.*, 0);
        }
        for (0..steps) |s| {
            var n: u32 = 0;
            for (sc.elements, 0..) |e, i| {
                if (e.at != null or s >= e.present.len or !e.present[s]) continue;
                if (s > 0 and e.present[s - 1]) continue;
                rank[i][s] = n;
                n += 1;
            }
        }
        const focus = sc.shot.focus orelse if (sc.shot.auto_focus and bases.len > 0) focusOf(bases[0]) else [2]f64{ 0.5, 0.5 };
        const cue_layers = try arena.alloc(Layer, cues.len);
        for (cues, 0..) |c, i| cue_layers[i] = try cropLayer(arena, try loadImage(arena, io, ffmpeg, c.page, w, h), null);
        return .{
            .sc = sc,
            .w = w,
            .h = h,
            .fps = fps,
            .bases = bases,
            .fixed = fixed,
            .fixed_same = fixed_same,
            .els = els,
            .rank = rank,
            .cams = camFor(sc.shot, focus),
            .cues = cue_layers,
            .cue_times = cues,
            .lead = lead,
            .look = look,
        };
    }

    const ElState = struct { draw: ?Draw, settled: bool };

    fn element(self: *const Loaded, i: usize, t: f64, k: usize) ElState {
        const e = self.sc.elements[i];
        const sc_w: f32 = @floatFromInt(self.w);
        var appear: f64 = undefined;
        if (e.at) |at| {
            appear = at + e.delay;
        } else {
            const here = k < e.present.len and e.present[k];
            if (!here) {
                // 这一步刚退场：淡出。
                if (k > 0 and k - 1 < e.present.len and e.present[k - 1] and e.exit == .fade) {
                    const q = (t - self.sc.step_starts[k]) / self.look.exit;
                    if (q < 1) return .{ .draw = .{ .alpha = @floatCast(1 - q) }, .settled = false };
                }
                return .{ .draw = null, .settled = true };
            }
            var s0 = k;
            while (s0 > 0 and e.present[s0 - 1]) s0 -= 1;
            const lead = if (s0 == 0) self.lead else 0;
            appear = self.sc.step_starts[s0] + lead + @as(f64, @floatFromInt(self.rank[i][s0])) * self.look.stagger + e.delay;
        }
        if (t < appear) return .{ .draw = null, .settled = t + 1.0 / self.fps < appear };
        var alpha: f32 = 1;
        var settled = true;
        if (e.until) |u| if (t >= u) {
            if (e.exit == .none) return .{ .draw = null, .settled = true };
            const q = (t - u) / self.look.exit;
            if (q >= 1) return .{ .draw = null, .settled = true };
            alpha = @floatCast(1 - q);
            settled = false;
        };
        const dur = animSeconds(e.anim);
        if (dur <= 0 or t >= appear + dur) return .{ .draw = .{ .alpha = alpha }, .settled = settled };
        const raw = (t - appear) / dur;
        const p: f32 = @floatCast(easeOut(raw));
        var d: Draw = .{ .alpha = alpha };
        switch (e.anim) {
            .up => {
                d.alpha *= p;
                d.dy = 24 * sc_w / 1920 * (1 - p);
            },
            .fade => d.alpha *= p,
            .wipe => d.reveal = p,
            .scale => {
                d.alpha *= p;
                d.scale = 0.94 + 0.06 * p;
            },
            .rise => d.reveal_up = p,
            .drop => {
                // 从 56px 高处落下，前四分之一的时间里淡入。
                d.alpha *= @as(f32, @floatCast(@min(1.0, raw * 4)));
                d.dy = -56 * sc_w / 1920 * @as(f32, @floatCast(1 - easeOutBack(raw)));
            },
            .none => {},
        }
        return .{ .draw = d, .settled = false };
    }

    /// 合成 t 秒（第 f 帧，共 n 帧）的画面到 out。返回这一帧是否与“静止状态”相同（可以复用）。
    fn render(self: *const Loaded, t: f64, f: u64, n: u64, out: []u8, scratch: []u8, sc: Scratch, with_cues: bool) void {
        const k = @min(stepAt(self.sc.step_starts, t), self.fixed.len - 1);
        const since = t - self.sc.step_starts[k];
        const u = if (n > 1) @as(f64, @floatFromInt(f)) / @as(f64, @floatFromInt(n - 1)) else 0;
        const cam = Cam.lerp(self.cams[0], self.cams[1], ease(u));
        const bk = @min(k, self.bases.len - 1);
        sample(self.bases[bk], cam, self.w, self.h, sc, out);
        if (self.bases.len > 1 and bk > 0 and since < self.look.crossfade * 1.5) {
            sample(self.bases[bk - 1], cam, self.w, self.h, sc, scratch);
            lerpInto(out, scratch, out, @floatCast(since / (self.look.crossfade * 1.5)));
        }
        if (k > 0 and !self.fixed_same[k] and since < self.look.crossfade) {
            @memcpy(scratch, out);
            drawLayer(scratch, self.w, self.h, self.fixed[k - 1], .{});
            drawLayer(out, self.w, self.h, self.fixed[k], .{});
            lerpInto(out, scratch, out, @floatCast(since / self.look.crossfade));
        } else {
            drawLayer(out, self.w, self.h, self.fixed[k], .{});
        }
        for (self.els, 0..) |l, i| {
            const st = self.element(i, t, k);
            if (st.draw) |d| drawLayer(out, self.w, self.h, l, d);
        }
        if (with_cues) {
            for (self.cue_times, 0..) |c, i| {
                if (t + 1e-9 >= c.start and t < c.end) drawLayer(out, self.w, self.h, self.cues[i], .{});
            }
        }
    }

    /// 这一帧与前一帧是否可能不同（静止的帧直接复用上一帧）。
    fn signature(self: *const Loaded, t: f64, f: u64, n: u64) ?u64 {
        _ = f;
        _ = n;
        if (!Cam.eql(self.cams[0], self.cams[1])) return null;
        const k = @min(stepAt(self.sc.step_starts, t), self.fixed.len - 1);
        const since = t - self.sc.step_starts[k];
        if (self.bases.len > 1 and k > 0 and since < self.look.crossfade * 1.5) return null;
        if (k > 0 and !self.fixed_same[k] and since < self.look.crossfade) return null;
        var h = std.hash.Wyhash.init(k);
        for (0..self.els.len) |i| {
            const st = self.element(i, t, k);
            if (!st.settled) return null;
            h.update(&.{@intFromBool(st.draw != null)});
        }
        for (self.cue_times) |c| h.update(&.{@intFromBool(t + 1e-9 >= c.start and t < c.end)});
        return h.final();
    }
};

/// 把前一个画面的最后一帧与这一帧按转场混合（e 从 0 到 1）。
fn mixTransition(kind: TransitionKind, e: f32, from: []const u8, to: []u8, w: u32, h: u32, brand: [3]u8) void {
    switch (kind) {
        .cut => {},
        .dissolve => lerpInto(to, from, to, e),
        .push => {
            // 新画面从右边推进来，旧画面往左推出去。
            const shift: usize = @intFromFloat(@round(@as(f32, @floatFromInt(w)) * e));
            if (shift >= w) return;
            var y: u32 = 0;
            while (y < h) : (y += 1) {
                const row = to[@as(usize, y) * w * 3 ..][0 .. @as(usize, w) * 3];
                const frow = from[@as(usize, y) * w * 3 ..][0 .. @as(usize, w) * 3];
                // 先把新画面的左边部分挪到右边，再把旧画面的右边部分放到左边。
                std.mem.copyBackwards(u8, row[(w - shift) * 3 ..], row[0 .. shift * 3]);
                @memcpy(row[0 .. (w - shift) * 3], frow[shift * 3 ..]);
            }
        },
        .wipe => {
            // 品牌红条从左往右擦过：条左边是新画面，右边是旧画面。
            const wf: f32 = @floatFromInt(w);
            const bar = wf * 0.06;
            const pos = e * (wf + bar) - bar;
            var y: u32 = 0;
            while (y < h) : (y += 1) {
                const row = to[@as(usize, y) * w * 3 ..];
                const frow = from[@as(usize, y) * w * 3 ..];
                var x: u32 = 0;
                while (x < w) : (x += 1) {
                    const xf: f32 = @floatFromInt(x);
                    if (xf < pos) continue;
                    if (xf < pos + bar) {
                        row[x * 3 ..][0..3].* = brand;
                    } else {
                        @memcpy(row[x * 3 ..][0..3], frow[x * 3 ..][0..3]);
                    }
                }
            }
        },
    }
}

/// 编一段画面。arena 由调用方给（每个线程一个）。
pub fn encodeClip(arena: Allocator, io: Io, spec: ClipSpec) !void {
    const fps: f64 = @floatFromInt(spec.settings.fps);
    const tr = spec.transition;
    const has_tr = spec.prev != null and tr.kind != .cut and tr.seconds > 0;
    const lead: f64 = if (has_tr) tr.seconds * 0.6 else 0.15;
    const cur = try Loaded.load(arena, io, spec.ffmpeg, spec.scene, spec.width, spec.height, fps, spec.subtitles, lead, spec.look);

    const w = spec.width;
    const h = spec.height;
    const frame_len = @as(usize, w) * h * 3;
    const sc: Scratch = .{ .xi = try arena.alloc(u32, w), .xw = try arena.alloc(u16, w) };
    const frame = try arena.alloc(u8, frame_len);
    const scratch = try arena.alloc(u8, frame_len);

    // 转场：先合成前一个画面的最后一帧。
    var from: []u8 = &.{};
    if (has_tr) {
        const p = spec.prev.?;
        const prev = try Loaded.load(arena, io, spec.ffmpeg, p, w, h, fps, &.{}, 0.15, spec.look);
        from = try arena.alloc(u8, frame_len);
        const n_prev = @max(1, p.frames);
        prev.render(@as(f64, @floatFromInt(n_prev - 1)) / fps, n_prev - 1, n_prev, from, scratch, sc, false);
    }

    const tmp = try std.fmt.allocPrint(arena, "{s}.part.mp4", .{spec.out});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ spec.ffmpeg, "-nostdin", "-loglevel", "error", "-y" });
    if (spec.settings.encoder == .h264_vaapi) try argv.appendSlice(arena, &.{ "-vaapi_device", spec.settings.vaapi_device });
    try argv.appendSlice(arena, &.{ "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", try std.fmt.allocPrint(arena, "{d}x{d}", .{ w, h }), "-r", try std.fmt.allocPrint(arena, "{d}", .{spec.settings.fps}), "-i", "-" });
    if (spec.settings.encoder == .h264_vaapi) {
        // -vaapi_device 已经放在输入前面了。
        var rest: std.ArrayList([]const u8) = .empty;
        try encoderArgs(arena, spec.settings, &rest);
        try argv.appendSlice(arena, rest.items[2..]);
    } else {
        try encoderArgs(arena, spec.settings, &argv);
    }
    try argv.appendSlice(arena, &.{ "-an", "-f", "mp4", tmp });

    if (std.fs.path.dirname(spec.log_path)) |d| try sys.mkdirp(io, d);
    const log_file = try Io.Dir.cwd().createFile(io, spec.log_path, .{});
    defer log_file.close(io);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .ignore, .stderr = .{ .file = log_file } });
    errdefer child.kill(io);
    const fd = child.stdin.?.handle;

    const n = spec.scene.frames;
    var last_sig: ?u64 = null;
    var f: u64 = 0;
    while (f < n) : (f += 1) {
        const t = @as(f64, @floatFromInt(f)) / fps;
        const in_tr = has_tr and t < tr.seconds;
        const sig = if (in_tr) null else cur.signature(t, f, n);
        if (sig != null and last_sig != null and sig.? == last_sig.?) {
            // 与上一帧相同。
            try writeAll(fd, frame);
            continue;
        }
        cur.render(t, f, n, frame, scratch, sc, true);
        if (in_tr) mixTransition(tr.kind, @floatCast(ease(t / tr.seconds)), from, frame, w, h, spec.look.brand);
        last_sig = sig;
        try writeAll(fd, frame);
    }
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    switch (term) {
        .exited => |c| if (c != 0) {
            const log = sys.readFile(io, arena, spec.log_path, 1 << 20) catch "";
            sys.warn("合成", "编码失败（{s}）：{s}", .{ spec.out, sys.lastLines(log, 6) });
            return error.EncodeFailed;
        },
        else => return error.EncodeFailed,
    }
    try sys.rename(io, tmp, spec.out);
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var rem = bytes;
    while (rem.len > 0) {
        const n = std.c.write(fd, rem.ptr, rem.len);
        if (n <= 0) return error.BrokenPipe;
        rem = rem[@intCast(n)..];
    }
}

fn stepAt(starts: []const f64, t: f64) usize {
    var k: usize = 0;
    for (starts, 0..) |s, i| {
        if (t + 1e-9 >= s) k = i;
    }
    return k;
}

/// 合成一帧（底图不动、文字层第一步）存成 JPEG，用于预览。
pub fn still(arena: Allocator, io: Io, ffmpeg: []const u8, base_path: []const u8, bw: u32, bh: u32, overlay_path: []const u8, w: u32, h: u32, out: []const u8) !void {
    const base = try loadImage(arena, io, ffmpeg, base_path, bw, bh);
    const ov = try loadImage(arena, io, ffmpeg, overlay_path, w, h);
    const frame = try arena.alloc(u8, @as(usize, w) * h * 3);
    const sc: Scratch = .{ .xi = try arena.alloc(u32, w), .xw = try arena.alloc(u16, w) };
    sample(base, .{}, w, h, sc, frame);
    drawLayer(frame, w, h, try cropLayer(arena, ov, null), .{});
    try writeJpeg(arena, io, ffmpeg, frame, w, h, out);
}

/// RGB 帧存成 JPEG（可以同时缩放到别的尺寸）。
pub fn writeJpeg(arena: Allocator, io: Io, ffmpeg: []const u8, frame: []const u8, w: u32, h: u32, out: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", try std.fmt.allocPrint(arena, "{d}x{d}", .{ w, h }), "-i", "-", "-frames:v", "1", "-q:v", "2", out },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    try writeAll(child.stdin.?.handle, frame);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    switch (term) {
        .exited => |c| if (c != 0) return error.EncodeFailed,
        else => return error.EncodeFailed,
    }
}

test "镜头与取样" {
    const cams = camFor(.{ .kind = .@"push-in", .amount = 0.08 }, .{ 0.5, 0.5 });
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), cams[0].z, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.08), cams[1].z, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), ease(0.5), 1e-9);
    // 主体在右边：推到最后，取景中心偏右，但不越出底图。
    const r = camFor(.{ .kind = .@"push-in", .amount = 0.2 }, .{ 0.9, 0.5 });
    try std.testing.expect(r[1].cx > 0.55 and r[1].cx <= 1 - 0.5 / 1.2 + 1e-9);
    // 横移：放大到足够移动 amount。
    const p = camFor(.{ .kind = .@"pan-left", .amount = 0.06 }, .{ 0.5, 0.5 });
    try std.testing.expectApproxEqAbs(@as(f64, 0.06), p[0].cx - p[1].cx, 1e-9);
    try std.testing.expect(0.5 / p[0].z <= p[1].cx);
    // 2×2 的底图缩到 1×1，取中间应得四个像素的平均。
    var px = [_]u8{ 0, 0, 0, 255, 100, 100, 100, 255, 100, 100, 100, 255, 200, 200, 200, 255 };
    const base: Image = .{ .w = 2, .h = 2, .px = &px };
    var xi: [1]u32 = undefined;
    var xw: [1]u16 = undefined;
    var out: [3]u8 = undefined;
    sample(base, .{}, 1, 1, .{ .xi = &xi, .xw = &xw }, &out);
    try std.testing.expectEqual(@as(u8, 100), out[0]);
    try std.testing.expectEqual(@as(usize, 1), stepAt(&.{ 0, 1.5, 3 }, 2.0));
}

test "元素图层：减去固定层、外接框、叠加" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    // 4×2：固定层在 (0,0) 有一个红点；元素页在此之外还有 (2,1)、(3,1) 两个白点。
    var fixed_px = [_]u8{0} ** (4 * 2 * 4);
    fixed_px[0..4].* = .{ 255, 0, 0, 255 };
    var page_px = fixed_px;
    page_px[(1 * 4 + 2) * 4 ..][0..4].* = .{ 255, 255, 255, 255 };
    page_px[(1 * 4 + 3) * 4 ..][0..4].* = .{ 255, 255, 255, 128 };
    const fixed: Image = .{ .w = 4, .h = 2, .px = &fixed_px };
    const page: Image = .{ .w = 4, .h = 2, .px = &page_px };
    const l = try cropLayer(ar, page, fixed);
    try std.testing.expectEqual(@as(u32, 2), l.x0);
    try std.testing.expectEqual(@as(u32, 1), l.y0);
    try std.testing.expectEqual(@as(u32, 2), l.w);
    try std.testing.expectEqual(@as(u32, 1), l.h);
    // 预乘：半透明白点的颜色是 128。
    try std.testing.expectEqual(@as(u8, 128), l.px[4]);
    var dst = [_]u8{0} ** (4 * 2 * 3);
    drawLayer(&dst, 4, 2, l, .{});
    try std.testing.expectEqual(@as(u8, 255), dst[(1 * 4 + 2) * 3]);
    try std.testing.expectEqual(@as(u8, 128), dst[(1 * 4 + 3) * 3]);
    // 半透明度叠加、位移一个像素（落到画外的部分丢掉）。
    @memset(&dst, 0);
    drawLayer(&dst, 4, 2, l, .{ .alpha = 0.5, .dx = -1 });
    try std.testing.expectEqual(@as(u8, 128), dst[(1 * 4 + 1) * 3]);
    try std.testing.expectEqual(@as(u8, 0), dst[(1 * 4 + 3) * 3]);
    // 露出一半：只画左边一列。
    @memset(&dst, 0);
    drawLayer(&dst, 4, 2, l, .{ .reveal = 0.5 });
    try std.testing.expectEqual(@as(u8, 255), dst[(1 * 4 + 2) * 3]);
    try std.testing.expectEqual(@as(u8, 0), dst[(1 * 4 + 3) * 3]);
    // 从下往上露出一半：只画下面一行。
    @memset(&dst, 0);
    drawLayer(&dst, 4, 2, l, .{ .reveal_up = 0.5 });
    try std.testing.expectEqual(@as(u8, 255), dst[(1 * 4 + 2) * 3]);
    try std.testing.expectEqual(@as(u8, 0), dst[(0 * 4 + 2) * 3]);
    // 小数位移走双线性：上移半个像素时，第 0 行得到一半。
    @memset(&dst, 0);
    drawLayer(&dst, 4, 2, l, .{ .dy = -0.5 });
    try std.testing.expect(dst[(0 * 4 + 2) * 3] > 100 and dst[(0 * 4 + 2) * 3] < 160);
}

test "转场：推移与擦除" {
    // 4×1：旧画面全 10，新画面全 200。
    var to = [_]u8{ 200, 200, 200, 201, 201, 201, 202, 202, 202, 203, 203, 203 };
    const from = [_]u8{ 10, 10, 10, 11, 11, 11, 12, 12, 12, 13, 13, 13 };
    mixTransition(.push, 0.5, &from, &to, 4, 1, .{ 1, 2, 3 });
    // 推到一半：左边是旧画面的右半，右边是新画面的左半。
    try std.testing.expectEqualSlices(u8, &.{ 12, 13, 200, 201 }, &.{ to[0], to[3], to[6], to[9] });
    var to2 = [_]u8{200} ** 12;
    mixTransition(.wipe, 1.0, &from, &to2, 4, 1, .{ 1, 2, 3 });
    try std.testing.expectEqual(@as(u8, 200), to2[9]);
    var to3 = [_]u8{200} ** 12;
    mixTransition(.wipe, 0.0, &from, &to3, 4, 1, .{ 1, 2, 3 });
    try std.testing.expectEqual(@as(u8, 10), to3[0]);
}

test "元素的入场时刻：按步、错开、按时间、退场" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const els = [_]Element{
        .{ .key = "title", .page = "", .page_step = 0, .present = &.{ true, true }, .anim = .fade },
        .{ .key = "card-0", .page = "", .page_step = 0, .present = &.{ true, true } },
        .{ .key = "card-1", .page = "", .page_step = 1, .present = &.{ false, true } },
        .{ .key = "lower", .page = "", .page_step = 0, .present = &.{ true, true }, .anim = .wipe, .at = 0.3, .until = 6 },
    };
    const sc: Scene = .{ .bases = &.{}, .base_width = 1, .base_height = 1, .fixed = &.{ "", "" }, .elements = &els, .step_starts = &.{ 0, 4 }, .frames = 250 };
    var rank = try ar.alloc([]u32, els.len);
    for (rank) |*r| r.* = try ar.alloc(u32, 2);
    rank[0][0] = 0;
    rank[1][0] = 1;
    rank[2][1] = 0;
    const l: Loaded = .{ .sc = sc, .w = 1920, .h = 1080, .fps = 25, .bases = &.{}, .fixed = &.{}, .fixed_same = &.{}, .els = &.{}, .rank = rank, .cams = .{ .{}, .{} }, .cues = &.{}, .cue_times = &.{}, .lead = 0.2, .look = .{} };
    // 0.2 秒时标题刚开始，第一张卡还要等 0.08 秒。
    try std.testing.expect(l.element(0, 0.21, 0).draw != null);
    try std.testing.expect(l.element(1, 0.21, 0).draw == null);
    try std.testing.expect(l.element(1, 0.30, 0).draw.?.dy > 0);
    // 第一步结束前都已就位；第二张卡在第二步入场。
    try std.testing.expect(l.element(1, 3.0, 0).settled);
    try std.testing.expect(l.element(2, 3.0, 0).draw == null);
    try std.testing.expect(l.element(2, 4.1, 1).draw != null);
    try std.testing.expect(!l.element(2, 4.1, 1).settled);
    // 第一张卡第二步不动。
    try std.testing.expect(l.element(1, 4.1, 1).settled);
    // 字幕条 0.3 秒擦入，6 秒后淡出。
    try std.testing.expect(l.element(3, 0.29, 0).draw == null);
    try std.testing.expect(l.element(3, 0.5, 0).draw.?.reveal < 1);
    try std.testing.expect(l.element(3, 6.1, 1).draw.?.alpha < 1);
    try std.testing.expect(l.element(3, 6.5, 1).draw == null);
}

test "纸模沙盘的入场：长出与落下" {
    const els = [_]Element{
        .{ .key = "bar-0", .page = "", .page_step = 0, .present = &.{true}, .anim = .rise },
        .{ .key = "card-0", .page = "", .page_step = 0, .present = &.{true}, .anim = .drop, .delay = 1 },
    };
    const sc: Scene = .{ .bases = &.{}, .base_width = 1, .base_height = 1, .fixed = &.{""}, .elements = &els, .step_starts = &.{0}, .frames = 100 };
    var r0 = [_]u32{0};
    var r1 = [_]u32{0};
    var rank = [_][]u32{ &r0, &r1 };
    const l: Loaded = .{ .sc = sc, .w = 1920, .h = 1080, .fps = 25, .bases = &.{}, .fixed = &.{}, .fixed_same = &.{}, .els = &.{}, .rank = &rank, .cams = .{ .{}, .{} }, .cues = &.{}, .cue_times = &.{}, .lead = 0, .look = .{} };
    // 长出：露出的比例逐渐变大，不淡入、不位移。
    const a = l.element(0, 0.1, 0).draw.?;
    const b = l.element(0, 0.4, 0).draw.?;
    try std.testing.expect(a.reveal_up > 0 and a.reveal_up < b.reveal_up and b.reveal_up < 1);
    try std.testing.expectEqual(@as(f32, 1), a.alpha);
    try std.testing.expect(l.element(0, 0.7, 0).settled);
    // 落下：开始时在上方，后段冲过头一点（在原位之下），最后回到原位。
    try std.testing.expect(l.element(1, 1.05, 0).draw.?.dy < -30);
    try std.testing.expect(l.element(1, 1.4, 0).draw.?.dy > 0);
    try std.testing.expectEqual(@as(f32, 0), l.element(1, 1.6, 0).draw.?.dy);
    try std.testing.expectApproxEqAbs(@as(f64, 1), easeOutBack(1), 1e-9);
}
