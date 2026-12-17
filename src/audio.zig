//! 声音（H1～H5）：音乐库与选曲、人声处理、底噪与混音（侧链闪避）；最后的响度（先量后加增益）与 AAC 在 encode.zig。
//!
//! - 选曲 `select`：读音乐库的 music.json，按用途、日期与节目选定，给出片尾说明的文字。不碰画面与声音，
//!   画面渲染之前就能调（片尾要列出用到的曲目）。
//! - 放置 `place`：纯函数。由各画面的起点、模板与第一句开口的时间排出片头曲、转场音效、铺底与片尾曲的位置。
//! - 混音 `mix`：人声逐句处理（缓存）、按时间线拼成整条；音乐按放置铺好，经侧链压在人声下；再铺一层底噪。
//!   缓存键包含句子、时间线、选曲与全部参数，改了音乐或参数只重做声音（W3）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const encode = @import("encode.zig");
const storyboard = @import("storyboard.zig");
const sys = @import("sys.zig");
const wav = @import("wav.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

// ───────────────────────────── 音乐库（H1） ─────────────────────────────

/// 用途：片头曲、转场音效、铺底、片尾曲。
pub const Use = enum { theme, sting, bed, outro };

pub fn useLabel(u: Use) []const u8 {
    return switch (u) {
        .theme => "片头曲",
        .sting => "转场音效",
        .bed => "铺底音乐",
        .outro => "片尾曲",
    };
}

pub const Track = struct {
    /// 音频文件的绝对路径（WAV、FLAC 等 ffmpeg 读得了的格式）。
    file: []const u8,
    use: Use,
    title: []const u8,
    author: []const u8 = "",
    license: []const u8 = "",
    source: []const u8 = "",
    /// 整首的响度（LUFS）。music.json 没写时混音前量一次并缓存。
    lufs: ?f64 = null,
    note: []const u8 = "",
};

pub const library_file = "music.json";

/// 读音乐库目录里的 music.json：`{"tracks": [{file, use, title, author, license, source, lufs?, note?}]}`，
/// file 是相对音乐库目录的路径。没有音乐库时返回 null；有问题的条目跳过并记警告。
pub fn loadLibrary(arena: Allocator, io: Io, dir: []const u8, warnings: *std.ArrayList([]const u8)) !?[]const Track {
    const path = try std.fs.path.join(arena, &.{ dir, library_file });
    const bytes = sys.readFile(io, arena, path, 4 << 20) catch {
        try warnings.append(arena, try std.fmt.allocPrint(arena, "没有音乐库（{s}）：成片不配音乐。格式见 docs/设计.md 第 7 节，示例曲库可用 just music 生成", .{path}));
        return null;
    };
    const v = common.parse(arena, bytes) catch |e| {
        try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s} 不是合法的 JSON（{s}）：成片不配音乐", .{ path, @errorName(e) }));
        return null;
    };
    const items = if (common.getObject(v)) |o| common.array(o, "tracks") else null;
    if (items == null) {
        try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s} 应当是 {{\"tracks\": [...]}}：成片不配音乐", .{path}));
        return null;
    }
    var out: std.ArrayList(Track) = .empty;
    for (items.?, 0..) |it, i| {
        const o = common.getObject(it) orelse {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s}：tracks[{d}] 应当是对象，已跳过", .{ path, i }));
            continue;
        };
        const file = common.str(o, "file") orelse {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s}：tracks[{d}] 缺少 file，已跳过", .{ path, i }));
            continue;
        };
        const use_s = common.str(o, "use") orelse "";
        const use = std.meta.stringToEnum(Use, use_s) orelse {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s}：tracks[{d}]（{s}）的 use 应当是 theme、sting、bed 或 outro，实际是“{s}”，已跳过", .{ path, i, file, use_s }));
            continue;
        };
        const license = std.mem.trim(u8, common.str(o, "license") orelse "", " ");
        if (license.len == 0) {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s}：tracks[{d}]（{s}）没有写许可（license），不用", .{ path, i, file }));
            continue;
        }
        const abs = if (std.fs.path.isAbsolute(file)) file else try std.fs.path.join(arena, &.{ dir, file });
        if (!sys.exists(io, abs)) {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s}：tracks[{d}] 的文件 {s} 不存在，已跳过", .{ path, i, abs }));
            continue;
        }
        try out.append(arena, .{
            .file = abs,
            .use = use,
            .title = common.str(o, "title") orelse std.fs.path.stem(file),
            .author = common.str(o, "author") orelse "",
            .license = license,
            .source = common.str(o, "source") orelse "",
            .lufs = common.num(o, "lufs"),
            .note = common.str(o, "note") orelse "",
        });
    }
    return out.items;
}

