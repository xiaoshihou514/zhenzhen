//! 成片检查（Q1）：格式、时长、黑场、停顿以外的长静音、整体响度、字幕、素材、人工智能提示与章节。
//! 结果写进 check.json；有一项不合格就记“失败”。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const subtitle = @import("subtitle.zig");
const utf8 = @import("utf8.zig");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Item = struct {
    name: []const u8,
    passed: bool,
    /// 只作参考、不计入结果（例如草稿的时长）。
    advisory: bool = false,
    detail: []const u8,
};

pub const Report = struct {
    passed: bool,
    video: []const u8,
    duration: f64,
    loudness: ?f64,
    items: []const Item,
};

pub const Input = struct {
    video: []const u8,
    width: u32,
    height: u32,
    fps: u32,
    /// 目标秒数与容差（J1）；草稿时只作参考。
    target: ?[2]f64 = null,
    draft: bool = false,
    /// 静音草稿：不查静音与响度。
    silent_audio: bool = false,
    expect_chapters: usize,
    ai_label: []const u8,
    /// 时间线上本来就没有配音的区间（停顿）。
    intended_silences: []const [2]f64 = &.{},
    cues: []const subtitle.Cue = &.{},
    missing_assets: []const []const u8 = &.{},
    overflow: []const []const u8 = &.{},
    bookends: bool = true,
};

fn ratio(s: []const u8) f64 {
    var it = std.mem.splitScalar(u8, s, '/');
    const a = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
    const b = std.fmt.parseFloat(f64, it.next() orelse "1") catch 1;
    return if (b == 0) 0 else a / b;
}

/// 从 ffmpeg 的标准错误里取 `key:数字`。
fn numberAfter(s: []const u8, key: []const u8) ?f64 {
    const i = std.mem.indexOf(u8, s, key) orelse return null;
    var j = i + key.len;
    while (j < s.len and s[j] == ' ') j += 1;
    var k = j;
    while (k < s.len and (std.ascii.isDigit(s[k]) or s[k] == '.' or s[k] == '-' or s[k] == 'e' or s[k] == '+')) k += 1;
    return std.fmt.parseFloat(f64, s[j..k]) catch null;
}

pub const Detected = struct {
    blacks: []const [2]f64,
    silences: []const [2]f64,
    integrated: ?f64,
};

/// 一遍解码同时做 blackdetect、silencedetect 与 ebur128。
pub fn detect(arena: Allocator, io: Io, ffmpeg: []const u8, video: []const u8, max_silence: f64, duration: f64) !Detected {
    const af = try std.fmt.allocPrint(arena, "silencedetect=n=-50dB:d={d:.2},ebur128", .{max_silence});
    const r = sys.run(arena, io, &.{ ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-i", video, "-vf", "scale=320:-2,blackdetect=d=1.0:pix_th=0.10", "-af", af, "-f", "null", "-" }, .{ .timeout_s = 3600 });
    if (!r.ok) {
        sys.warn("检查", "解码检查失败：{s}", .{r.describe(arena)});
        return error.DetectFailed;
    }
    var blacks: std.ArrayList([2]f64) = .empty;
    var silences: std.ArrayList([2]f64) = .empty;
    var open_silence: ?f64 = null;
    var integrated: ?f64 = null;
    var in_summary = false;
    var lines = std.mem.splitScalar(u8, r.stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "black_start:") != null) {
            const a = numberAfter(line, "black_start:") orelse continue;
            const b = numberAfter(line, "black_end:") orelse duration;
            try blacks.append(arena, .{ a, b });
        } else if (std.mem.indexOf(u8, line, "silence_start:") != null) {
            open_silence = numberAfter(line, "silence_start:");
        } else if (std.mem.indexOf(u8, line, "silence_end:") != null) {
            const b = numberAfter(line, "silence_end:") orelse continue;
            const d = numberAfter(line, "silence_duration:") orelse 0;
            try silences.append(arena, .{ open_silence orelse (b - d), b });
            open_silence = null;
        } else if (std.mem.indexOf(u8, line, "Summary:") != null) {
            in_summary = true;
        } else if (in_summary and std.mem.indexOf(u8, line, "I:") != null and integrated == null) {
            integrated = numberAfter(line, "I:");
        }
    }
    if (open_silence) |a| try silences.append(arena, .{ a, duration });
    return .{ .blacks = blacks.items, .silences = silences.items, .integrated = integrated };
}

