//! 合成画面（V5、C1）：底图层按运镜逐帧取样（双线性，亚像素平滑，避开 zoompan 的抖动），
//! 叠上文字层，逐帧写给 ffmpeg 编码。每个画面编一段，几段并行。

const std = @import("std");
const catalog = @import("catalog.zig");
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

pub const ClipSpec = struct {
    out: []const u8,
    width: u32,
    height: u32,
    frames: u64,
    motion: catalog.Motion,
    zoom: f64,
    crossfade: f64,
    bases: []const []const u8,
    base_width: u32,
    base_height: u32,
    overlays: []const []const u8,
    /// 第 k 步相对画面开头的起点（秒）。
    step_starts: []const f64,
    settings: EncodeSettings,
    ffmpeg: []const u8,
    log_path: []const u8,
};

fn ease(u: f64) f64 {
    // 两头缓、中间匀的余弦曲线。
    return 0.5 - 0.5 * @cos(std.math.pi * std.math.clamp(u, 0, 1));
}

const Camera = struct { z: f64, cx: f64, cy: f64 };

fn camera(m: catalog.Motion, zoom: f64, u: f64) Camera {
    const e = ease(u);
    const span = (1.0 - 1.0 / zoom) / 2.0 * 0.9;
    return switch (m) {
        .none => .{ .z = 1, .cx = 0.5, .cy = 0.5 },
        .@"push-in" => .{ .z = 1 + (zoom - 1) * e, .cx = 0.5, .cy = 0.5 },
        .@"pull-out" => .{ .z = zoom - (zoom - 1) * e, .cx = 0.5, .cy = 0.5 },
        .@"pan-left" => .{ .z = zoom, .cx = 0.5 + span - 2 * span * e, .cy = 0.5 },
        .@"pan-right" => .{ .z = zoom, .cx = 0.5 - span + 2 * span * e, .cy = 0.5 },
    };
}

/// 按镜头从底图取样，写成 RGB（out 长度 w*h*3）。
fn sample(base: Image, cam: Camera, w: u32, h: u32, xs: []f32, out: []u8) void {
    const bw: f64 = @floatFromInt(base.w);
    const bh: f64 = @floatFromInt(base.h);
    const vw = bw / cam.z;
    const vh = bh / cam.z;
    const left = std.math.clamp(cam.cx * bw - vw / 2, 0, bw - vw);
    const top = std.math.clamp(cam.cy * bh - vh / 2, 0, bh - vh);
    const sx = vw / @as(f64, @floatFromInt(w));
    const sy = vh / @as(f64, @floatFromInt(h));
    const maxx: f32 = @floatFromInt(base.w - 1);
    const maxy: f32 = @floatFromInt(base.h - 1);
    for (xs, 0..) |*x, i| x.* = std.math.clamp(@as(f32, @floatCast(left + (@as(f64, @floatFromInt(i)) + 0.5) * sx - 0.5)), 0, maxx);
    const stride = @as(usize, base.w) * 4;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const fy: f32 = std.math.clamp(@as(f32, @floatCast(top + (@as(f64, @floatFromInt(y)) + 0.5) * sy - 0.5)), 0, maxy);
        const y0: usize = @intFromFloat(@floor(fy));
        const y1: usize = @min(y0 + 1, base.h - 1);
        const wy = fy - @as(f32, @floatFromInt(y0));
        const row0 = base.px[y0 * stride ..];
        const row1 = base.px[y1 * stride ..];
        const orow = out[@as(usize, y) * w * 3 ..];
        for (xs, 0..) |fx, x| {
            const x0: usize = @intFromFloat(@floor(fx));
            const x1: usize = @min(x0 + 1, base.w - 1);
            const wx = fx - @as(f32, @floatFromInt(x0));
            inline for (0..3) |c| {
                const a: f32 = @floatFromInt(row0[x0 * 4 + c]);
                const b: f32 = @floatFromInt(row0[x1 * 4 + c]);
                const cc: f32 = @floatFromInt(row1[x0 * 4 + c]);
                const d: f32 = @floatFromInt(row1[x1 * 4 + c]);
                const top_v = a + (b - a) * wx;
                const bot_v = cc + (d - cc) * wx;
                orow[x * 3 + c] = @intFromFloat(@round(top_v + (bot_v - top_v) * wy));
            }
        }
    }
}

/// 把文字层（RGBA）按不透明度 k 叠到 RGB 上。
fn over(dst: []u8, ov: Image, k: f32) void {
    const n = @as(usize, ov.w) * ov.h;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const a = @as(f32, @floatFromInt(ov.px[i * 4 + 3])) / 255.0 * k;
        if (a <= 0.0) continue;
        inline for (0..3) |c| {
            const s: f32 = @floatFromInt(ov.px[i * 4 + c]);
            const d: f32 = @floatFromInt(dst[i * 3 + c]);
            dst[i * 3 + c] = @intFromFloat(@round(d + (s - d) * a));
        }
    }
}