/// 2026-12-17 → 自 1970-01-01 起的天数；不是这个格式时为 null。
pub fn dayNumber(date: []const u8) ?u64 {
    if (date.len != 10 or date[4] != '-' or date[7] != '-') return null;
    const y = std.fmt.parseInt(i64, date[0..4], 10) catch return null;
    const m = std.fmt.parseInt(i64, date[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, date[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    if (days < 0) return null;
    return @intCast(days);
}

/// 从某一用途的候选里选一首：同一天、同一节目选法固定；日期每过一天轮到下一首，起点按节目与用途的散列错开。
pub fn choose(tracks: []const Track, use: Use, date: []const u8, program: []const u8) ?Track {
    var n: u64 = 0;
    for (tracks) |t| {
        if (t.use == use) n += 1;
    }
    if (n == 0) return null;
    var h = std.hash.Fnv1a_64.init();
    h.update(program);
    h.update("\x1f");
    h.update(@tagName(use));
    const day = dayNumber(date) orelse std.hash.Fnv1a_64.hash(date);
    const k = (day % n + h.final() % n) % n;
    var i: u64 = 0;
    for (tracks) |t| {
        if (t.use != use) continue;
        if (i == k) return t;
        i += 1;
    }
    return null;
}

pub const Selection = struct {
    theme: ?Track = null,
    sting: ?Track = null,
    /// 铺底：只有开了铺底（深度报告，或 audio.bed 为 on）才有。
    bed: ?Track = null,
    outro: ?Track = null,
    /// 片尾说明用的一行行文字，例如“片头曲：《晨光》，真真，自制，CC0”。
    credits: []const []const u8 = &.{},
    /// 没有音乐库、缺某种用途的曲目等（照常出片）。
    warnings: []const []const u8 = &.{},

    pub fn get(s: Selection, u: Use) ?Track {
        return switch (u) {
            .theme => s.theme,
            .sting => s.sting,
            .bed => s.bed,
            .outro => s.outro,
        };
    }
};

/// 一部片子要哪几种音乐：由分镜的画面决定（见 `wantsOf`）。
pub const Wants = struct {
    /// 有片头画面（opening）。
    theme: bool = true,
    /// 有转场画面（chapter、segment、没有文字的 anchor）。
    sting: bool = true,
    /// 有片尾画面（outro）。
    outro: bool = true,
    /// 有 chapter 画面（深度报告）：audio.bed 为 auto 时据此开铺底。
    chapters: bool = false,
};

pub fn wantsOf(scenes: []const storyboard.Scene) Wants {
    var w: Wants = .{ .theme = false, .sting = false, .outro = false };
    for (scenes, 0..) |s, i| {
        const name = s.template.name;
        if (std.mem.eql(u8, name, "chapter")) w.chapters = true;
        switch (cueOf(name, hasText(s.data)) orelse continue) {
            .theme => w.theme = true,
            .sting => w.sting = w.sting or i > 0,
            .outro => w.outro = true,
            .bed => {},
        }
    }
    return w;
}

/// 选曲（H1）。不碰画面与声音，画面渲染之前就能调：片尾说明要用 `credits`。
/// `program` 是节目名（分镜的 program，没有时用片名）；`scenes` 是分镜的画面，决定要哪几种音乐：
/// 有转场画面才选转场音效，有 chapter 画面（深度报告）才选铺底（audio.bed 可以强制开关）。
/// 没有音乐库或缺某种用途时照常返回，只记警告。
pub fn select(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, date: []const u8, program: []const u8, scenes: []const storyboard.Scene) !Selection {
    return selectFor(arena, io, cfg, env, date, program, wantsOf(scenes));
}

pub fn selectFor(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, date: []const u8, program: []const u8, wants: Wants) !Selection {
    if (cfg.audio.music_dir.len == 0) return .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    const dir = config.expand(arena, env, cfg.audio.music_dir);
    const tracks = (try loadLibrary(arena, io, dir, &warnings)) orelse return .{ .warnings = warnings.items };
    const want_bed = switch (cfg.audio.bed) {
        .auto => wants.chapters,
        .on => true,
        .off => false,
    };
    var sel: Selection = .{};
    var credits: std.ArrayList([]const u8) = .empty;
    for ([_]Use{ .theme, .sting, .bed, .outro }) |u| {
        const want = switch (u) {
            .theme => wants.theme,
            .sting => wants.sting,
            .bed => want_bed,
            .outro => wants.outro,
        };
        if (!want) continue;
        const t = choose(tracks, u, date, program) orelse {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "音乐库 {s} 里没有用途为 {s}（{s}）的曲目：这一处不配音乐", .{ dir, @tagName(u), useLabel(u) }));
            continue;
        };
        switch (u) {
            .theme => sel.theme = t,
            .sting => sel.sting = t,
            .bed => sel.bed = t,
            .outro => sel.outro = t,
        }
        try credits.append(arena, try creditLine(arena, u, t));
    }
    sel.credits = credits.items;
    sel.warnings = warnings.items;
    return sel;
}

fn creditLine(arena: Allocator, u: Use, t: Track) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}：《{s}》", .{ useLabel(u), t.title });
    if (t.author.len > 0) try out.print(arena, "，{s}", .{t.author});
    try out.print(arena, "，{s}", .{t.license});
    return out.items;
}

// ───────────────────────────── 放置（H2） ─────────────────────────────

/// 这个画面开头配什么：片头配片头曲，片尾配片尾曲，章节、段落转场与没有文字的主持卡（画成段落转场）配转场音效。
pub fn cueOf(template: []const u8, has_text: bool) ?Use {
    const eql = std.mem.eql;
    if (eql(u8, template, "opening")) return .theme;
    if (eql(u8, template, "outro")) return .outro;
    if (eql(u8, template, "chapter") or eql(u8, template, "segment")) return .sting;
    if (eql(u8, template, "anchor") and !has_text) return .sting;
    return null;
}

/// 转场画面：开头留 pauses.transition_lead，配转场音效。
pub fn isTransition(template: []const u8, has_text: bool) bool {
    return cueOf(template, has_text) == .sting;
}

/// 画面数据里有没有非空的 text（anchor 没有 text 时画成段落转场）。
pub fn hasText(data: json.Value) bool {
    const o = common.getObject(data) orelse return false;
    const t = common.str(o, "text") orelse return false;
    return std.mem.trim(u8, t, " \t\r\n").len > 0;
}

/// 一个画面在时间线上的位置与模板（由 render 从时间线与分镜取）。
pub const SceneCue = struct {
    /// 画面在全片里的起点与时长（秒）。
    start: f64,
    duration: f64,
    template: []const u8,
    /// anchor 有没有 text。
    has_text: bool = true,
    /// 第一句开口的时间（全片）；没有句子时为 null。
    voice_start: ?f64 = null,
};

/// 一首曲子的实测：整首响度（LUFS）与长度（秒）。
pub const Measured = struct { lufs: f64, seconds: f64 };

pub const Placement = struct {
    use: Use,
    file: []const u8,
    title: []const u8 = "",
    /// 在全片里的起点与长度（秒）。
    start: f64,
    duration: f64,
    /// 增益（dB）：让这首单独出现时到 audio.*_lufs。
    gain_db: f64,
    fade_in: f64,
    fade_out: f64,
    /// 铺底比曲子长时循环。
    loop: bool = false,
};

pub const PlaceInput = struct {
    sel: Selection,
    /// 选中的各曲的实测（与 sel 对应；没量出来的为 null，这一用途就不放）。
    theme: ?Measured = null,
    sting: ?Measured = null,
    bed: ?Measured = null,
    outro: ?Measured = null,
    cues: []const SceneCue,
    total: f64,
};