/// 检测到的静音是否落在时间线本来的停顿里（两头各放宽 0.5 秒：配音前后自带一点静音）。
pub fn unexpectedSilences(arena: Allocator, found: []const [2]f64, intended: []const [2]f64) ![]const [2]f64 {
    var out: std.ArrayList([2]f64) = .empty;
    for (found) |s| {
        var covered = false;
        for (intended) |g| {
            if (s[0] >= g[0] - 0.5 and s[1] <= g[1] + 0.5) covered = true;
        }
        if (!covered) try out.append(arena, s);
    }
    return out.items;
}

fn spans(arena: Allocator, xs: []const [2]f64, max: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (xs, 0..) |x, i| {
        if (i >= max) {
            out.print(arena, " 等 {d} 处", .{xs.len}) catch {};
            break;
        }
        if (i > 0) out.appendSlice(arena, "、") catch {};
        out.print(arena, "{s}～{s}", .{ common.clock(arena, x[0]), common.clock(arena, x[1]) }) catch {};
    }
    return out.items;
}

pub fn run(arena: Allocator, io: Io, cfg: *const config.Config, in: Input) !Report {
    var items: std.ArrayList(Item) = .empty;
    const p = struct {
        fn item(a: Allocator, list: *std.ArrayList(Item), name: []const u8, passed: bool, comptime fmt: []const u8, args: anytype) !void {
            try list.append(a, .{ .name = name, .passed = passed, .detail = try std.fmt.allocPrint(a, fmt, args) });
        }
    };

    // 格式（C3）与元数据、章节（C4、J7）。
    const probe = sys.run(arena, io, &.{ cfg.paths.ffprobe, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", "-show_chapters", in.video }, .{ .timeout_s = 120 });
    if (!probe.ok) {
        try p.item(arena, &items, "格式", false, "读不了成片：{s}", .{probe.describe(arena)});
        return .{ .passed = false, .video = in.video, .duration = 0, .loudness = null, .items = items.items };
    }
    const info = try common.parse(arena, probe.stdout);
    const root = common.getObject(info) orelse return error.BadProbe;
    var duration: f64 = 0;
    var comment: []const u8 = "";
    if (common.field(root, "format")) |fv| if (common.getObject(fv)) |fo| {
        if (common.str(fo, "duration")) |d| duration = std.fmt.parseFloat(f64, d) catch 0;
        if (common.field(fo, "tags")) |tv| if (common.getObject(tv)) |to| {
            comment = common.str(to, "comment") orelse "";
        };
    };
    var v_ok = false;
    var a_ok = false;
    var v_desc: []const u8 = "没有画面流";
    var a_desc: []const u8 = "没有声音流";
    if (common.array(root, "streams")) |streams| for (streams) |sv| {
        const so = common.getObject(sv) orelse continue;
        const ctype = common.str(so, "codec_type") orelse "";
        const codec = common.str(so, "codec_name") orelse "";
        if (std.mem.eql(u8, ctype, "video")) {
            const w = common.int(so, "width") orelse 0;
            const h = common.int(so, "height") orelse 0;
            const pix = common.str(so, "pix_fmt") orelse "";
            const fps = ratio(common.str(so, "r_frame_rate") orelse "0/1");
            v_ok = std.mem.eql(u8, codec, "h264") and w == in.width and h == in.height and std.mem.eql(u8, pix, "yuv420p") and @abs(fps - @as(f64, @floatFromInt(in.fps))) < 0.01;
            v_desc = try std.fmt.allocPrint(arena, "{s} {d}×{d} {s} {d:.2} 帧/秒", .{ codec, w, h, pix, fps });
        } else if (std.mem.eql(u8, ctype, "audio")) {
            const rate = std.fmt.parseInt(u32, common.str(so, "sample_rate") orelse "0", 10) catch 0;
            a_ok = std.mem.eql(u8, codec, "aac") and rate == 48000;
            a_desc = try std.fmt.allocPrint(arena, "{s} {d} Hz", .{ codec, rate });
        }
    };
    try p.item(arena, &items, "格式", v_ok and a_ok, "画面 {s}；声音 {s}（应为 h264 {d}×{d} yuv420p {d} 帧/秒，aac 48000 Hz）", .{ v_desc, a_desc, in.width, in.height, in.fps });

    const chapters = if (common.array(root, "chapters")) |c| c.len else 0;
    try p.item(arena, &items, "章节", chapters > 0 and chapters == in.expect_chapters, "成片里有 {d} 章，应有 {d} 章", .{ chapters, in.expect_chapters });
    const ai_meta = std.mem.indexOf(u8, comment, in.ai_label) != null;
    try p.item(arena, &items, "人工智能提示", ai_meta and in.bookends, "元数据说明{s}；片头片尾的画面与配音{s}", .{ if (ai_meta) "已写明" else "缺少“人工智能生成”", if (in.bookends) "都有提示" else "缺少提示" });

    // 时长（J1）。
    if (in.target) |t| {
        const ok = duration >= t[0] - 1e-6 and duration <= t[1] + 1e-6;
        try items.append(arena, .{ .name = "时长", .passed = ok or in.draft, .advisory = in.draft, .detail = try std.fmt.allocPrint(arena, "{s}（{d:.1} 秒），目标 {d:.0}～{d:.0} 秒{s}", .{ common.clock(arena, duration), duration, t[0], t[1], if (in.draft) "；草稿配音的时长只作参考" else "" }) });
    } else {
        try p.item(arena, &items, "时长", duration > 0, "{s}（{d:.1} 秒），分镜没有写目标时长", .{ common.clock(arena, duration), duration });
    }

    // 黑场、长静音、响度。
    var loudness: ?f64 = null;
    if (detect(arena, io, cfg.paths.ffmpeg, in.video, cfg.check.max_silence, duration)) |d| {
        try p.item(arena, &items, "黑场", d.blacks.len == 0, "{s}", .{if (d.blacks.len == 0) "没有意外黑场" else try std.fmt.allocPrint(arena, "有 {d} 处黑场：{s}", .{ d.blacks.len, spans(arena, d.blacks, 5) })});
        if (in.silent_audio) {
            try items.append(arena, .{ .name = "静音", .passed = true, .advisory = true, .detail = "静音草稿，不查" });
            try items.append(arena, .{ .name = "响度", .passed = true, .advisory = true, .detail = "静音草稿，不查" });
        } else {
            const bad = try unexpectedSilences(arena, d.silences, in.intended_silences);
            try p.item(arena, &items, "静音", bad.len == 0, "{s}", .{if (bad.len == 0) try std.fmt.allocPrint(arena, "停顿以外没有超过 {d} 秒的静音", .{cfg.check.max_silence}) else try std.fmt.allocPrint(arena, "停顿以外有 {d} 处超过 {d} 秒的静音：{s}", .{ bad.len, cfg.check.max_silence, spans(arena, bad, 5) })});
            loudness = d.integrated;
            if (d.integrated) |i| {
                const ok = @abs(i - cfg.video.loudness) <= cfg.check.loudness_tolerance;
                try p.item(arena, &items, "响度", ok, "整体响度 {d:.1} LUFS，目标 {d:.1}±{d:.1}", .{ i, cfg.video.loudness, cfg.check.loudness_tolerance });
            } else try p.item(arena, &items, "响度", false, "量不出整体响度", .{});
        }
    } else |_| {
        try p.item(arena, &items, "黑场", false, "解码检查失败", .{});
    }

    // 字幕（U2）。
    var too_long: usize = 0;
    var too_short: usize = 0;
    var example: []const u8 = "";
    for (in.cues) |c| {
        const long = utf8.displayLen(c.text) > @as(f64, @floatFromInt(cfg.check.max_subtitle_chars));
        const short = c.end - c.start < cfg.check.min_subtitle_seconds - 1e-6;
        if (long) too_long += 1;
        if (short) too_short += 1;
        if ((long or short) and example.len == 0) example = try std.fmt.allocPrint(arena, "，例如 {s}“{s}”", .{ common.clock(arena, c.start), c.text });
    }
    try p.item(arena, &items, "字幕", in.cues.len > 0 and too_long == 0 and too_short == 0, "共 {d} 条；超过 {d} 字的 {d} 条，显示不足 {d} 秒的 {d} 条{s}", .{ in.cues.len, cfg.check.max_subtitle_chars, too_long, cfg.check.min_subtitle_seconds, too_short, example });

    // 素材与文字溢出（A10：溢出已截断，只作提醒）。
    try p.item(arena, &items, "素材", in.missing_assets.len == 0, "{s}", .{if (in.missing_assets.len == 0) "素材与画面齐全" else try std.fmt.allocPrint(arena, "缺：{s}", .{try std.mem.join(arena, "、", in.missing_assets)})});
    if (in.overflow.len > 0) {
        try items.append(arena, .{ .name = "文字溢出", .passed = true, .advisory = true, .detail = try std.fmt.allocPrint(arena, "{d} 处到最小字号仍放不下，已截断：{s}", .{ in.overflow.len, try std.mem.join(arena, "、", in.overflow) }) });
    }

    var passed = true;
    for (items.items) |it| {
        if (!it.passed and !it.advisory) passed = false;
    }
    return .{ .passed = passed, .video = in.video, .duration = duration, .loudness = loudness, .items = items.items };
}

/// 读回 SRT（单独运行 `zz check` 时用）。
pub fn parseSrt(arena: Allocator, text: []const u8) ![]const subtitle.Cue {
    var out: std.ArrayList(subtitle.Cue) = .empty;
    var blocks = std.mem.splitSequence(u8, std.mem.trim(u8, text, "\r\n\xef\xbb\xbf"), "\n\n");
    while (blocks.next()) |b| {
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, b, "\r\n"), '\n');
        _ = lines.next() orelse continue;
        const times = lines.next() orelse continue;
        const arrow = std.mem.indexOf(u8, times, "-->") orelse continue;
        const a = parseTime(std.mem.trim(u8, times[0..arrow], " \r")) orelse continue;
        const z = parseTime(std.mem.trim(u8, times[arrow + 3 ..], " \r")) orelse continue;
        var body: std.ArrayList(u8) = .empty;
        while (lines.next()) |l| try body.appendSlice(arena, std.mem.trim(u8, l, "\r"));
        try out.append(arena, .{ .start = a, .end = z, .text = body.items });
    }
    return out.items;
}

