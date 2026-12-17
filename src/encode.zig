//! 合成（C1～C6）：整条声音（按时间线拼接、量响度后整体加增益）、片段拼接、封装（元数据、章节）、章节清单。
//! 画面片段的逐帧合成在 compose.zig；音乐、人声处理与底噪的混音滤镜在 audio.zig。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const sys = @import("sys.zig");
const wav = @import("wav.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const TrackLine = struct { path: []const u8, start: f64 };

const zeros = [_]u8{0} ** 8192;

fn writeZeros(w: *Io.Writer, bytes: usize) !void {
    var left = bytes;
    while (left > 0) {
        const n = @min(left, zeros.len);
        try w.writeAll(zeros[0..n]);
        left -= n;
    }
}

/// 按时间线把各句拼成一条单声道 16 位的声音，停顿补静音（C2）。逐句读、逐句写，不把整条声音放进内存（C6）。
pub fn buildTrack(io: Io, out_path: []const u8, lines: []const TrackLine, total: f64, rate: u32) !void {
    if (std.fs.path.dirname(out_path)) |d| try sys.mkdirp(io, d);
    const total_samples: usize = @intFromFloat(@round(total * @as(f64, @floatFromInt(rate))));
    const file = try Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var buf: [1 << 16]u8 = undefined;
    var fw = file.writer(io, &buf);
    const w = &fw.interface;
    try wav.writeHeader(w, rate, 1, @intCast(total_samples * 2));
    var cursor: usize = 0;
    for (lines) |l| {
        if (cursor >= total_samples) break;
        const start: usize = @intFromFloat(@max(0, @round(l.start * @as(f64, @floatFromInt(rate)))));
        if (start > cursor) {
            const pad = @min(start, total_samples) - cursor;
            try writeZeros(w, pad * 2);
            cursor += pad;
        }
        const bytes = try Io.Dir.cwd().readFileAlloc(io, l.path, std.heap.page_allocator, .limited(512 << 20));
        defer std.heap.page_allocator.free(bytes);
        const info = try wav.parse(bytes);
        if (info.sample_rate != rate or info.channels != 1) return error.TrackFormatMismatch;
        var data = bytes[info.data_offset..][0..info.data_len];
        // 与上一句重叠（不应出现）时丢掉重叠的部分。
        if (start < cursor) {
            const skip = @min((cursor - start) * 2, data.len);
            data = data[skip..];
        }
        const room = (total_samples - cursor) * 2;
        const take = @min(data.len, room) & ~@as(usize, 1);
        try w.writeAll(data[0..take]);
        cursor += take / 2;
    }
    if (cursor < total_samples) try writeZeros(w, (total_samples - cursor) * 2);
    try w.flush();
}

// ───────────────────────────── 响度（C2） ─────────────────────────────

pub const Loudness = struct {
    input_i: f64,
    input_tp: f64,
    input_lra: f64,
    input_thresh: f64,
    target_offset: f64,
};

pub const AudioOptions = struct {
    /// 人声整条（单声道 WAV）：滤镜图里的 [0:a]。
    track: []const u8,
    out: []const u8,
    loudness: f64,
    true_peak: f64,
    bitrate: []const u8,
    /// 其余输入（ffmpeg 参数，例如 "-i" 路径、"-stream_loop" "-1"），依次是 [1:a]、[2:a]……
    inputs: []const []const u8 = &.{},
    /// 混音滤镜图（audio.buildGraph），最后输出 [mix]；空串表示只有人声。
    graph: []const u8 = "",
    /// 为真时不做响度处理（静音草稿）。
    plain: bool = false,
};

/// ebur128（peak=true）总结里的整体响度、门限、响度范围与真峰值，记成与 loudnorm 相同的字段。
pub fn parseEbur128(stderr: []const u8) ?Loudness {
    const s = std.mem.lastIndexOf(u8, stderr, "Summary:") orelse return null;
    const rest = stderr[s..];
    const g = struct {
        fn after(text: []const u8, from: usize, key: []const u8) ?struct { v: f64, end: usize } {
            const i = std.mem.indexOfPos(u8, text, from, key) orelse return null;
            var j = i + key.len;
            while (j < text.len and text[j] == ' ') j += 1;
            var k = j;
            while (k < text.len and (std.ascii.isDigit(text[k]) or text[k] == '.' or text[k] == '-' or text[k] == '+')) k += 1;
            const v = std.fmt.parseFloat(f64, text[j..k]) catch if (std.mem.startsWith(u8, text[j..], "-inf")) -std.math.inf(f64) else return null;
            return .{ .v = v, .end = k };
        }
    };
    const i = g.after(rest, 0, "I:") orelse return null;
    const thr = g.after(rest, i.end, "Threshold:") orelse return null;
    const lra = g.after(rest, thr.end, "LRA:") orelse return null;
    const tp_at = std.mem.indexOfPos(u8, rest, lra.end, "True peak:") orelse return null;
    const tp = g.after(rest, tp_at, "Peak:") orelse return null;
    return .{ .input_i = i.v, .input_tp = tp.v, .input_lra = lra.v, .input_thresh = thr.v, .target_offset = 0 };
}

/// 混音之后两遍：先量整体响度与真峰值（ebur128，比 loudnorm 的测量快得多），再整体加一个增益到目标响度
/// （与 loudnorm 的 linear 模式相同）；加了增益真峰值会超过上限时，另加限幅器。输出 48 kHz 的 AAC（C2）。
pub fn finishAudio(arena: Allocator, io: Io, ffmpeg: []const u8, o: AudioOptions) !?Loudness {
    var inputs: std.ArrayList([]const u8) = .empty;
    try inputs.appendSlice(arena, &.{ ffmpeg, "-nostdin", "-hide_banner", "-y", "-i", o.track });
    try inputs.appendSlice(arena, o.inputs);
    const mix: []const u8 = if (o.graph.len > 0) o.graph else "[0:a]anull[mix]";
    var measured: ?Loudness = null;
    var filter: []const u8 = undefined;
    const t0 = sys.now();
    if (o.plain) {
        filter = try std.fmt.allocPrint(arena, "{s};[mix]aresample=48000[out]", .{mix});
    } else {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, inputs.items);
        try argv.appendSlice(arena, &.{ "-nostats", "-filter_complex", try std.fmt.allocPrint(arena, "{s};[mix]ebur128=peak=true:framelog=verbose[out]", .{mix}), "-map", "[out]", "-f", "null", "-" });
        const r = sys.run(arena, io, argv.items, .{ .timeout_s = 3600 });
        if (!r.ok) {
            sys.warn("声音", "响度测量失败：{s}", .{r.describe(arena)});
            return error.LoudnormFailed;
        }
        measured = parseEbur128(r.stderr) orelse return error.LoudnormFailed;
        const m = measured.?;
        if (std.math.isInf(m.input_i) or std.math.isNan(m.input_i) or m.input_i < -45) {
            // 几乎只有底噪：不做响度处理（否则会把底噪放大到目标响度）。
            sys.warn("声音", "整条声音几乎无声（{d:.1} LUFS），不做响度处理", .{m.input_i});
            filter = try std.fmt.allocPrint(arena, "{s};[mix]aresample=48000[out]", .{mix});
        } else {
            const gain = o.loudness - m.input_i;
            if (m.input_tp + gain <= o.true_peak) {
                filter = try std.fmt.allocPrint(arena, "{s};[mix]volume={d:.2}dB,aresample=48000[out]", .{ mix, gain });
            } else {
                // 限幅器按采样峰值限，留 0.5 dB 给采样点之间的峰值。
                const limit = std.math.clamp(std.math.pow(f64, 10, (o.true_peak - 0.5) / 20), 0.0625, 1);
                filter = try std.fmt.allocPrint(arena, "{s};[mix]volume={d:.2}dB,alimiter=limit={d:.4}:level=false:latency=true:attack=5:release=50,aresample=48000[out]", .{ mix, gain, limit });
            }
        }
    }
    const t1 = sys.now();
    const tmp = try std.fmt.allocPrint(arena, "{s}.part.m4a", .{o.out});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, inputs.items);
    try argv.appendSlice(arena, &.{ "-loglevel", "error", "-filter_complex", filter, "-map", "[out]", "-c:a", "aac", "-b:a", o.bitrate, "-ar", "48000", "-ac", "2", tmp });
    const r = sys.run(arena, io, argv.items, .{ .timeout_s = 3600 });
    if (!r.ok) {
        sys.warn("声音", "声音编码失败：{s}", .{r.describe(arena)});
        return error.AudioEncodeFailed;
    }
    try sys.rename(io, tmp, o.out);
    if (measured) |m| sys.log("声音", "响度 {d:.1} LUFS、真峰值 {d:.1} dBTP，增益 {d:.1} dB；测量 {d:.1} 秒，混音与编码 {d:.1} 秒", .{ m.input_i, m.input_tp, o.loudness - m.input_i, t1 - t0, sys.now() - t1 });
    return measured;
}