/// 排出各曲的位置（纯函数）：
/// - 片头曲从 0 秒开始，盖住片头画面，问候语开口后再响 theme_tail 秒，其间淡出；
/// - 转场音效比转场画面早 sting_pre 秒开始；
/// - 片尾曲从片尾画面开头开始，长出片尾时淡出到片尾；
/// - 铺底（开了才有）从片头画面之后到片尾画面之前，在每个转场处断开：转场音效之前淡出，转场画面开口时再淡入。
pub fn place(arena: Allocator, a: config.Audio, in: PlaceInput) ![]const Placement {
    var out: std.ArrayList(Placement) = .empty;
    const total = in.total;
    if (in.cues.len == 0 or total <= 0) return out.items;
    const first = in.cues[0];
    const opening = cueOf(first.template, first.has_text) == .theme;

    if (in.sel.theme) |t| if (in.theme) |m| if (opening) {
        const greet = first.voice_start orelse first.start + first.duration;
        const cut = m.seconds > greet + a.theme_tail;
        const d = @min(@min(m.seconds, greet + a.theme_tail), total);
        if (d > 0.1) try out.append(arena, .{
            .use = .theme,
            .file = t.file,
            .title = t.title,
            .start = 0,
            .duration = d,
            .gain_db = a.theme_lufs - m.lufs,
            .fade_in = @min(a.fade, d / 4),
            .fade_out = if (cut) @min(a.theme_tail, d / 2) else @min(a.fade, d / 4),
        });
    };

    // 转场处（铺底在这里断开）。
    var cuts: std.ArrayList(usize) = .empty;
    for (in.cues, 0..) |c, i| {
        if (i == 0) continue;
        if (cueOf(c.template, c.has_text) == .sting) try cuts.append(arena, i);
    }
    if (in.sel.sting) |t| if (in.sting) |m| for (cuts.items) |i| {
        const c = in.cues[i];
        const s = @max(0, c.start - a.sting_pre);
        const d = @min(m.seconds, total - s);
        if (d <= 0.05) continue;
        try out.append(arena, .{
            .use = .sting,
            .file = t.file,
            .title = t.title,
            .start = s,
            .duration = d,
            .gain_db = a.sting_lufs - m.lufs,
            .fade_in = @min(0.01, d / 4),
            .fade_out = @min(0.3, d / 4),
        });
    };

    var outro_start: f64 = total;
    for (in.cues) |c| {
        if (cueOf(c.template, c.has_text) == .outro) {
            outro_start = c.start;
            break;
        }
    }
    if (in.sel.outro) |t| if (in.outro) |m| if (outro_start < total) {
        const room = total - outro_start;
        const cut = m.seconds > room;
        const d = @min(m.seconds, room);
        if (d > 0.1) try out.append(arena, .{
            .use = .outro,
            .file = t.file,
            .title = t.title,
            .start = outro_start,
            .duration = d,
            .gain_db = a.outro_lufs - m.lufs,
            .fade_in = @min(a.fade, d / 4),
            .fade_out = if (cut) @min(2.5, d / 2) else @min(a.fade, d / 4),
        });
    };

    if (in.sel.bed) |t| if (in.bed) |m| {
        var seg_start: f64 = if (opening) first.start + first.duration else 0;
        var k: usize = 0;
        while (k <= cuts.items.len) : (k += 1) {
            const seg_end = if (k < cuts.items.len) @max(0, in.cues[cuts.items[k]].start - a.sting_pre) else outro_start;
            const d = seg_end - seg_start;
            if (d >= 2 * a.bed_fade + 1) try out.append(arena, .{
                .use = .bed,
                .file = t.file,
                .title = t.title,
                .start = seg_start,
                .duration = d,
                // 压在人声下时到 bed_lufs，停顿处高 bed_duck_db。
                .gain_db = a.bed_lufs + a.bed_duck_db - m.lufs,
                .fade_in = a.bed_fade,
                .fade_out = @min(a.bed_fade, d / 3),
                .loop = true,
            });
            if (k < cuts.items.len) {
                const c = in.cues[cuts.items[k]];
                seg_start = c.voice_start orelse c.start + c.duration;
            }
        }
    };
    return out.items;
}

// ───────────────────────────── 混音滤镜（H2、H5） ─────────────────────────────

/// 侧链的键控信号：有人声（时间线上的句子）的地方是这个电平，其余是 0。
const key_level: f64 = 0.5;
const key_rate: u32 = 8000;

/// 侧链压缩的阈值：键控信号恒定时，压低量 = (电平 − 阈值) × (1 − 1/比率)。
fn duckThreshold(duck_db: f64, ratio: f64) f64 {
    const level_db = 20 * std.math.log10(key_level);
    const t_db = level_db - duck_db / (1 - 1 / ratio);
    return std.math.clamp(std.math.pow(f64, 10, t_db / 20), 0.000976563, 1);
}

/// anoisesrc 的 amplitude（dB）与经过下面的高通、低通之后的均方根电平之间的差（dB），在远端实测标定
/// （ffmpeg 8.0，120 秒）。峰值比均方根约高 14 dB。
fn noiseOffset(color: []const u8) f64 {
    if (std.mem.eql(u8, color, "brown")) return -16.2;
    return -18.0;
}

pub fn noiseAmplitude(dbfs: f64, color: []const u8) f64 {
    return std.math.clamp(std.math.pow(f64, 10, (dbfs - noiseOffset(color)) / 20), 0.0, 1.0);
}

/// 底噪的滤镜（两个不同种子的噪声合成立体声，柔和的频带）。
fn noiseFilter(arena: Allocator, dbfs: f64, color: []const u8, total: f64) ![]const u8 {
    const c = if (std.mem.eql(u8, color, "brown")) "brown" else "pink";
    const amp = noiseAmplitude(dbfs, c);
    return std.fmt.allocPrint(arena, "anoisesrc=color={s}:amplitude={d:.6}:sample_rate=48000:seed=1217:duration={d:.3}[nl];anoisesrc=color={s}:amplitude={d:.6}:sample_rate=48000:seed=1218:duration={d:.3}[nr];[nl][nr]amerge=inputs=2,highpass=f=100,lowpass=f=5000[noise]", .{ c, amp, total, c, amp, total });
}

pub const Graph = struct {
    /// 人声（0 号输入）之后的 ffmpeg 输入参数：1 号是键控信号，其后是各曲。
    inputs: []const []const u8,
    /// 滤镜图：由 [0:a] 与其余输入做出 [mix]。
    filter: []const u8,
};

