//! 配置：内置默认值 ← 仓库的 config/zhenzhen.json ← 用户的配置文件 ← 请求里的 `config`。
//! 后者覆盖前者（对象逐键合并，数组整个替换）。路径里的 `$ZZ_HOME`、`$ZZ_ROOT` 与开头的 `~` 会展开。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Backend = enum { local, command, external, draft };
pub const DraftKind = enum { espeak, silence };

pub const Voices = struct {
    anchor: []const u8 = "zf_001",
    narrator: []const u8 = "zm_010",
    quote: []const u8 = "zm_033",
};

pub const Rates = struct {
    anchor: f64 = 4.29,
    narrator: f64 = 4.02,
    quote: f64 = 3.79,
};

/// 各角色送给模型的语速系数（1.0 为模型的默认语速）。chars_per_second 是按这个语速实测的每秒字数。
pub const Speeds = struct {
    anchor: f64 = 1.1,
    narrator: f64 = 1.0,
    quote: f64 = 1.1,
};

pub const Speech = struct {
    /// local（默认，本机起工作进程）、command（起 `command` 给的命令）、external（调用方合成后交回）、draft。
    /// 到别的机器（ssh 到实验室 GPU 等）配音由调用方负责：写成 command，或用 external。
    backend: Backend = .local,
    /// command 后端的启动命令（参数列表，不经 shell；`$ZZ_HOME`、`$ZZ_ROOT`、`~` 会展开）。它要讲
    /// worker/run.sh 的协议；启动时另有环境变量 ZZ_WORKER、ZZ_TTS_HOME、ZZ_DEVICE、ZZ_MAX_MINUTES、
    /// ZZ_MEMORY_FRACTION。例见 examples/speech-ssh.sh。
    command: []const []const u8 = &.{},
    /// local 后端用的设备：cpu 或 cuda。
    device: []const u8 = "cpu",
    max_minutes: u32 = 30,
    memory_fraction: f64 = 0.5,
    /// 配音环境与权重所在，即工作进程的 ZZ_TTS_HOME。
    tts_home: []const u8 = "$ZZ_HOME/tts",
    /// 工作进程启动脚本。
    worker: []const u8 = "$ZZ_ROOT/worker/run.sh",
    /// 模型名，进缓存键；以工作进程就绪行报告的为准，这里只是缺省值。
    model: []const u8 = "",
    voices: Voices = .{},
    speeds: Speeds = .{},
    chars_per_second: Rates = .{},
    /// 估计时长时每句另加的秒数：模型输出的句首句尾静音与句内标点处的停顿，短句里占得多。
    line_overhead: f64 = 0.4,
    /// 额外的角色 → 音色（anchor、narrator、quote 之外）。
    extra_voices: []const Pair = &.{},
    seed: u32 = 1234,
    cache_dir: []const u8 = "$ZZ_HOME/cache/speech",
    draft: DraftKind = .espeak,
    /// 单句合成的超时（秒）；超过就当作工作进程出了问题。
    request_timeout: u32 = 120,
    /// 等待工作进程就绪的超时（秒），含连接与加载模型。
    ready_timeout: u32 = 600,
    /// 后备配音（H7）：主配音（local 或 command 后端）起不来或有句子合成不了时，整部节目改用它重配，
    /// 不混用两种声音，并记一条警告。只写要换的项；没写的（例如 seed、超时）沿用上面的。
    /// backend 不能是 draft（否则绕过 S11，读配置时就报错）。
    fallback: ?Fallback = null,
};

/// 后备配音：换掉主配音的这些项。
pub const Fallback = struct {
    backend: Backend = .local,
    command: []const []const u8 = &.{},
    device: []const u8 = "cpu",
    worker: []const u8 = "$ZZ_ROOT/worker/run.sh",
    model: []const u8 = "",
    voices: Voices = .{},
    speeds: Speeds = .{},
    chars_per_second: Rates = .{},
    extra_voices: []const Pair = &.{},
    line_overhead: ?f64 = null,
};

/// 换成后备配音之后的配音设置；没有后备时返回 null。
pub fn withFallback(sp: Speech) ?Speech {
    const f = sp.fallback orelse return null;
    var out = sp;
    out.backend = f.backend;
    out.command = f.command;
    out.device = f.device;
    out.worker = f.worker;
    out.model = f.model;
    out.voices = f.voices;
    out.speeds = f.speeds;
    out.chars_per_second = f.chars_per_second;
    out.extra_voices = f.extra_voices;
    if (f.line_overhead) |x| out.line_overhead = x;
    out.fallback = null;
    return out;
}