fn parseTime(s: []const u8) ?f64 {
    // 00:01:02,345
    if (s.len < 12) return null;
    const h = std.fmt.parseFloat(f64, s[0..2]) catch return null;
    const m = std.fmt.parseFloat(f64, s[3..5]) catch return null;
    const sec = std.fmt.parseFloat(f64, s[6..8]) catch return null;
    const ms = std.fmt.parseFloat(f64, s[9..12]) catch return null;
    return h * 3600 + m * 60 + sec + ms / 1000;
}

test "停顿里的静音不算，配音中间的算" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = [_][2]f64{ .{ 9.8, 13.2 }, .{ 20, 23 } };
    const intended = [_][2]f64{.{ 10, 13 }};
    const bad = try unexpectedSilences(arena, &found, &intended);
    try std.testing.expectEqual(@as(usize, 1), bad.len);
    try std.testing.expectEqual(@as(f64, 20), bad[0][0]);
}

test "读回 SRT" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cues = try parseSrt(arena_state.allocator(), "1\n00:00:01,500 --> 00:00:03,000\n你好\n\n2\n00:01:00,000 --> 00:01:02,250\n再见\n");
    try std.testing.expectEqual(@as(usize, 2), cues.len);
    try std.testing.expectApproxEqAbs(@as(f64, 62.25), cues[1].end, 1e-9);
    try std.testing.expectEqualStrings("再见", cues[1].text);
    try std.testing.expectEqual(@as(?f64, -16.2), numberAfter("    I:         -16.2 LUFS", "I:"));
}