/// 混音的滤镜图：人声转立体声；音乐按放置铺好（片头曲、转场音效、片尾曲一组，铺底一组），各自经侧链压在
/// 人声下；再加底噪，四路相加（不归一）。`key` 是键控信号文件（有音乐时才用）。
pub fn buildGraph(arena: Allocator, a: config.Audio, placements: []const Placement, key: []const u8, total: f64) !Graph {
    var inputs: std.ArrayList([]const u8) = .empty;
    var f: std.ArrayList(u8) = .empty;
    try f.appendSlice(arena, "[0:a]aresample=48000,pan=stereo|c0=0.70711*c0|c1=0.70711*c0[voice]");
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(arena, "[voice]");

    if (placements.len > 0) {
        try inputs.appendSlice(arena, &.{ "-i", key });
        var fg: std.ArrayList([]const u8) = .empty;
        var bed: std.ArrayList([]const u8) = .empty;
        for (placements, 0..) |p, i| {
            if (p.loop) try inputs.appendSlice(arena, &.{ "-stream_loop", "-1" });
            try inputs.appendSlice(arena, &.{ "-i", p.file });
            const label = try std.fmt.allocPrint(arena, "[m{d}]", .{i});
            const delay: u64 = @intFromFloat(@round(@max(0, p.start) * 48000));
            try f.print(arena, ";[{d}:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,atrim=duration={d:.4},asetpts=PTS-STARTPTS,volume={d:.2}dB,afade=t=in:st=0:d={d:.3},afade=t=out:st={d:.4}:d={d:.3},adelay=delays={d}S:all=1{s}", .{ i + 2, p.duration, p.gain_db, @max(0.001, p.fade_in), @max(0, p.duration - p.fade_out), @max(0.001, p.fade_out), delay, label });
            try (if (p.use == .bed) &bed else &fg).append(arena, label);
        }
        const groups = [_]struct { labels: []const []const u8, name: []const u8, duck: f64 }{
            .{ .labels = fg.items, .name = "fg", .duck = a.duck_db },
            .{ .labels = bed.items, .name = "bed", .duck = a.bed_duck_db },
        };
        var used: usize = 0;
        for (groups) |g| {
            if (g.labels.len > 0) used += 1;
        }
        try f.print(arena, ";[1:a]aresample=48000,aformat=sample_fmts=fltp", .{});
        if (used == 2) try f.appendSlice(arena, ",asplit=2[k0][k1]") else try f.appendSlice(arena, "[k0]");
        var k: usize = 0;
        for (groups) |g| {
            if (g.labels.len == 0) continue;
            try f.appendSlice(arena, ";");
            for (g.labels) |l| try f.appendSlice(arena, l);
            if (g.labels.len > 1) {
                try f.print(arena, "amix=inputs={d}:normalize=0:duration=longest[{s}]", .{ g.labels.len, g.name });
            } else try f.print(arena, "anull[{s}]", .{g.name});
            const ratio: f64 = 20;
            try f.print(arena, ";[{s}][k{d}]sidechaincompress=threshold={d:.6}:ratio={d}:attack={d:.1}:release={d:.1}:knee=1:detection=peak:link=maximum[{s}d]", .{ g.name, k, duckThreshold(g.duck, ratio), ratio, a.duck_attack_ms, a.duck_release_ms, g.name });
            try parts.append(arena, try std.fmt.allocPrint(arena, "[{s}d]", .{g.name}));
            k += 1;
        }
    }
    if (a.noise_dbfs) |db| {
        try f.print(arena, ";{s}", .{try noiseFilter(arena, db, a.noise_color, total)});
        try parts.append(arena, "[noise]");
    }
    try f.appendSlice(arena, ";");
    for (parts.items) |p| try f.appendSlice(arena, p);
    if (parts.items.len > 1) {
        try f.print(arena, "amix=inputs={d}:normalize=0:duration=first[mix]", .{parts.items.len});
    } else try f.appendSlice(arena, "anull[mix]");
    return .{ .inputs = inputs.items, .filter = f.items };
}

/// 键控信号：时间线上有句子的地方是 key_level，其余是 0（单声道 16 位，8 kHz）。逐段写，不占内存。
pub fn writeKey(io: Io, path: []const u8, spans: []const [2]f64, total: f64) !void {
    if (std.fs.path.dirname(path)) |d| try sys.mkdirp(io, d);
    const rate: f64 = @floatFromInt(key_rate);
    const n: usize = @intFromFloat(@round(total * rate));
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [1 << 15]u8 = undefined;
    var fw = file.writer(io, &buf);
    const w = &fw.interface;
    try wav.writeHeader(w, key_rate, 1, @intCast(n * 2));
    const on: i16 = @intFromFloat(key_level * 32767);
    var cursor: usize = 0;
    for (spans) |s| {
        const a: usize = @min(n, @as(usize, @intFromFloat(@max(0, @round(s[0] * rate)))));
        const b: usize = @min(n, @as(usize, @intFromFloat(@max(0, @round(s[1] * rate)))));
        while (cursor < a) : (cursor += 1) try w.writeInt(i16, 0, .little);
        while (cursor < b) : (cursor += 1) try w.writeInt(i16, on, .little);
    }
    while (cursor < n) : (cursor += 1) try w.writeInt(i16, 0, .little);
    try w.flush();
}

// ───────────────────────────── 测量 ─────────────────────────────

/// ebur128 的总结里取整体响度（`I:`）。
pub fn parseIntegrated(stderr: []const u8) ?f64 {
    const s = std.mem.lastIndexOf(u8, stderr, "Summary:") orelse return null;
    const rest = stderr[s..];
    const i = std.mem.indexOf(u8, rest, "I:") orelse return null;
    var j = i + 2;
    while (j < rest.len and rest[j] == ' ') j += 1;
    var k = j;
    while (k < rest.len and (std.ascii.isDigit(rest[k]) or rest[k] == '.' or rest[k] == '-' or rest[k] == '+')) k += 1;
    return std.fmt.parseFloat(f64, rest[j..k]) catch null;
}

/// ffmpeg 输入信息里的 `Duration: 00:00:08.00`。
pub fn parseDuration(stderr: []const u8) ?f64 {
    const i = std.mem.indexOf(u8, stderr, "Duration: ") orelse return null;
    const s = stderr[i + 10 ..];
    if (s.len < 11 or s[2] != ':' or s[5] != ':') return null;
    const h = std.fmt.parseFloat(f64, s[0..2]) catch return null;
    const m = std.fmt.parseFloat(f64, s[3..5]) catch return null;
    var e: usize = 6;
    while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '.')) e += 1;
    const sec = std.fmt.parseFloat(f64, s[6..e]) catch return null;
    return h * 3600 + m * 60 + sec;
}

const MeasureCache = struct { lufs: f64, seconds: f64, file: []const u8 = "" };