pub const Pair = struct { role: []const u8, voice: []const u8, chars_per_second: f64 = 4.0, speed: f64 = 1.0 };

pub const Entry = struct { text: []const u8, speech: []const u8, check: bool = false };

/// 停顿（H4）。除 lead、transition_lead 外都是两句之间的总长（上一句说完到下一句开口）；换画面时，
/// 画面的切换点落在停顿里、离下一句开口 lead（或 transition_lead、video.intro_lead）秒。分镜里每句的
/// pause 优先，不加抖动。
pub const Pauses = struct {
    /// 同一画面里句与句之间：短句、逗号或没有标点结尾时靠近下限，长句、句号问号结尾时靠近上限。
    sentence_min: f64 = 0.35,
    sentence_max: f64 = 0.5,
    /// 同一条稿件的两个画面之间。
    scene: f64 = 0.8,
    /// 条目之间（不同稿件的画面之间）。
    item: f64 = 1.0,
    /// 章节（部分）之间，配转场音效。
    part: f64 = 1.75,
    /// 引语（voice 为 quote 的句子）前后各多停的秒数。
    quote: f64 = 0.2,
    /// 每处停顿的固定抖动（±秒），按句子文字的散列算，同样的稿子每次一样。
    jitter: f64 = 0.05,
    /// 画面开头到第一句开口的留白，避免一切换就开口。
    lead: f64 = 0.15,
    /// 转场画面（chapter、segment、没有文字的 anchor）开头的留白：转场音效先响一会儿。
    transition_lead: f64 = 0.7,
    /// 片尾最后一句之后的留白，给片尾曲收尾。
    tail: f64 = 2.0,
};

/// 画面风格：flat 是报纸式的平面画法；diorama 是“纸模沙盘”（docs/三维风格/）。
pub const Look = enum { flat, diorama };

pub const Video = struct {
    /// 默认的画面风格；分镜的 look 优先。
    look: Look = .flat,
    /// auto：依次试 h264_nvenc、h264_vaapi、libx264。
    encoder: []const u8 = "auto",
    concurrency: u32 = 4,
    loudness: f64 = -16,
    true_peak: f64 = -1.5,
    ai_label: []const u8 = "本节目由人工智能生成",
    crf: u32 = 20,
    vaapi_device: []const u8 = "/dev/dri/renderD128",
    audio_bitrate: []const u8 = "192k",
    /// 每步切换时文字层淡入淡出的秒数。
    crossfade: f64 = 0.3,
    /// 缓推缓拉的幅度（1.0 为不动）。
    zoom: f64 = 1.08,
    /// 底图层比画面大多少，留给运镜（避免放大后发虚）。
    base_scale: f64 = 1.25,
    /// 把字幕烧进画面（Z1）；出片请求的 subtitles 可以逐次关掉。外挂 SRT 照出。
    subtitles: bool = true,
    /// 场间转场（Y1）；关掉时一律硬切。
    transitions: bool = true,
    /// 文字层按元素入场（Y2）；关掉时按步整页淡入（第一版的做法）。
    animate: bool = true,
    /// 主持卡估计超过这么多秒时改成“跟读”：每句一步，显示这句的要点（B4）。
    follow_after: f64 = 15,
    /// 片头画面第一句之前的留白（秒），给片头动画与片头曲（Z2）。
    intro_lead: f64 = 3.5,
};

/// 人声处理（H3）的一套参数。按角色各一套，由人试听后定下。
pub const VoiceFx = struct {
    /// 高通（Hz）：去掉低频的嗡声与喷麦。
    highpass: f64 = 70,
    /// 去齿音的强度（ffmpeg deesser 的 i，0～1，0 为不处理）。
    deess: f64 = 0.4,
    /// 轻压缩：阈值（dBFS）、比率、起压与释放（毫秒）。
    threshold_db: f64 = -24,
    ratio: f64 = 2,
    attack_ms: f64 = 10,
    release_ms: f64 = 120,
    /// 少量提亮：在 presence_hz 附近（一个八度宽）加 presence_db。
    presence_hz: f64 = 4000,
    presence_db: f64 = 2,
};

pub const VoiceFxSet = struct {
    anchor: VoiceFx = .{ .highpass = 80, .deess = 0.45, .presence_hz = 4500, .presence_db = 2 },
    narrator: VoiceFx = .{ .highpass = 70, .deess = 0.35, .presence_hz = 3500, .presence_db = 2 },
    quote: VoiceFx = .{ .highpass = 90, .deess = 0.35, .presence_hz = 3500, .presence_db = 1.5, .ratio = 2.5 },
};