// ───────────────────────────── 拼接与封装（C1、C3、C4） ─────────────────────────────

/// 各段参数一致，拼接时不重新编码（C1）。
pub fn concat(arena: Allocator, io: Io, ffmpeg: []const u8, clips: []const []const u8, list_path: []const u8, out: []const u8) !void {
    var list: std.ArrayList(u8) = .empty;
    for (clips) |c| {
        const escaped = try std.mem.replaceOwned(u8, arena, c, "'", "'\\''");
        try list.print(arena, "file '{s}'\n", .{escaped});
    }
    try sys.writeAtomic(io, arena, list_path, list.items);
    const tmp = try std.fmt.allocPrint(arena, "{s}.part.mp4", .{out});
    const r = sys.run(arena, io, &.{ ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i", list_path, "-c", "copy", "-f", "mp4", tmp }, .{ .timeout_s = 3600 });
    if (!r.ok) {
        sys.warn("合成", "拼接失败：{s}", .{r.describe(arena)});
        return error.ConcatFailed;
    }
    try sys.rename(io, tmp, out);
}

pub const Chapter = struct { title: []const u8, start: f64, end: f64 };

fn metaEscape(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '=', ';', '#', '\\' => {
                try out.append(arena, '\\');
                try out.append(arena, c);
            },
            '\n' => try out.appendSlice(arena, "\\\n"),
            else => try out.append(arena, c),
        }
    }
    return out.items;
}