/// 量一首曲子的整体响度与长度；按“文件路径与大小”缓存（audio.cache_dir/music）。music.json 写了响度时用写的。
pub fn measureTrack(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, t: Track) !Measured {
    const size = sys.fileSize(io, t.file) orelse return error.MusicMissing;
    const key = common.hashHex(arena, &.{ "music-v1", t.file, try std.fmt.allocPrint(arena, "{d}", .{size}) });
    const cache = try std.fmt.allocPrint(arena, "{s}/music/{s}.json", .{ config.expand(arena, env, cfg.audio.cache_dir), key });
    var m: ?Measured = null;
    if (sys.readFile(io, arena, cache, 1 << 16)) |bytes| {
        if (json.parseFromSliceLeaky(MeasureCache, arena, bytes, .{ .ignore_unknown_fields = true })) |c| {
            m = .{ .lufs = c.lufs, .seconds = c.seconds };
        } else |_| {}
    } else |_| {}
    if (m == null) {
        const r = sys.run(arena, io, &.{ cfg.paths.ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-i", t.file, "-af", "ebur128=framelog=verbose", "-f", "null", "-" }, .{ .timeout_s = 600 });
        if (!r.ok) {
            sys.warn("声音", "量不了 {s} 的响度：{s}", .{ t.file, r.describe(arena) });
            return error.MusicMeasureFailed;
        }
        const lufs = parseIntegrated(r.stderr) orelse return error.MusicMeasureFailed;
        const seconds = parseDuration(r.stderr) orelse return error.MusicMeasureFailed;
        if (std.math.isNan(lufs) or lufs < -69) return error.MusicSilent;
        m = .{ .lufs = lufs, .seconds = seconds };
        sys.writeAtomic(io, arena, cache, try common.stringify(arena, MeasureCache{ .lufs = lufs, .seconds = seconds, .file = t.file })) catch {};
    }
    if (t.lufs) |l| m.?.lufs = l;
    return m.?;
}

// ───────────────────────────── 人声处理（H3） ─────────────────────────────

/// 一个角色的处理链（ffmpeg 滤镜）：高通、去齿音、轻压缩、提亮。
pub fn fxChain(arena: Allocator, fx: config.VoiceFx) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (fx.highpass > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "highpass=f={d:.0}:poles=2", .{fx.highpass}));
    if (fx.deess > 0) try parts.append(arena, try std.fmt.allocPrint(arena, "deesser=i={d:.2}:m=0.5:f=0.5:s=o", .{std.math.clamp(fx.deess, 0, 1)}));
    if (fx.ratio > 1) {
        const thr = std.math.clamp(std.math.pow(f64, 10, fx.threshold_db / 20), 0.000976563, 1);
        try parts.append(arena, try std.fmt.allocPrint(arena, "acompressor=threshold={d:.6}:ratio={d:.2}:attack={d:.1}:release={d:.1}:makeup=1:knee=2.5:detection=rms", .{ thr, @min(fx.ratio, 20), fx.attack_ms, fx.release_ms }));
    }
    if (fx.presence_db != 0) try parts.append(arena, try std.fmt.allocPrint(arena, "equalizer=f={d:.0}:t=o:w=1:g={d:.2}", .{ fx.presence_hz, fx.presence_db }));
    if (parts.items.len == 0) return "anull";
    return std.mem.join(arena, ",", parts.items);
}

pub const VoiceLine = struct {
    /// 配音文件（24 kHz 单声道 16 位）。
    path: []const u8,
    role: []const u8,
    /// 在全片里的起止（秒）。
    start: f64,
    end: f64,
};

const FxItem = struct { src: []const u8, out: []const u8, chain: []const u8, target: f64, peak: f64 };

const FxJob = struct {
    io: Io,
    ffmpeg: []const u8,
    items: []const FxItem,
    errors: []?[]const u8,

    fn work(job: FxJob, i: usize) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        processOne(arena_state.allocator(), job.io, job.ffmpeg, job.items[i]) catch |e| {
            job.errors[i] = @errorName(e);
        };
    }
};