pub const ExtraFx = struct { role: []const u8, fx: VoiceFx = .{} };

pub const BedMode = enum { auto, on, off };

/// 声音（H1～H5）：音乐库、混音、人声处理与底噪。
pub const Audio = struct {
    /// 音乐库目录（不进仓库），里面的 music.json 列出各曲的用途、标题、作者、许可、来源与响度。
    /// 空串表示不用音乐。
    music_dir: []const u8 = "$ZZ_HOME/music",
    /// 铺底：auto 时分镜里有 chapter 画面（深度报告）才用；on、off 强制开关。
    bed: BedMode = .auto,
    /// 各用途单独出现时的响度（LUFS）；铺底是压在人声下时的响度（短时）。
    theme_lufs: f64 = -18,
    sting_lufs: f64 = -20,
    outro_lufs: f64 = -18,
    bed_lufs: f64 = -30,
    /// 侧链闪避：人声出现时片头曲、转场音效、片尾曲压低 duck_db，铺底压低 bed_duck_db。
    duck_db: f64 = 12,
    bed_duck_db: f64 = 6,
    duck_attack_ms: f64 = 50,
    duck_release_ms: f64 = 400,
    /// 片头曲在问候语开口之后再响多久（秒），其间淡出。
    theme_tail: f64 = 3.0,
    /// 转场音效比转场画面早多少秒开始（上扬的部分落在切换点上）。
    sting_pre: f64 = 0.3,
    /// 音乐的淡入、淡出（秒）；铺底的淡入淡出更慢。
    fade: f64 = 0.5,
    bed_fade: f64 = 2.0,
    /// 室内底噪（H5）的电平（dBFS，均方根），整条声音下面都铺；null 表示不铺。
    noise_dbfs: ?f64 = -62,
    /// 底噪的颜色：pink（粉红）或 brown（褐色）。
    noise_color: []const u8 = "pink",
    /// 人声处理（H3）：草稿不做。
    voice_fx: bool = true,
    /// 人声处理后每句的峰值上限（dBFS）。每句先量响度再加增益到 video.loudness，所以句与句的响度一致。
    voice_peak_db: f64 = -2,
    voice: VoiceFxSet = .{},
    /// anchor、narrator、quote 之外的角色（与 speech.extra_voices 对应）。
    extra_voice: []const ExtraFx = &.{},
    /// 处理过的人声与音乐响度的缓存（跨片子共用，不进仓库）。
    cache_dir: []const u8 = "$ZZ_HOME/cache/audio",

    pub fn fxFor(a: Audio, role: []const u8) VoiceFx {
        if (std.mem.eql(u8, role, "anchor")) return a.voice.anchor;
        if (std.mem.eql(u8, role, "narrator")) return a.voice.narrator;
        if (std.mem.eql(u8, role, "quote")) return a.voice.quote;
        for (a.extra_voice) |e| if (std.mem.eql(u8, e.role, role)) return e.fx;
        return a.voice.anchor;
    }
};

pub const Paths = struct {
    templates: []const u8 = "$ZZ_ROOT/templates/video",
    fonts: []const u8 = "$ZZ_HOME/fonts",
    places: []const u8 = "$ZZ_ROOT/data/places.json",
    maps: []const u8 = "$ZZ_ROOT/data/map/views",
    icon: []const u8 = "$ZZ_ROOT/templates/video/icon.png",
    typst: []const u8 = "typst",
    ffmpeg: []const u8 = "ffmpeg",
    ffprobe: []const u8 = "ffprobe",
    espeak: []const u8 = "espeak-ng",
    curl: []const u8 = "curl",
};

pub const Check = struct {
    max_silence: f64 = 2.5,
    /// 低于这个电平（dBFS，逐个采样）算静音。要高于底噪（H5，约 −62 dBFS 均方根，峰值约 −49 dBFS），
    /// 否则停顿以外的断档会被底噪盖住、查不出来。
    silence_db: f64 = -40,
    loudness_tolerance: f64 = 1.5,
    max_subtitle_chars: u32 = 18,
    min_subtitle_seconds: f64 = 1.0,
};