pub const Meta = struct {
    title: []const u8,
    date: []const u8,
    comment: []const u8,
    description: []const u8,
    chapters: []const Chapter,
};

/// ffmpeg 的元数据文件：标题、日期、人工智能生成说明与章节（C4、J7）。
pub fn metadataFile(arena: Allocator, m: Meta) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, ";FFMETADATA1\n");
    try out.print(arena, "title={s}\n", .{try metaEscape(arena, m.title)});
    try out.print(arena, "date={s}\n", .{try metaEscape(arena, m.date)});
    try out.print(arena, "comment={s}\n", .{try metaEscape(arena, m.comment)});
    try out.print(arena, "description={s}\n", .{try metaEscape(arena, m.description)});
    for (m.chapters) |c| {
        try out.appendSlice(arena, "[CHAPTER]\nTIMEBASE=1/1000\n");
        try out.print(arena, "START={d}\nEND={d}\ntitle={s}\n", .{ @as(u64, @intFromFloat(@round(c.start * 1000))), @as(u64, @intFromFloat(@round(c.end * 1000))), try metaEscape(arena, c.title) });
    }
    return out.items;
}

/// 画面、声音、元数据封装成 MP4（C3），moov 放在前面。
pub fn mux(arena: Allocator, io: Io, ffmpeg: []const u8, video: []const u8, audio: []const u8, meta_path: []const u8, out: []const u8) !void {
    const tmp = try std.fmt.allocPrint(arena, "{s}.part.mp4", .{out});
    const r = sys.run(arena, io, &.{
        ffmpeg,            "-nostdin",     "-loglevel", "error", "-y",            "-i", video,           "-i", audio, "-f",   "ffmetadata", "-i",        meta_path,
        "-map",            "0:v:0",        "-map",      "1:a:0", "-map_metadata", "2",  "-map_chapters", "2",  "-c",  "copy", "-shortest",  "-movflags", "+faststart",
        "-metadata:s:a:0", "language=chi", "-f",        "mp4",   tmp,
    }, .{ .timeout_s = 3600 });
    if (!r.ok) {
        sys.warn("合成", "封装失败：{s}", .{r.describe(arena)});
        return error.MuxFailed;
    }
    try sys.rename(io, tmp, out);
}