/// 一句：第一遍处理并量响度，第二遍处理、加增益到目标响度、限峰（补偿延迟，长度不变），写成 24 kHz 单声道 16 位。
fn processOne(arena: Allocator, io: Io, ffmpeg: []const u8, it: FxItem) !void {
    const measure = try std.fmt.allocPrint(arena, "{s},ebur128=framelog=verbose", .{it.chain});
    const r1 = sys.run(arena, io, &.{ ffmpeg, "-nostdin", "-hide_banner", "-nostats", "-i", it.src, "-af", measure, "-f", "null", "-" }, .{ .timeout_s = 300 });
    if (!r1.ok) {
        sys.warn("声音", "人声处理（量响度）失败：{s}：{s}", .{ it.src, r1.describe(arena) });
        return error.VoiceFxFailed;
    }
    // 太短或几乎无声的句子量不出响度：不加增益。
    const lufs = parseIntegrated(r1.stderr);
    const gain: f64 = if (lufs) |l| (if (std.math.isNan(l) or l < -60) 0 else std.math.clamp(it.target - l, -20, 20)) else 0;
    const limit = std.math.clamp(std.math.pow(f64, 10, it.peak / 20), 0.0625, 1);
    const apply = try std.fmt.allocPrint(arena, "{s},volume={d:.2}dB,alimiter=limit={d:.4}:level=false:latency=true:attack=5:release=50", .{ it.chain, gain, limit });
    const tmp = try std.fmt.allocPrint(arena, "{s}.part.wav", .{it.out});
    const r2 = sys.run(arena, io, &.{ ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", it.src, "-af", apply, "-c:a", "pcm_s16le", "-ar", "24000", "-ac", "1", "-f", "wav", tmp }, .{ .timeout_s = 300 });
    if (!r2.ok) {
        sys.warn("声音", "人声处理失败：{s}：{s}", .{ it.src, r2.describe(arena) });
        sys.deleteFile(io, tmp);
        return error.VoiceFxFailed;
    }
    try sys.rename(io, tmp, it.out);
}

/// 逐句做人声处理（H3），按“原句文件（路径与大小）＋参数＋目标响度”的散列缓存在 audio.cache_dir/voice，
/// 改了参数只重做受影响的句子。返回与 `lines` 一一对应的文件；处理失败的句子用原句，记一条警告。
pub fn processVoices(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, lines: []const VoiceLine, warnings: *std.ArrayList([]const u8)) ![]const []const u8 {
    const dir = try std.fmt.allocPrint(arena, "{s}/voice", .{config.expand(arena, env, cfg.audio.cache_dir)});
    try sys.mkdirp(io, dir);
    const out = try arena.alloc([]const u8, lines.len);
    var todo: std.ArrayList(FxItem) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const target = cfg.video.loudness;
    for (lines, 0..) |l, i| {
        const chain = try fxChain(arena, cfg.audio.fxFor(l.role));
        const size = sys.fileSize(io, l.path) orelse 0;
        const key = common.hashHex(arena, &.{ "voice-fx-v1", l.path, try std.fmt.allocPrint(arena, "{d}|{d:.2}|{d:.2}", .{ size, target, cfg.audio.voice_peak_db }), chain });
        out[i] = try std.fmt.allocPrint(arena, "{s}/{s}.wav", .{ dir, key });
        if (sys.exists(io, out[i]) or seen.contains(out[i])) continue;
        try seen.put(arena, out[i], {});
        try todo.append(arena, .{ .src = l.path, .out = out[i], .chain = chain, .target = target, .peak = cfg.audio.voice_peak_db });
    }
    const t0 = sys.now();
    if (todo.items.len > 0) {
        const errors = try arena.alloc(?[]const u8, todo.items.len);
        @memset(errors, null);
        const n = std.Thread.getCpuCount() catch 4;
        sys.parallelFor(n, todo.items.len, FxJob{ .io = io, .ffmpeg = cfg.paths.ffmpeg, .items = todo.items, .errors = errors }, FxJob.work);
        var failed: usize = 0;
        for (errors) |e| {
            if (e != null) failed += 1;
        }
        if (failed > 0) try warnings.append(arena, try std.fmt.allocPrint(arena, "人声处理有 {d} 句失败，用了原句（日志见标准错误）", .{failed}));
    }
    // 失败的句子（没有生成文件）退回原句。
    for (lines, 0..) |l, i| {
        if (!sys.exists(io, out[i])) out[i] = l.path;
    }
    sys.log("声音", "人声处理：{d} 句，新做 {d} 句，用时 {d:.1} 秒", .{ lines.len, todo.items.len, sys.now() - t0 });
    return out;
}

// ───────────────────────────── 整条声音 ─────────────────────────────

pub const MixInput = struct {
    lines: []const VoiceLine,
    cues: []const SceneCue,
    total: f64,
    selection: Selection,
    /// 输出目录（出片目录的 work/audio）。
    dir: []const u8,
    /// 做人声处理（H3）；草稿不做。
    voice_fx: bool,
    /// 静音草稿：不做响度处理。
    plain: bool,
    rate: u32,
};

pub const MixResult = struct {
    path: []const u8,
    loudness: ?encode.Loudness = null,
    cached: bool = false,
    placements: []const Placement = &.{},
    warnings: []const []const u8 = &.{},
};

/// 整条声音（C2、H1～H5）：人声处理 → 按时间线拼成整条 → 音乐（侧链闪避）与底噪 → 响度（先量后加增益，必要时限幅）→ AAC。
/// 结果按全部输入的散列缓存在 `dir/<键>.m4a`；放置与选曲另写进 `dir/mix.json`。
pub fn mix(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, in: MixInput) !MixResult {
    var warnings: std.ArrayList([]const u8) = .empty;
    const a = cfg.audio;
    const voices = if (in.voice_fx) try processVoices(arena, io, cfg, env, in.lines, &warnings) else blk: {
        const v = try arena.alloc([]const u8, in.lines.len);
        for (in.lines, v) |l, *x| x.* = l.path;
        break :blk v;
    };

    // 量选中的曲子；量不出来的这一用途就不放。
    var pin: PlaceInput = .{ .sel = in.selection, .cues = in.cues, .total = in.total };
    for ([_]Use{ .theme, .sting, .bed, .outro }) |u| {
        const t = in.selection.get(u) orelse continue;
        const m = measureTrack(arena, io, cfg, env, t) catch |e| {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "{s}《{s}》量不出响度与长度（{s}）：这一处不配音乐", .{ useLabel(u), t.title, @errorName(e) }));
            continue;
        };
        switch (u) {
            .theme => pin.theme = m,
            .sting => pin.sting = m,
            .bed => pin.bed = m,
            .outro => pin.outro = m,
        }
    }
    const placements = try place(arena, a, pin);
    const key_path = try std.fmt.allocPrint(arena, "{s}/key.wav", .{in.dir});
    const g = try buildGraph(arena, a, placements, key_path, in.total);

    var key_parts: std.ArrayList([]const u8) = .empty;
    try key_parts.append(arena, "mix-v2");
    for (in.lines, voices) |l, v| {
        try key_parts.append(arena, v);
        try key_parts.append(arena, try std.fmt.allocPrint(arena, "{d:.4}|{d:.4}", .{ l.start, l.end }));
    }
    for (placements) |p| try key_parts.append(arena, try std.fmt.allocPrint(arena, "{s}|{d}", .{ p.file, sys.fileSize(io, p.file) orelse 0 }));
    try key_parts.append(arena, g.filter);
    try key_parts.append(arena, try std.fmt.allocPrint(arena, "{d:.4}|{d:.1}|{d:.1}|{s}|{any}", .{ in.total, cfg.video.loudness, cfg.video.true_peak, cfg.video.audio_bitrate, in.plain }));
    const key = common.hashHex(arena, key_parts.items);
    const out_path = try std.fmt.allocPrint(arena, "{s}/{s}.m4a", .{ in.dir, key });
    const result: MixResult = .{ .path = out_path, .placements = placements, .warnings = warnings.items };

    // 放置与选曲，便于核对与试听。
    {
        const P = struct { use: []const u8, title: []const u8, file: []const u8, start: f64, end: f64, gain_db: f64, fade_in: f64, fade_out: f64, loop: bool };
        var ps: std.ArrayList(P) = .empty;
        for (placements) |p| try ps.append(arena, .{ .use = @tagName(p.use), .title = p.title, .file = p.file, .start = @round(p.start * 1000) / 1000, .end = @round((p.start + p.duration) * 1000) / 1000, .gain_db = @round(p.gain_db * 100) / 100, .fade_in = p.fade_in, .fade_out = p.fade_out, .loop = p.loop });
        sys.writeAtomic(io, arena, try std.fmt.allocPrint(arena, "{s}/mix.json", .{in.dir}), try common.stringifyPretty(arena, .{
            .audio = std.fs.path.basename(out_path),
            .credits = in.selection.credits,
            .placements = ps.items,
            .voice_fx = in.voice_fx,
            .noise_dbfs = a.noise_dbfs,
            .graph = g.filter,
        })) catch {};
    }
    if (sys.exists(io, out_path)) {
        sys.log("声音", "命中缓存", .{});
        var r = result;
        r.cached = true;
        return r;
    }

    const track = try std.fmt.allocPrint(arena, "{s}/track.wav", .{in.dir});
    var tl: std.ArrayList(encode.TrackLine) = .empty;
    var spans: std.ArrayList([2]f64) = .empty;
    for (in.lines, voices) |l, v| {
        try tl.append(arena, .{ .path = v, .start = l.start });
        try spans.append(arena, .{ l.start, l.end });
    }
    try encode.buildTrack(io, track, tl.items, in.total, in.rate);
    defer sys.deleteFile(io, track);
    if (placements.len > 0) try writeKey(io, key_path, spans.items, in.total);
    defer if (placements.len > 0) sys.deleteFile(io, key_path);
    var r = result;
    r.loudness = try encode.finishAudio(arena, io, cfg.paths.ffmpeg, .{
        .track = track,
        .out = out_path,
        .loudness = cfg.video.loudness,
        .true_peak = cfg.video.true_peak,
        .bitrate = cfg.video.audio_bitrate,
        .inputs = g.inputs,
        .graph = g.filter,
        .plain = in.plain,
    });
    sys.log("声音", "音乐 {d} 处{s}", .{ placements.len, if (a.noise_dbfs != null) "，铺了底噪" else "" });
    return r;
}

// ───────────────────────────── 测试 ─────────────────────────────

const test_tracks = [_]Track{
    .{ .file = "/m/t1.wav", .use = .theme, .title = "晨光", .author = "真真", .license = "自制，CC0" },
    .{ .file = "/m/t2.wav", .use = .theme, .title = "远帆", .author = "真真", .license = "自制，CC0" },
    .{ .file = "/m/t3.wav", .use = .theme, .title = "长风", .author = "真真", .license = "自制，CC0" },
    .{ .file = "/m/s1.wav", .use = .sting, .title = "翻页", .license = "CC0" },
};