/// 地图启用（M5、P1）：每个视野须由人对照标准地图逐项比对（`zz map-review` 出材料），确认后写进这里。
pub const Maps = struct {
    /// 视野的拼音名（`data/map/views/` 里的文件名，如 `zhongya`）→ 人确认时那份视野数据的 SHA-256
    /// （十六进制，`zz map-review` 的结果里有，也可以 `sha256sum data/map/views/<视野>.json` 自己算）。
    /// 只有散列与现在的数据一致的视野才算启用；数据一变，确认就失效。
    approved: json.ArrayHashMap([]const u8) = .{},
};

pub const Config = struct {
    speech: Speech = .{},
    lexicon: []const Entry = &.{},
    pauses: Pauses = .{},
    video: Video = .{},
    audio: Audio = .{},
    paths: Paths = .{},
    check: Check = .{},
    maps: Maps = .{},
    /// 节目名与片头片尾的固定文字（A3）。
    brand: []const u8 = "東亞視界",
    extra_places: []const Place = &.{},

    pub fn voiceFor(c: Config, role: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, role, "anchor")) return c.speech.voices.anchor;
        if (std.mem.eql(u8, role, "narrator")) return c.speech.voices.narrator;
        if (std.mem.eql(u8, role, "quote")) return c.speech.voices.quote;
        for (c.speech.extra_voices) |p| if (std.mem.eql(u8, p.role, role)) return p.voice;
        return null;
    }

    pub fn speedFor(c: Config, role: []const u8) f64 {
        if (std.mem.eql(u8, role, "anchor")) return c.speech.speeds.anchor;
        if (std.mem.eql(u8, role, "narrator")) return c.speech.speeds.narrator;
        if (std.mem.eql(u8, role, "quote")) return c.speech.speeds.quote;
        for (c.speech.extra_voices) |p| if (std.mem.eql(u8, p.role, role)) return p.speed;
        return 1.0;
    }

    pub fn rateFor(c: Config, role: []const u8) f64 {
        if (std.mem.eql(u8, role, "anchor")) return c.speech.chars_per_second.anchor;
        if (std.mem.eql(u8, role, "narrator")) return c.speech.chars_per_second.narrator;
        if (std.mem.eql(u8, role, "quote")) return c.speech.chars_per_second.quote;
        for (c.speech.extra_voices) |p| if (std.mem.eql(u8, p.role, role)) return p.chars_per_second;
        return 4.0;
    }
};

pub const Place = struct {
    id: []const u8,
    name: []const u8,
    country: []const u8,
    lon: f64,
    lat: f64,
    aliases: []const []const u8 = &.{},
    kind: []const u8 = "城市",
};

/// 运行环境：仓库根目录（模板、数据、工作进程脚本所在）与工作目录根（缓存、字体等）。
pub const Env = struct {
    root: []const u8,
    home: []const u8,
    user_home: []const u8,
};

pub fn detectEnv(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) !Env {
    const root = blk: {
        if (environ.get("ZZ_ROOT")) |r| break :blk r;
        // 可执行文件在 <root>/zig-out/bin/zz。
        const exe = std.process.executablePathAlloc(io, arena) catch break :blk ".";
        const bin = std.fs.path.dirname(exe) orelse ".";
        const out = std.fs.path.dirname(bin) orelse ".";
        break :blk std.fs.path.dirname(out) orelse ".";
    };
    const user_home = environ.get("HOME") orelse "/tmp";
    const home = environ.get("ZZ_HOME") orelse blk: {
        const xdg = environ.get("XDG_CACHE_HOME");
        break :blk if (xdg) |x| try std.fs.path.join(arena, &.{ x, "zhenzhen" }) else try std.fs.path.join(arena, &.{ user_home, ".cache", "zhenzhen" });
    };
    return .{ .root = root, .home = home, .user_home = user_home };
}

/// 展开路径里的 `$ZZ_HOME`、`$ZZ_ROOT` 与开头的 `~`。
pub fn expand(arena: Allocator, env: Env, p: []const u8) []const u8 {
    var s = p;
    if (std.mem.startsWith(u8, s, "~/")) {
        s = std.fmt.allocPrint(arena, "{s}{s}", .{ env.user_home, s[1..] }) catch s;
    }
    s = std.mem.replaceOwned(u8, arena, s, "$ZZ_HOME", env.home) catch s;
    s = std.mem.replaceOwned(u8, arena, s, "$ZZ_ROOT", env.root) catch s;
    return s;
}

