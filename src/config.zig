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
};

pub const Pair = struct { role: []const u8, voice: []const u8, chars_per_second: f64 = 4.0, speed: f64 = 1.0 };

pub const Entry = struct { text: []const u8, speech: []const u8, check: bool = false };

pub const Pauses = struct {
    sentence: f64 = 0.25,
    item: f64 = 0.8,
    part: f64 = 1.2,
    /// 画面开头留白，避免一切换就开口。
    lead: f64 = 0.15,
};

pub const Video = struct {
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
    /// 背景音乐（C2 留出的接口，第一版不用）：音频文件路径，空串表示没有。
    music: []const u8 = "",
    music_gain_db: f64 = -24,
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
    loudness_tolerance: f64 = 1.5,
    max_subtitle_chars: u32 = 18,
    min_subtitle_seconds: f64 = 1.0,
};

pub const Config = struct {
    speech: Speech = .{},
    lexicon: []const Entry = &.{},
    pauses: Pauses = .{},
    video: Video = .{},
    paths: Paths = .{},
    check: Check = .{},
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
    return json.parseFromValueLeaky(Config, arena, merged, .{ .ignore_unknown_fields = false }) catch |e| {
        problems.add("配置有误（{s}）：请对照 config/zhenzhen.json 检查键名与类型", .{@errorName(e)});
        return error.BadConfig;
    };
}

/// 去掉了的配置项给出明白的说法（否则只会报 UnknownField）。
fn checkRemoved(merged: json.Value, problems: *common.Problems) LoadError!void {
    const sp = switch (merged) {
        .object => |o| o.get("speech") orelse return,
        else => return,
    };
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
    try checkRemoved(m, &problems);
    const env: Env = .{ .root = "/r", .home = "/h", .user_home = "/u" };
    try std.testing.expectEqualStrings("/h/tts", expand(arena, env, "$ZZ_HOME/tts"));
    try std.testing.expectEqualStrings("/u/x", expand(arena, env, "~/x"));
}