test "选曲：同一天同一节目固定，日期轮换，缺用途为空" {
    const a = choose(&test_tracks, .theme, "2026-12-17", "晨间简报").?;
    const b = choose(&test_tracks, .theme, "2026-12-17", "晨间简报").?;
    try std.testing.expectEqualStrings(a.file, b.file);
    // 连续三天三首都轮到。
    var seen: [3]bool = .{ false, false, false };
    for ([_][]const u8{ "2026-12-17", "2026-12-18", "2026-12-19" }) |d| {
        const t = choose(&test_tracks, .theme, d, "晨间简报").?;
        for (test_tracks[0..3], 0..) |x, i| {
            if (std.mem.eql(u8, x.file, t.file)) seen[i] = true;
        }
    }
    try std.testing.expect(seen[0] and seen[1] and seen[2]);
    try std.testing.expect(!std.mem.eql(u8, choose(&test_tracks, .theme, "2026-12-17", "晨间简报").?.file, choose(&test_tracks, .theme, "2026-12-18", "晨间简报").?.file));
    try std.testing.expectEqualStrings("/m/s1.wav", choose(&test_tracks, .sting, "2026-01-01", "x").?.file);
    try std.testing.expect(choose(&test_tracks, .bed, "2026-12-17", "x") == null);
    try std.testing.expectEqual(@as(?u64, 20439), dayNumber("2025-12-17"));
    try std.testing.expectEqual(@as(?u64, 0), dayNumber("1970-01-01"));
    try std.testing.expect(dayNumber("12-17") == null);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const line = try creditLine(arena_state.allocator(), .theme, test_tracks[0]);
    try std.testing.expectEqualStrings("片头曲：《晨光》，真真，自制，CC0", line);
}

test "选曲：读音乐库、没有音乐库时照常并记警告" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env: config.Env = .{ .root = dir, .home = dir, .user_home = dir };
    var cfg: config.Config = .{};
    cfg.audio.music_dir = try std.fs.path.join(arena, &.{ dir, "music" });
    const none = try selectFor(arena, io, &cfg, env, "2026-12-17", "晨间简报", .{});
    try std.testing.expect(none.theme == null);
    try std.testing.expectEqual(@as(usize, 1), none.warnings.len);

    try sys.mkdirp(io, cfg.audio.music_dir);
    for ([_][]const u8{ "a.wav", "b.wav", "c.wav" }) |f| try sys.writeAtomic(io, arena, try std.fs.path.join(arena, &.{ cfg.audio.music_dir, f }), try wav.silence(arena, 8000, 0.1));
    try sys.writeAtomic(io, arena, try std.fs.path.join(arena, &.{ cfg.audio.music_dir, library_file }),
        \\{"tracks": [
        \\ {"file": "a.wav", "use": "theme", "title": "晨光", "author": "真真", "license": "自制，CC0"},
        \\ {"file": "b.wav", "use": "bed", "title": "静水", "license": "CC0", "lufs": -20},
        \\ {"file": "c.wav", "use": "sting", "title": "无许可"},
        \\ {"file": "d.wav", "use": "outro", "title": "缺文件", "license": "CC0"},
        \\ {"file": "a.wav", "use": "intro", "title": "错用途", "license": "CC0"}
        \\]}
    );
    const brief = try selectFor(arena, io, &cfg, env, "2026-12-17", "晨间简报", .{});
    try std.testing.expectEqualStrings("晨光", brief.theme.?.title);
    try std.testing.expect(brief.bed == null);
    try std.testing.expect(brief.sting == null and brief.outro == null);
    try std.testing.expectEqual(@as(usize, 1), brief.credits.len);
    // 无许可、缺文件、错用途各一条，缺 sting、outro 各一条。
    try std.testing.expectEqual(@as(usize, 5), brief.warnings.len);
    const deep = try selectFor(arena, io, &cfg, env, "2026-12-17", "深度报告", .{ .chapters = true });
    try std.testing.expectEqualStrings("静水", deep.bed.?.title);
    try std.testing.expectEqual(@as(?f64, -20), deep.bed.?.lufs);
    cfg.audio.bed = .off;
    try std.testing.expect((try selectFor(arena, io, &cfg, env, "2026-12-17", "深度报告", .{ .chapters = true })).bed == null);
    // 没有转场画面就不选转场音效，也不为它记警告。
    try std.testing.expectEqual(@as(usize, 4), (try selectFor(arena, io, &cfg, env, "2026-12-17", "晨间简报", .{ .sting = false })).warnings.len);
    cfg.audio.music_dir = "";
    const off = try selectFor(arena, io, &cfg, env, "2026-12-17", "深度报告", .{ .chapters = true });
    try std.testing.expectEqual(@as(usize, 0), off.warnings.len);
}