/// 对象逐键合并：`over` 覆盖 `base`。
pub fn merge(arena: Allocator, base: json.Value, over: json.Value) !json.Value {
    if (base != .object or over != .object) return over;
    var out: json.ObjectMap = .empty;
    var it = base.object.iterator();
    while (it.next()) |e| try out.put(arena, e.key_ptr.*, e.value_ptr.*);
    var it2 = over.object.iterator();
    while (it2.next()) |e| {
        if (out.get(e.key_ptr.*)) |old| {
            try out.put(arena, e.key_ptr.*, try merge(arena, old, e.value_ptr.*));
        } else {
            try out.put(arena, e.key_ptr.*, e.value_ptr.*);
        }
    }
    return .{ .object = out };
}

pub const LoadError = error{ BadConfig, OutOfMemory };

/// 读入配置。`override` 是请求里的 `config` 字段（可为 null）。
pub fn load(arena: Allocator, io: Io, env: Env, environ: *const std.process.Environ.Map, override: ?json.Value, problems: *common.Problems) LoadError!Config {
    var merged: json.Value = .{ .object = .empty };
    const repo_conf = std.fs.path.join(arena, &.{ env.root, "config", "zhenzhen.json" }) catch return error.OutOfMemory;
    const user_conf = environ.get("ZZ_CONFIG") orelse (std.fs.path.join(arena, &.{ env.user_home, ".config", "zhenzhen", "config.json" }) catch return error.OutOfMemory);
    for ([_][]const u8{ repo_conf, user_conf }) |p| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4 << 20)) catch continue;
        const v = common.parse(arena, bytes) catch |e| {
            problems.add("配置文件 {s} 不是合法的 JSON：{s}", .{ p, @errorName(e) });
            return error.BadConfig;
        };
        merged = try merge(arena, merged, v);
    }
    if (override) |o| merged = try merge(arena, merged, o);
    try checkRemoved(merged, problems);
    const cfg = json.parseFromValueLeaky(Config, arena, merged, .{ .ignore_unknown_fields = false }) catch |e| {
        problems.add("配置有误（{s}）：请对照 config/zhenzhen.json 检查键名与类型", .{@errorName(e)});
        return error.BadConfig;
    };
    try checkValues(cfg, problems);
    return cfg;
}

/// 去掉了的配置项给出明白的说法（否则只会报 UnknownField）。
fn checkRemoved(merged: json.Value, problems: *common.Problems) LoadError!void {
    const top = switch (merged) {
        .object => |o| o,
        else => return,
    };
    // 第二版（H1、H4）改了的声音与停顿配置。
    if (top.get("pauses")) |pv| if (pv == .object and pv.object.get("sentence") != null) {
        problems.add("配置项 pauses.sentence 已改为 pauses.sentence_min 与 pauses.sentence_max：同一画面里的句间停顿随句长与句末标点在两者之间变（默认 0.35～0.5 秒）", .{});
        return error.BadConfig;
    };
    if (top.get("video")) |vv| if (vv == .object) for ([_][]const u8{ "music", "music_gain_db" }) |k| {
        if (vv.object.get(k) != null) {
            problems.add("配置项 video.{s} 已去掉：音乐改用音乐库，见 audio.music_dir（目录里的 music.json 列出各曲的用途与许可）与 audio.*_lufs", .{k});
            return error.BadConfig;
        }
    };
    const sp = top.get("speech") orelse return;
    if (sp != .object) return;
    const ssh_note = "到实验室 GPU 配音改由调用方负责：用 speech.backend = \"command\" 加 speech.command（例见 examples/speech-ssh.sh），或 external 后端";
    for ([_][]const u8{ "hosts", "min_free_mib", "max_utilization" }) |k| {
        if (sp.object.get(k) != null) {
            problems.add("配置项 speech.{s} 已去掉：{s}", .{ k, ssh_note });
            return error.BadConfig;
        }
    }
    if (sp.object.get("local_device") != null) {
        problems.add("配置项 speech.local_device 已改名为 speech.device", .{});
        return error.BadConfig;
    }
    if (sp.object.get("backend")) |b| if (b == .string and std.mem.eql(u8, b.string, "ssh")) {
        problems.add("speech.backend 不再有 ssh：{s}", .{ssh_note});
        return error.BadConfig;
    };
}

/// 取值上的检查：键名与类型都对，但这么配不能用。
fn checkValues(c: Config, problems: *common.Problems) LoadError!void {
    // 后备配音不能是草稿：草稿只是占位，不算配好音。主配音一出错就退到草稿，等于绕过了“配音没做完就不出片”（S11）。
    if (c.speech.fallback) |f| if (f.backend == .draft) {
        problems.add("speech.fallback.backend 不能是 draft：后备配音要是真能出声的后端（local 或 command），草稿只是占位，主配音一出错就退到草稿会绕过“配音没做完就不出片”的规则（S11）", .{});
        return error.BadConfig;
    };
}