fn lerpInto(dst: []u8, a: []const u8, b: []const u8, t: f32) void {
    for (dst, a, b) |*d, x, y| {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        d.* = @intFromFloat(@round(fx + (fy - fx) * t));
    }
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

/// 编一段画面。arena 由调用方给（每个线程一个）。
pub fn encodeClip(arena: Allocator, io: Io, spec: ClipSpec) !void {
    var bases = try arena.alloc(Image, spec.bases.len);
    for (spec.bases, 0..) |p, i| bases[i] = try loadImage(arena, io, spec.ffmpeg, p, spec.base_width, spec.base_height);
    var overlays = try arena.alloc(Image, spec.overlays.len);
    for (spec.overlays, 0..) |p, i| overlays[i] = try loadImage(arena, io, spec.ffmpeg, p, spec.width, spec.height);

    const tmp = try std.fmt.allocPrint(arena, "{s}.part.mp4", .{spec.out});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ spec.ffmpeg, "-nostdin", "-loglevel", "error", "-y" });
    if (spec.settings.encoder == .h264_vaapi) try argv.appendSlice(arena, &.{ "-vaapi_device", spec.settings.vaapi_device });
    try argv.appendSlice(arena, &.{ "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", try std.fmt.allocPrint(arena, "{d}x{d}", .{ spec.width, spec.height }), "-r", try std.fmt.allocPrint(arena, "{d}", .{spec.settings.fps}), "-i", "-" });
    var settings = spec.settings;
    if (settings.encoder == .h264_vaapi) {
        // -vaapi_device 已经放在输入前面了。
        var rest: std.ArrayList([]const u8) = .empty;
        try encoderArgs(arena, settings, &rest);
        try argv.appendSlice(arena, rest.items[2..]);
    } else {
        try encoderArgs(arena, settings, &argv);
    }
    settings = settings;
    try argv.appendSlice(arena, &.{ "-an", "-f", "mp4", tmp });

    if (std.fs.path.dirname(spec.log_path)) |d| try sys.mkdirp(io, d);
    const log_file = try Io.Dir.cwd().createFile(io, spec.log_path, .{});
    defer log_file.close(io);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .pipe, .stdout = .ignore, .stderr = .{ .file = log_file } });
    errdefer child.kill(io);
    const fd = child.stdin.?.handle;

    const w = spec.width;
    const h = spec.height;
    const frame_len = @as(usize, w) * h * 3;
    const xs = try arena.alloc(f32, w);
    const frame = try arena.alloc(u8, frame_len);
    const scratch = try arena.alloc(u8, frame_len);
    const fps: f64 = @floatFromInt(spec.settings.fps);
    const n = spec.frames;
    const static = spec.motion == .none;
    // 不动的画面：每一步的合成结果只算一次。
    var cache_step: ?usize = null;
    var cache: []u8 = &.{};
    if (static) cache = try arena.alloc(u8, frame_len);

    var f: u64 = 0;
    while (f < n) : (f += 1) {
        const t = @as(f64, @floatFromInt(f)) / fps;
        const u = if (n > 1) @as(f64, @floatFromInt(f)) / @as(f64, @floatFromInt(n - 1)) else 0;
        const k = @min(stepAt(spec.step_starts, t), overlays.len - 1);
        const since = t - spec.step_starts[k];
        const fading = k > 0 and since < spec.crossfade;
        const bk = @min(k, bases.len - 1);
        const base_fading = bases.len > 1 and bk > 0 and since < spec.crossfade * 1.5;
        if (static and !fading and !base_fading) {
            if (cache_step == null or cache_step.? != k) {
                sample(bases[bk], camera(.none, 1, 0), w, h, xs, cache);
                over(cache, overlays[k], 1);
                cache_step = k;
            }
            try writeAll(fd, cache);
            continue;
        }
        const cam = camera(spec.motion, spec.zoom, u);
        sample(bases[bk], cam, w, h, xs, frame);
        if (base_fading) {
            sample(bases[bk - 1], cam, w, h, xs, scratch);
            lerpInto(frame, scratch, frame, @floatCast(since / (spec.crossfade * 1.5)));
        }
        if (fading) {
            @memcpy(scratch, frame);
            over(scratch, overlays[k - 1], 1);
            over(frame, overlays[k], 1);
            lerpInto(frame, scratch, frame, @floatCast(since / spec.crossfade));
        } else {
            over(frame, overlays[k], 1);
        }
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

/// 合成一帧（底图不动、文字层第一步）存成 JPEG，用作封面（C4）。
pub fn still(arena: Allocator, io: Io, ffmpeg: []const u8, base_path: []const u8, bw: u32, bh: u32, overlay_path: []const u8, w: u32, h: u32, out: []const u8) !void {
    const base = try loadImage(arena, io, ffmpeg, base_path, bw, bh);
    const ov = try loadImage(arena, io, ffmpeg, overlay_path, w, h);
    const frame = try arena.alloc(u8, @as(usize, w) * h * 3);
    const xs = try arena.alloc(f32, w);
    sample(base, camera(.none, 1, 0), w, h, xs, frame);
    over(frame, ov, 1);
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
    const c = camera(.@"push-in", 1.1, 1);
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), c.z, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), ease(0.5), 1e-9);
    // 2×2 的底图缩到 1×1，取中间应得四个像素的平均。
    var px = [_]u8{ 0, 0, 0, 255, 100, 100, 100, 255, 100, 100, 100, 255, 200, 200, 200, 255 };
    const base: Image = .{ .w = 2, .h = 2, .px = &px };
    var xs: [1]f32 = undefined;
    var out: [3]u8 = undefined;
    sample(base, camera(.none, 1, 0), 1, 1, &xs, &out);
    try std.testing.expectEqual(@as(u8, 100), out[0]);
    try std.testing.expectEqual(@as(usize, 1), stepAt(&.{ 0, 1.5, 3 }, 2.0));
}