test "转场画面与配乐的位置" {
    try std.testing.expectEqual(Use.theme, cueOf("opening", true).?);
    try std.testing.expectEqual(Use.sting, cueOf("chapter", true).?);
    try std.testing.expectEqual(Use.sting, cueOf("segment", true).?);
    try std.testing.expectEqual(Use.sting, cueOf("anchor", false).?);
    try std.testing.expect(cueOf("anchor", true) == null);
    try std.testing.expect(cueOf("story", false) == null);
    try std.testing.expect(isTransition("anchor", false));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(hasText(try common.parse(arena, "{\"section\":\"要闻\",\"text\":\"一句\"}")));
    try std.testing.expect(!hasText(try common.parse(arena, "{\"section\":\"要闻\",\"text\":\"  \"}")));
    try std.testing.expect(!hasText(try common.parse(arena, "{\"section\":\"要闻\"}")));

    const cfg: config.Audio = .{};
    const cues = [_]SceneCue{
        .{ .start = 0, .duration = 8, .template = "opening", .voice_start = 3.5 },
        .{ .start = 8, .duration = 20, .template = "story", .voice_start = 8.15 },
        .{ .start = 28, .duration = 4, .template = "chapter", .voice_start = 28.7 },
        .{ .start = 32, .duration = 40, .template = "figures", .voice_start = 32.15 },
        .{ .start = 72, .duration = 3, .template = "anchor", .has_text = false, .voice_start = 72.7 },
        .{ .start = 75, .duration = 30, .template = "story", .voice_start = 75.15 },
        .{ .start = 105, .duration = 7, .template = "outro", .voice_start = 105.15 },
    };
    const sel: Selection = .{ .theme = test_tracks[0], .sting = test_tracks[3], .bed = test_tracks[1], .outro = test_tracks[2] };
    const ps = try place(arena, cfg, .{
        .sel = sel,
        .theme = .{ .lufs = -14, .seconds = 8 },
        .sting = .{ .lufs = -22, .seconds = 1.8 },
        .bed = .{ .lufs = -20, .seconds = 64 },
        .outro = .{ .lufs = -16, .seconds = 12 },
        .cues = &cues,
        .total = 112,
    });
    var theme: ?Placement = null;
    var stings: usize = 0;
    var beds: std.ArrayList(Placement) = .empty;
    var outro: ?Placement = null;
    for (ps) |p| switch (p.use) {
        .theme => theme = p,
        .sting => {
            stings += 1;
            try std.testing.expect(@abs(p.start - (28 - 0.3)) < 1e-9 or @abs(p.start - (72 - 0.3)) < 1e-9);
            try std.testing.expectApproxEqAbs(@as(f64, -20 + 22), p.gain_db, 1e-9);
        },
        .bed => try beds.append(arena, p),
        .outro => outro = p,
    };
    // 片头曲：0 秒开始，问候语（3.5 秒）之后再响 3 秒，其间淡出；单独出现时 −18 LUFS。
    try std.testing.expectEqual(@as(f64, 0), theme.?.start);
    try std.testing.expectApproxEqAbs(@as(f64, 6.5), theme.?.duration, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), theme.?.fade_out, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -4), theme.?.gain_db, 1e-9);
    try std.testing.expectEqual(@as(usize, 2), stings);
    // 片尾曲比片尾画面长：淡出到片尾。
    try std.testing.expectApproxEqAbs(@as(f64, 105), outro.?.start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 7), outro.?.duration, 1e-9);
    // 铺底三段：片头之后到第一个转场、两个转场之间、最后一个转场到片尾；在人声下 −30 LUFS。
    try std.testing.expectEqual(@as(usize, 3), beds.items.len);
    try std.testing.expectApproxEqAbs(@as(f64, 8), beds.items[0].start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 28 - 0.3), beds.items[0].start + beds.items[0].duration, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 28.7), beds.items[1].start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 105), beds.items[2].start + beds.items[2].duration, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -30 + 6 + 20), beds.items[0].gain_db, 1e-9);
    try std.testing.expect(beds.items[0].loop);

    // 没有音乐库：什么都不放。
    try std.testing.expectEqual(@as(usize, 0), (try place(arena, cfg, .{ .sel = .{}, .cues = &cues, .total = 112 })).len);
}

test "混音滤镜：侧链阈值、底噪与输入" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 键控信号 −6 dBFS、比率 20：压低 12 dB 的阈值约 −18.6 dBFS。
    try std.testing.expectApproxEqAbs(@as(f64, -18.65), 20 * std.math.log10(duckThreshold(12, 20)), 0.05);
    const cfg: config.Audio = .{};
    const only_voice = try buildGraph(arena, .{ .noise_dbfs = null }, &.{}, "/k.wav", 10);
    try std.testing.expectEqual(@as(usize, 0), only_voice.inputs.len);
    try std.testing.expect(std.mem.endsWith(u8, only_voice.filter, "[voice]anull[mix]"));
    const ps = [_]Placement{
        .{ .use = .theme, .file = "/m/t.wav", .start = 0, .duration = 6.5, .gain_db = -4, .fade_in = 0.5, .fade_out = 3 },
        .{ .use = .bed, .file = "/m/b.wav", .start = 8, .duration = 19.7, .gain_db = -4, .fade_in = 2, .fade_out = 2, .loop = true },
        .{ .use = .sting, .file = "/m/s.wav", .start = 27.7, .duration = 1.8, .gain_db = 2, .fade_in = 0.01, .fade_out = 0.3 },
    };
    const g = try buildGraph(arena, cfg, &ps, "/k.wav", 112);
    try std.testing.expectEqualStrings("-i", g.inputs[0]);
    try std.testing.expectEqualStrings("/k.wav", g.inputs[1]);
    try std.testing.expectEqualStrings("-stream_loop", g.inputs[4]);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "adelay=delays=1329600S:all=1[m2]") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "[m0][m2]amix=inputs=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "[m1]anull[bed]") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "asplit=2[k0][k1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "attack=50.0:release=400.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.filter, "anoisesrc=color=pink") != null);
    try std.testing.expect(std.mem.endsWith(u8, g.filter, "[voice][fgd][bedd][noise]amix=inputs=4:normalize=0:duration=first[mix]"));
    // 底噪的峰值约比均方根高 13 dB，要低于成片检查的静音阈值。
    const check_cfg: config.Check = .{};
    try std.testing.expect(cfg.noise_dbfs.? + 15 < check_cfg.silence_db);
}

test "人声处理链与测量结果的解析" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try fxChain(arena, .{});
    try std.testing.expect(std.mem.startsWith(u8, c, "highpass=f=70:poles=2,deesser=i=0.40"));
    try std.testing.expect(std.mem.indexOf(u8, c, "ratio=2.00") != null);
    try std.testing.expect(std.mem.endsWith(u8, c, "equalizer=f=4000:t=o:w=1:g=2.00"));
    try std.testing.expectEqualStrings("anull", try fxChain(arena, .{ .highpass = 0, .deess = 0, .ratio = 1, .presence_db = 0 }));
    const log =
        \\  Duration: 00:00:08.02, start: 0.000000, bitrate: 1536 kb/s
        \\[Parsed_ebur128_0 @ 0x1] Summary:
        \\
        \\  Integrated loudness:
        \\    I:         -21.8 LUFS
        \\    Threshold: -31.8 LUFS
    ;
    try std.testing.expectEqual(@as(?f64, -21.8), parseIntegrated(log));
    try std.testing.expectApproxEqAbs(@as(f64, 8.02), parseDuration(log).?, 1e-9);
}

test "键控信号：句子处是固定电平，其余是 0" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const p = try std.fs.path.join(arena, &.{ dir, "key.wav" });
    try writeKey(io, p, &.{ .{ 0.5, 1.0 }, .{ 1.5, 1.75 } }, 2.0);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20));
    const info = try wav.parse(bytes);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), info.duration(), 1e-9);
    const data = bytes[info.data_offset..];
    const at = struct {
        fn f(d: []const u8, t: f64) i16 {
            const i: usize = @intFromFloat(t * key_rate);
            return std.mem.readInt(i16, d[i * 2 ..][0..2], .little);
        }
    }.f;
    try std.testing.expectEqual(@as(i16, 0), at(data, 0.25));
    try std.testing.expect(at(data, 0.75) > 16000);
    try std.testing.expectEqual(@as(i16, 0), at(data, 1.25));
    try std.testing.expect(at(data, 1.6) > 16000);
    try std.testing.expectEqual(@as(i16, 0), at(data, 1.9));
}