test "合并与展开" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try common.parse(arena, "{\"speech\":{\"command\":[\"a\"],\"seed\":1},\"brand\":\"x\"}");
    const b = try common.parse(arena, "{\"speech\":{\"seed\":2}}");
    const m = try merge(arena, a, b);
    const c = try json.parseFromValueLeaky(Config, arena, m, .{});
    try std.testing.expectEqual(@as(u32, 2), c.speech.seed);
    try std.testing.expectEqualStrings("a", c.speech.command[0]);
    var problems = common.Problems.init(arena);
    try std.testing.expectError(error.BadConfig, checkRemoved(try common.parse(arena, "{\"speech\":{\"hosts\":[\"a\"]}}"), &problems));
    try std.testing.expectError(error.BadConfig, checkRemoved(try common.parse(arena, "{\"speech\":{\"backend\":\"ssh\"}}"), &problems));
    try std.testing.expectError(error.BadConfig, checkRemoved(try common.parse(arena, "{\"pauses\":{\"sentence\":0.3}}"), &problems));
    try std.testing.expectError(error.BadConfig, checkRemoved(try common.parse(arena, "{\"video\":{\"music\":\"a.mp3\"}}"), &problems));
    const d = try json.parseFromValueLeaky(Config, arena, try common.parse(arena, "{\"audio\":{\"bed\":\"on\",\"extra_voice\":[{\"role\":\"guest\",\"fx\":{\"presence_db\":3}}]}}"), .{});
    try std.testing.expectEqual(BedMode.on, d.audio.bed);
    try std.testing.expectEqual(@as(f64, 3), d.audio.fxFor("guest").presence_db);
    try std.testing.expectEqual(@as(f64, 80), d.audio.fxFor("anchor").highpass);
    try checkRemoved(m, &problems);
    const env: Env = .{ .root = "/r", .home = "/h", .user_home = "/u" };
    try std.testing.expectEqualStrings("/h/tts", expand(arena, env, "$ZZ_HOME/tts"));
    try std.testing.expectEqualStrings("/u/x", expand(arena, env, "~/x"));
}

test "后备配音不能是草稿" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = common.Problems.init(arena);
    const bad = try json.parseFromValueLeaky(Config, arena, try common.parse(arena, "{\"speech\":{\"fallback\":{\"backend\":\"draft\"}}}"), .{});
    try std.testing.expectError(error.BadConfig, checkValues(bad, &problems));
    try std.testing.expect(std.mem.indexOf(u8, problems.slice()[0], "speech.fallback.backend 不能是 draft") != null);
    // 没有后备、主配音用草稿、后备用别的后端，都行。
    for ([_][]const u8{
        "{}",
        "{\"speech\":{\"backend\":\"draft\",\"fallback\":{\"backend\":\"local\"}}}",
        "{\"speech\":{\"fallback\":{\"backend\":\"command\",\"command\":[\"x\"]}}}",
    }) |s| {
        problems = common.Problems.init(arena);
        try checkValues(try json.parseFromValueLeaky(Config, arena, try common.parse(arena, s), .{}), &problems);
        try std.testing.expect(problems.ok());
    }
}

test "地图确认：视野名 → 散列，逐层合并" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 默认没有任何确认。
    const d = try json.parseFromValueLeaky(Config, arena, try common.parse(arena, "{}"), .{});
    try std.testing.expectEqual(@as(usize, 0), d.maps.approved.map.count());
    // 仓库配置确认了一个，用户配置再加一个：两个都在。
    const a = try common.parse(arena, "{\"maps\":{\"approved\":{\"zhongguo\":\"aa\"}}}");
    const b = try common.parse(arena, "{\"maps\":{\"approved\":{\"zhongya\":\"bb\"}}}");
    const c = try json.parseFromValueLeaky(Config, arena, try merge(arena, a, b), .{});
    try std.testing.expectEqualStrings("aa", c.maps.approved.map.get("zhongguo").?);
    try std.testing.expectEqualStrings("bb", c.maps.approved.map.get("zhongya").?);
    // 写错键名照样报错。
    const bad = try common.parse(arena, "{\"maps\":{\"approve\":{}}}");
    try std.testing.expectError(error.UnknownField, json.parseFromValueLeaky(Config, arena, bad, .{ .ignore_unknown_fields = false }));
}