/// `00:00 片头` 一行一章（C4）。
pub fn chaptersText(arena: Allocator, chapters: []const Chapter) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (chapters) |c| try out.print(arena, "{s} {s}\n", .{ common.clock(arena, c.start), c.title });
    return out.items;
}

test "整条声音：补静音、按时间线放、长度对齐" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // 一句 0.5 秒的“声音”（全是 1），放在 0.25 秒处。
    const n: usize = 12000;
    const clip = try arena.alloc(u8, 44 + n * 2);
    var w: Io.Writer = .fixed(clip[0..44]);
    try wav.writeHeader(&w, 24000, 1, @intCast(n * 2));
    var i: usize = 0;
    while (i < n) : (i += 1) std.mem.writeInt(i16, clip[44 + i * 2 ..][0..2], 1, .little);
    const clip_path = try std.fs.path.join(arena, &.{ dir, "a.wav" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = clip_path, .data = clip });
    const out = try std.fs.path.join(arena, &.{ dir, "track.wav" });
    try buildTrack(io, out, &.{.{ .path = clip_path, .start = 0.25 }}, 1.0, 24000);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, out, arena, .limited(1 << 20));
    const info = try wav.parse(bytes);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), info.duration(), 1e-9);
    const data = bytes[info.data_offset..];
    try std.testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, data[(6000 - 1) * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(i16, 1), std.mem.readInt(i16, data[6000 * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, data[18000 * 2 ..][0..2], .little));
}

test "ebur128 的总结" {
    const log =
        \\[Parsed_ebur128_0 @ 0x1] Summary:
        \\
        \\  Integrated loudness:
        \\    I:         -16.2 LUFS
        \\    Threshold: -26.5 LUFS
        \\
        \\  Loudness range:
        \\    LRA:         4.1 LU
        \\    Threshold: -36.4 LUFS
        \\    LRA low:   -19.4 LUFS
        \\    LRA high:  -15.3 LUFS
        \\
        \\  True peak:
        \\    Peak:       -4.0 dBFS
    ;
    const m = parseEbur128(log).?;
    try std.testing.expectEqual(@as(f64, -16.2), m.input_i);
    try std.testing.expectEqual(@as(f64, -26.5), m.input_thresh);
    try std.testing.expectEqual(@as(f64, 4.1), m.input_lra);
    try std.testing.expectEqual(@as(f64, -4.0), m.input_tp);
}

test "元数据转义与章节清单" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try metadataFile(arena, .{ .title = "a=b", .date = "2026-12-16", .comment = "本节目由人工智能生成", .description = "", .chapters = &.{.{ .title = "片头", .start = 0, .end = 8.5 }} });
    try std.testing.expect(std.mem.indexOf(u8, m, "title=a\\=b") != null);
    try std.testing.expect(std.mem.indexOf(u8, m, "END=8500") != null);
    const t = try chaptersText(arena, &.{ .{ .title = "片头", .start = 0, .end = 8 }, .{ .title = "要闻", .start = 65.2, .end = 100 } });
    try std.testing.expectEqualStrings("00:00 片头\n01:05 要闻\n", t);
}
