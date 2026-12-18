//! 配音接口（S3～S13）。
//!
//! 四种后端：
//! - `local`（默认）：在运行 zz 的机器上直接起工作进程（worker/run.sh），用处理器或本机显卡；
//! - `command`：起调用方给的命令（`speech.command`）。它讲与 worker/run.sh 相同的按行 JSON 协议
//!   （docs/设计.md 4.2）；到别的机器（例如 ssh 到实验室 GPU）、选卡，都写在这条命令里，zz 不管；
//! - `external`：zz 不合成，只列出缺哪几句（`pending`），由调用方自己的函数合成后用 `import-speech`
//!   交回，再原样重跑；
//! - `draft`：espeak-ng 或静音。
//! 所有音频校验时长与采样率后按“模型、音色、语速、种子、配音文字”的散列缓存（S10）。
//!
//! 工作进程在就绪行里报 `window`（可以同时在途的请求数，缺省 1）时，一次发这么多条，回复按 id 对上
//! （同批生成的服务回复的先后与请求不同）；报 `"speed": false`（模型不能调语速）时，语速由 zz 对录音做
//! 保持音高的变速（ffmpeg atempo）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const sys = @import("sys.zig");
const wav = @import("wav.zig");
const utf8 = @import("utf8.zig");
const subtitle = @import("subtitle.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// 整条声音的采样率；采样率不同的配音存进缓存时统一转换。
pub const track_rate: u32 = 24000;

pub const Request = struct {
    id: []const u8,
    /// 配音文字（读法处理之后）。
    text: []const u8,
    voice: []const u8,
    /// 角色（anchor、narrator、quote……），只用来告诉调用方；缓存键不含它。
    role: []const u8 = "",
    speed: f64 = 1.0,
    /// 静音草稿按这个语速估计时长。
    chars_per_second: f64 = 4.0,
};

/// external 后端交给调用方合成的一句。合成后连同音频文件交回 import-speech（多出的字段不碍事）。
pub const Pending = struct {
    id: []const u8,
    /// 配音文字（读法处理之后，可能带拼音标注 `[行](hang2)`）。交回时原样带上。
    text: []const u8,
    /// 去掉拼音标注的配音文字，给认不得标注的模型用。
    plain: []const u8,
    voice: []const u8,
    role: []const u8,
    speed: f64,
    seed: u32,
};

/// import-speech 的一项。
pub const Import = struct {
    id: []const u8 = "",
    text: []const u8,
    voice: []const u8,
    /// 不给时按音色（或角色）的默认语速。
    speed: ?f64 = null,
    seed: ?u32 = null,
    /// 音频文件：WAV 最好；ffmpeg 读得了的格式都行。
    file: []const u8,
    /// 逐字时间戳（可选）：与 text 的非空白字符一一对应，或与 plain 的非空白字符一一对应。
    chars: ?[]const subtitle.CharTime = null,
};

pub const Clip = struct {
    path: []const u8,
    duration: f64,
    chars: []const subtitle.CharTime = &.{},
    cached: bool = false,
};

pub const Stats = struct {
    requested: usize = 0,
    cached: usize = 0,
    synthesized: usize = 0,
    backend: []const u8 = "",
    /// 工作进程在哪台机器上（就绪行里的 host；没报时 local 写“本机”，command 写命令名）。
    host: ?[]const u8 = null,
    model: ?[]const u8 = null,
    device: ?[]const u8 = null,
    seconds: f64 = 0,
    load_seconds: ?f64 = null,
};

pub const Error = error{ SpeechUnavailable, OutOfMemory };

const CacheMeta = struct {
    duration: f64,
    sample_rate: u32,
    voice: []const u8,
    speed: f64,
    text: []const u8,
    model: []const u8,
    host: ?[]const u8 = null,
    chars: []const subtitle.CharTime = &.{},
    /// 实际送去合成的文字（工作进程改写过时，例如拼音标注换成同音字）。
    said: ?[]const u8 = null,
};

pub const Engine = struct {
    arena: Allocator,
    io: Io,
    cfg: *const config.Config,
    env: config.Env,
    backend: config.Backend,
    draft_kind: config.DraftKind,
    cache_dir: []const u8,
    /// 工作进程标准错误的去处。
    log_path: []const u8,
    /// 本地起工作进程时继承的环境变量。
    environ: ?*const std.process.Environ.Map = null,
    /// 为真时不查缓存（健康检查要真的合成一句）。
    no_cache: bool = false,
    stats: Stats = .{},
    /// 最近一次工作进程没有就绪的原因（就绪行里的 error）。
    start_error: []const u8 = "",
    /// external 后端：等调用方合成的句子。
    pending: std.ArrayList(Pending) = .empty,

    pub fn init(arena: Allocator, io: Io, cfg: *const config.Config, env: config.Env, backend: config.Backend, log_path: []const u8) Engine {
        return .{
            .arena = arena,
            .io = io,
            .cfg = cfg,
            .env = env,
            .backend = backend,
            .draft_kind = cfg.speech.draft,
            .cache_dir = config.expand(arena, env, cfg.speech.cache_dir),
            .log_path = log_path,
        };
    }

    /// 缓存的名字空间：正式配音用模型名，草稿用 draft-espeak / draft-silence。
    pub fn namespace(self: *const Engine) []const u8 {
        return switch (self.backend) {
            .draft => if (self.draft_kind == .espeak) "draft-espeak" else "draft-silence",
            else => if (self.cfg.speech.model.len > 0) self.cfg.speech.model else "default",
        };
    }

    pub fn key(self: *const Engine, req: Request) []const u8 {
        const speed = std.fmt.allocPrint(self.arena, "{d:.3}", .{req.speed}) catch "1";
        const seed = std.fmt.allocPrint(self.arena, "{d}", .{self.cfg.speech.seed}) catch "0";
        return common.hashHex(self.arena, &.{ self.namespace(), req.voice, speed, seed, req.text });
    }

    fn paths(self: *const Engine, req: Request) struct { wav: []const u8, meta: []const u8 } {
        const k = self.key(req);
        const dir = std.fs.path.join(self.arena, &.{ self.cache_dir, self.namespace() }) catch self.cache_dir;
        return .{
            .wav = std.fmt.allocPrint(self.arena, "{s}/{s}.wav", .{ dir, k }) catch "",
            .meta = std.fmt.allocPrint(self.arena, "{s}/{s}.json", .{ dir, k }) catch "",
        };
    }

    /// 查缓存。
    pub fn lookup(self: *Engine, req: Request) ?Clip {
        const p = self.paths(req);
        if (!sys.exists(self.io, p.wav)) return null;
        const bytes = sys.readFile(self.io, self.arena, p.meta, 16 << 20) catch return null;
        const meta = json.parseFromSliceLeaky(CacheMeta, self.arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
        return .{ .path = p.wav, .duration = meta.duration, .chars = meta.chars, .cached = true };
    }

    /// 合成全部请求；已缓存的不再合成。`out` 与 `reqs` 一一对应。
    pub fn synthesize(self: *Engine, reqs: []const Request, out: []?Clip, problems: *common.Problems) Error!void {
        const t0 = sys.now();
        defer self.stats.seconds = sys.now() - t0;
        self.stats.requested = reqs.len;
        self.stats.backend = @tagName(self.backend);
        if (self.backend == .draft and self.draft_kind == .espeak) {
            // 先确认 espeak-ng 在不在：缓存按草稿种类分开存，查缓存之前就要定下来。
            const r = sys.run(self.arena, self.io, &.{ self.cfg.paths.espeak, "--version" }, .{ .timeout_s = 10 });
            if (!r.ok) {
                sys.warn("配音", "espeak-ng 不可用（{s}），改用静音草稿", .{r.describe(self.arena)});
                self.draft_kind = .silence;
            }
        }
        self.stats.model = self.namespace();
        var pending: std.ArrayList(usize) = .empty;
        for (reqs, 0..) |r, i| {
            if (if (self.no_cache) null else self.lookup(r)) |c| {
                out[i] = c;
                self.stats.cached += 1;
            } else {
                out[i] = null;
                try pending.append(self.arena, i);
            }
        }
        if (pending.items.len == 0) {
            sys.log("配音", "全部 {d} 句命中缓存", .{reqs.len});
            return;
        }
        sys.log("配音", "共 {d} 句，缓存命中 {d} 句，待合成 {d} 句（{s}）", .{ reqs.len, self.stats.cached, pending.items.len, @tagName(self.backend) });
        switch (self.backend) {
            .draft => try self.draft(reqs, pending.items, out, problems),
            .external => {
                for (pending.items) |i| {
                    const r = reqs[i];
                    try self.pending.append(self.arena, .{ .id = r.id, .text = r.text, .plain = utf8.stripMarks(self.arena, r.text), .voice = r.voice, .role = r.role, .speed = r.speed, .seed = self.cfg.speech.seed });
                }
                problems.add("还有 {d} 句等调用方配音（external 后端）：按 pending 逐句合成，用 import-speech 交回，再原样重跑", .{pending.items.len});
                return error.SpeechUnavailable;
            },
            .local, .command => {
                self.start_error = "";
                var session = Session.start(self) catch |e| {
                    problems.add("配音工作进程（{s}）启动失败：{s}（日志：{s}）", .{ @tagName(self.backend), if (self.start_error.len > 0) self.start_error else @errorName(e), self.log_path });
                    return error.SpeechUnavailable;
                };
                defer session.close();
                _ = self.runSession(&session, reqs, pending.items, out, problems);
                const missing = countMissing(out);
                if (missing > 0) {
                    problems.add("还有 {d} 句没有配音；已合成的都在缓存里，原样重跑只补缺的", .{missing});
                    return error.SpeechUnavailable;
                }
            },
        }
    }

    fn countMissing(out: []const ?Clip) usize {
        var n: usize = 0;
        for (out) |c| {
            if (c == null) n += 1;
        }
        return n;
    }

    /// 在一个会话里合成；返回处理完的个数（遇到会话错误就停）。工作进程报了 window 时一次发这么多条，
    /// 回复按 id 对上。
    fn runSession(self: *Engine, s: *Session, reqs: []const Request, todo: []const usize, out: []?Clip, problems: *common.Problems) usize {
        self.stats.host = s.host;
        self.stats.model = s.model;
        self.stats.device = s.device;
        self.stats.load_seconds = s.load_seconds;
        const a = self.arena;
        const window = @max(1, s.window);
        var wire = std.StringHashMap(usize).init(a);
        var next: usize = 0;
        var finished: usize = 0;
        var last_report = sys.now();
        while (finished < todo.len) {
            while (next < todo.len and next - finished < window) : (next += 1) {
                const i = todo[next];
                // 线上的 id 要唯一（同一句话可能出现两次）：重了就加上序号。
                var id = reqs[i].id;
                if (id.len == 0 or wire.contains(id)) id = std.fmt.allocPrint(a, "{s}#{d}", .{ reqs[i].id, i }) catch return finished;
                wire.put(id, i) catch return finished;
                s.send(id, reqs[i]) catch |e| {
                    problems.add("{s}：会话中断（{s}）", .{ s.host, @errorName(e) });
                    return finished;
                };
            }
            const r = s.receive() catch |e| {
                problems.add("{s}：会话中断（{s}）", .{ s.host, @errorName(e) });
                return finished;
            };
            const i = wire.get(r.id) orelse {
                problems.add("{s}：回复的 id“{s}”不是发出去的请求", .{ s.host, r.id });
                return finished;
            };
            _ = wire.remove(r.id);
            finished += 1;
            const req = reqs[i];
            switch (r.result) {
                // 这一句本身合成不了（工作进程回了 ok=false）：记下问题，接着做别的。
                .rejected => |why| problems.add("配音“{s}”合成失败：{s}", .{ req.id, why }),
                .ok => |got| {
                    out[i] = self.store(req, got, s.host, if (s.speed_ok) null else req.speed) catch |e| {
                        problems.add("配音“{s}”的音频不合格：{s}", .{ req.id, @errorName(e) });
                        continue;
                    };
                    self.stats.synthesized += 1;
                },
            }
            if (sys.now() - last_report >= 60) {
                last_report = sys.now();
                sys.log("配音", "已合成 {d}/{d} 句（{s}）", .{ finished, todo.len, s.host });
            }
        }
        return finished;
    }

    /// 校验并写进缓存（S4：取回本机、校验时长与采样率）。`tempo` 不为空时（模型不能调语速）在这里
    /// 做保持音高的变速。
    fn store(self: *Engine, req: Request, got: Got, host: []const u8, tempo: ?f64) !Clip {
        const info = try wav.parse(got.audio);
        if (info.sample_rate != got.sample_rate) return error.SampleRateMismatch;
        if (@abs(info.duration() - got.duration) > 0.05) return error.DurationMismatch;
        if (info.duration() < 0.05) return error.EmptyAudio;
        const p = self.paths(req);
        if (std.fs.path.dirname(p.wav)) |d| try sys.mkdirp(self.io, d);
        var duration = info.duration();
        const stretch: ?f64 = if (tempo) |t| (if (@abs(t - 1.0) > 0.0005) t else null) else null;
        var chars = got.chars;
        if (stretch) |t| {
            const cs = try self.arena.alloc(subtitle.CharTime, chars.len);
            for (chars, cs) |c, *d| d.* = .{ .start = c.start / t, .end = c.end / t };
            chars = cs;
        }
        if (info.sample_rate != track_rate or info.channels != 1 or stretch != null) {
            const tmp = try std.fmt.allocPrint(self.arena, "{s}.src.wav", .{p.wav});
            try sys.writeAtomic(self.io, self.arena, tmp, got.audio);
            defer sys.deleteFile(self.io, tmp);
            try self.convertTempo(tmp, p.wav, stretch);
            const conv = try sys.readFile(self.io, self.arena, p.wav, 512 << 20);
            duration = (try wav.parse(conv)).duration();
        } else {
            try sys.writeAtomic(self.io, self.arena, p.wav, got.audio);
        }
        const meta: CacheMeta = .{ .duration = duration, .sample_rate = track_rate, .voice = req.voice, .speed = req.speed, .text = req.text, .model = self.namespace(), .host = host, .chars = chars, .said = got.said };
        try sys.writeAtomic(self.io, self.arena, p.meta, try common.stringify(self.arena, meta));
        return .{ .path = p.wav, .duration = duration, .chars = chars };
    }

    fn convert(self: *Engine, src: []const u8, dst: []const u8) !void {
        return self.convertTempo(src, dst, null);
    }

    /// 转成整条声音的格式（24 kHz 单声道 16 位）；`tempo` 不为空时同时做保持音高的变速（atempo）。
    fn convertTempo(self: *Engine, src: []const u8, dst: []const u8, tempo: ?f64) !void {
        const a = self.arena;
        const tmp = try std.fmt.allocPrint(a, "{s}.conv.wav", .{dst});
        const rate = try std.fmt.allocPrint(a, "{d}", .{track_rate});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ self.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", src });
        if (tempo) |t| try argv.appendSlice(a, &.{ "-af", try std.fmt.allocPrint(a, "atempo={d:.4}", .{std.math.clamp(t, 0.5, 2.0)}) });
        try argv.appendSlice(a, &.{ "-ac", "1", "-ar", rate, "-c:a", "pcm_s16le", tmp });
        const r = sys.run(a, self.io, argv.items, .{ .timeout_s = 120 });
        if (!r.ok) return error.ConvertFailed;
        try sys.rename(self.io, tmp, dst);
    }

    // ───────────── 调用方交回的配音（external） ─────────────

    /// 收下调用方合成的一句：校验、转成 24 kHz 单声道、写进缓存（键与 external 列出时相同）。
    /// 不合格时记进 `problems` 并返回 null；逐字时间戳对不上只是丢掉，记进 `warnings`。
    pub fn importOne(self: *Engine, it: Import, speed: f64, problems: *common.Problems, warnings: *std.ArrayList([]const u8)) ?Clip {
        const a = self.arena;
        const name = if (it.id.len > 0) it.id else it.text;
        if (it.seed) |seed| if (seed != self.cfg.speech.seed) {
            problems.add("“{s}”：种子 {d} 与配置的 {d}（speech.seed）不同，缓存键对不上", .{ name, seed, self.cfg.speech.seed });
            return null;
        };
        const req: Request = .{ .id = it.id, .text = it.text, .voice = it.voice, .speed = speed };
        var audio = sys.readFile(self.io, a, it.file, 512 << 20) catch |e| {
            problems.add("“{s}”：读不了音频 {s}（{s}）", .{ name, it.file, @errorName(e) });
            return null;
        };
        if (wav.parse(audio)) |_| {} else |_| {
            // 不是 16 位 PCM 的 WAV（MP3、浮点 WAV 等）：先用 ffmpeg 转。
            const p = self.paths(req);
            if (std.fs.path.dirname(p.wav)) |d| sys.mkdirp(self.io, d) catch {};
            const tmp = std.fmt.allocPrint(a, "{s}.import.wav", .{p.wav}) catch return null;
            defer sys.deleteFile(self.io, tmp);
            self.convert(it.file, tmp) catch {
                problems.add("“{s}”：{s} 不是 ffmpeg 读得了的音频", .{ name, it.file });
                return null;
            };
            audio = sys.readFile(self.io, a, tmp, 512 << 20) catch return null;
        }
        const info = wav.parse(audio) catch |e| {
            problems.add("“{s}”：音频不合格（{s}）", .{ name, @errorName(e) });
            return null;
        };
        var chars: []const subtitle.CharTime = &.{};
        if (it.chars) |cs| {
            if (alignChars(a, it.text, cs, info.duration())) |al| {
                chars = al;
            } else {
                warnings.append(a, std.fmt.allocPrint(a, "“{s}”：逐字时间戳有 {d} 个，与配音文字的字数对不上（或时间不递增、超出音频），没有用", .{ name, cs.len }) catch "逐字时间戳对不上") catch {};
            }
        }
        return self.store(req, .{ .audio = audio, .sample_rate = info.sample_rate, .duration = info.duration(), .chars = chars }, "外部", null) catch |e| {
            problems.add("“{s}”：音频不合格（{s}）", .{ name, @errorName(e) });
            return null;
        };
    }

    // ───────────── 草稿 ─────────────

    fn draft(self: *Engine, reqs: []const Request, pending: []const usize, out: []?Clip, problems: *common.Problems) Error!void {
        for (pending) |i| {
            const req = reqs[i];
            const p = self.paths(req);
            if (std.fs.path.dirname(p.wav)) |d| sys.mkdirp(self.io, d) catch {};
            var duration: f64 = 0;
            if (self.draft_kind == .espeak) {
                const tmp = std.fmt.allocPrint(self.arena, "{s}.espeak.wav", .{p.wav}) catch return error.OutOfMemory;
                // espeak-ng 的语速单位是每分钟词数；按汉字粗略换算，再乘语速系数。
                const wpm = std.fmt.allocPrint(self.arena, "{d}", .{@as(u32, @intFromFloat(@min(400, @max(80, req.chars_per_second * 60 * 0.75))))}) catch "175";
                const r = sys.run(self.arena, self.io, &.{ self.cfg.paths.espeak, "-v", "cmn", "-s", wpm, "-w", tmp, utf8.stripMarks(self.arena, req.text) }, .{ .timeout_s = 60 });
                if (!r.ok) {
                    sys.warn("配音", "espeak-ng 不可用（{s}），改用静音草稿", .{r.describe(self.arena)});
                    self.draft_kind = .silence;
                } else {
                    self.convert(tmp, p.wav) catch {
                        problems.add("草稿配音“{s}”转换失败", .{req.id});
                        sys.deleteFile(self.io, tmp);
                        continue;
                    };
                    sys.deleteFile(self.io, tmp);
                    const bytes = sys.readFile(self.io, self.arena, p.wav, 256 << 20) catch continue;
                    duration = (wav.parse(bytes) catch continue).duration();
                }
            }
            if (self.draft_kind == .silence) {
                const p2 = self.paths(req);
                duration = @max(0.6, utf8.spokenLen(req.text) / @max(0.5, req.chars_per_second) + self.cfg.speech.line_overhead);
                const data = wav.silence(self.arena, track_rate, duration) catch return error.OutOfMemory;
                sys.writeAtomic(self.io, self.arena, p2.wav, data) catch {
                    problems.add("写不了草稿配音 {s}", .{p2.wav});
                    continue;
                };
                const meta: CacheMeta = .{ .duration = duration, .sample_rate = track_rate, .voice = req.voice, .speed = req.speed, .text = req.text, .model = self.namespace() };
                sys.writeAtomic(self.io, self.arena, p2.meta, common.stringify(self.arena, meta) catch "{}") catch {};
                out[i] = .{ .path = p2.wav, .duration = duration };
            } else {
                const meta: CacheMeta = .{ .duration = duration, .sample_rate = track_rate, .voice = req.voice, .speed = req.speed, .text = req.text, .model = self.namespace() };
                sys.writeAtomic(self.io, self.arena, p.meta, common.stringify(self.arena, meta) catch "{}") catch {};
                out[i] = .{ .path = p.wav, .duration = duration };
            }
            self.stats.synthesized += 1;
        }
        self.stats.model = self.namespace();
    }
};

/// 调用方给的逐字时间戳对到配音文字上：个数等于配音文字的非空白字符数时原样用；等于去掉拼音标注后的
/// 字数时，给标注记号补上零长的时间（接在前一个字后面）。时间要不递减、不超出音频；对不上返回 null。
fn alignChars(arena: Allocator, text: []const u8, cs: []const subtitle.CharTime, duration: f64) ?[]const subtitle.CharTime {
    if (cs.len == 0) return null;
    var last: f64 = 0;
    for (cs) |c| {
        if (c.start < last - 0.01 or c.end < c.start or c.end > duration + 0.1) return null;
        last = c.start;
    }
    const n_text = utf8.nonSpaceCount(text);
    if (cs.len == n_text) return cs;
    const mask = utf8.markMask(arena, text) catch return null;
    var n_plain: usize = 0;
    var it = utf8.iter(text);
    while (it.next()) |c| {
        if (!utf8.isSpace(c.cp) and !mask[c.start]) n_plain += 1;
    }
    if (cs.len != n_plain) return null;
    const out = arena.alloc(subtitle.CharTime, n_text) catch return null;
    var k: usize = 0;
    var j: usize = 0;
    it = utf8.iter(text);
    while (it.next()) |c| {
        if (utf8.isSpace(c.cp)) continue;
        if (mask[c.start]) {
            const t = if (k == 0) cs[0].start else cs[k - 1].end;
            out[j] = .{ .start = t, .end = t };
        } else {
            out[j] = cs[k];
            k += 1;
        }
        j += 1;
    }
    return out;
}

/// 取回（或交回）的一句音频。
const Got = struct { audio: []const u8, sample_rate: u32, duration: f64, chars: []const subtitle.CharTime, said: ?[]const u8 = null };

/// 工作进程的一条回复。
const Reply = struct {
    id: []const u8,
    result: union(enum) { ok: Got, rejected: []const u8 },
};

/// 与一个工作进程的会话。
const Session = struct {
    engine: *Engine,
    child: std.process.Child,
    host: []const u8,
    model: []const u8 = "",
    device: []const u8 = "",
    sample_rate: u32 = 0,
    load_seconds: ?f64 = null,
    /// 可以同时在途的请求数（就绪行的 window）。
    window: usize = 1,
    /// 模型能不能按请求调语速（就绪行的 speed，缺省能）。
    speed_ok: bool = true,
    buf: std.ArrayList(u8) = .empty,
    log_file: ?Io.File = null,

    fn openLog(engine: *Engine) ?Io.File {
        if (std.fs.path.dirname(engine.log_path)) |d| sys.mkdirp(engine.io, d) catch {};
        const f = Io.Dir.cwd().createFile(engine.io, engine.log_path, .{ .truncate = false }) catch return null;
        // 接在已有内容后面写（换主机重连时不覆盖前一次的日志）：工作进程继承这个文件位置。
        _ = std.c.lseek(f.handle, 0, std.c.SEEK.END);
        return f;
    }

    /// 起工作进程：local 是 worker/run.sh，command 是配置里的命令。两者都拿到同一组环境变量。
    fn start(engine: *Engine) !Session {
        const cfg = engine.cfg.speech;
        const a = engine.arena;
        const worker = config.expand(a, engine.env, cfg.worker);
        const mins = try std.fmt.allocPrint(a, "{d}", .{cfg.max_minutes});
        const frac = try std.fmt.allocPrint(a, "{d:.2}", .{cfg.memory_fraction});
        const env_map = try a.create(std.process.Environ.Map);
        env_map.* = if (engine.environ) |m| try m.clone(a) else std.process.Environ.Map.init(a);
        try env_map.put("ZZ_TTS_HOME", config.expand(a, engine.env, cfg.tts_home));
        try env_map.put("ZZ_WORKER", worker);
        try env_map.put("ZZ_DEVICE", cfg.device);
        try env_map.put("ZZ_MAX_MINUTES", mins);
        try env_map.put("ZZ_MEMORY_FRACTION", frac);
        var argv: std.ArrayList([]const u8) = .empty;
        var label: []const u8 = "本机";
        if (engine.backend == .command) {
            if (cfg.command.len == 0) {
                engine.start_error = "command 后端要在配置 speech.command 里写启动命令（参数列表）";
                return error.NoCommand;
            }
            for (cfg.command) |arg| try argv.append(a, config.expand(a, engine.env, arg));
            label = std.fs.path.basename(argv.items[0]);
        } else {
            try argv.appendSlice(a, &.{ worker, "--device", cfg.device, "--max-minutes", mins, "--memory-fraction", frac });
        }
        return spawn(engine, argv.items, label, env_map);
    }

    fn spawn(engine: *Engine, argv: []const []const u8, host: []const u8, env_map: ?*const std.process.Environ.Map) !Session {
        const log_file = openLog(engine);
        const child = std.process.spawn(engine.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (log_file) |f| .{ .file = f } else .ignore,
            .environ_map = env_map,
        }) catch |e| {
            if (log_file) |f| f.close(engine.io);
            engine.start_error = std.fmt.allocPrint(engine.arena, "起不了 {s}（{s}）", .{ argv[0], @errorName(e) }) catch "起不了工作进程";
            return e;
        };
        // 从这里起子进程归会话管：出错一律经 close() 收尾（发 quit、等它退出、必要时强行结束）。
        var s: Session = .{ .engine = engine, .child = child, .host = host, .log_file = log_file };
        const line = s.readLine(engine.cfg.speech.ready_timeout * 1000) catch |e| {
            s.close();
            return e;
        };
        const v = common.parse(engine.arena, line) catch {
            s.close();
            return error.BadReadyLine;
        };
        const o = common.getObject(v) orelse {
            s.close();
            return error.BadReadyLine;
        };
        if (!(common.boolean(o, "ready") orelse false)) {
            engine.start_error = common.str(o, "error") orelse "就绪行里没有说明";
            sys.warn("配音", "{s} 的工作进程没有就绪：{s}", .{ host, engine.start_error });
            s.close();
            return error.WorkerNotReady;
        }
        s.model = common.str(o, "model") orelse "";
        if (common.str(o, "host")) |h| s.host = h;
        // 缓存按配置里的模型名分开存：工作进程实际用的模型不同就不能用，否则缓存里会混进别的模型的声音。
        const want = engine.cfg.speech.model;
        if (want.len > 0 and !std.mem.eql(u8, want, s.model)) {
            engine.start_error = std.fmt.allocPrint(engine.arena, "工作进程用的模型是“{s}”，配置要求“{s}”（speech.model）", .{ s.model, want }) catch "模型与配置不符";
            sys.warn("配音", "{s}：{s}", .{ host, engine.start_error });
            s.close();
            return error.WorkerNotReady;
        }
        s.device = common.str(o, "device") orelse "";
        s.sample_rate = @intCast(common.int(o, "sample_rate") orelse 24000);
        s.load_seconds = common.num(o, "load_seconds");
        if (common.int(o, "window")) |w| s.window = @intCast(std.math.clamp(w, 1, 1024));
        s.speed_ok = common.boolean(o, "speed") orelse true;
        sys.log("配音", "工作进程就绪：{s}，模型 {s}，设备 {s}，加载 {d:.1} 秒，同时在途 {d} 句{s}", .{ s.host, s.model, s.device, s.load_seconds orelse 0, s.window, if (s.speed_ok) "" else "，语速由 zz 变速" });
        return s;
    }

    /// 读一行（不含换行）；超时或对端关闭时报错。
    fn readLine(s: *Session, timeout_ms: u32) ![]const u8 {
        const fd = s.child.stdout.?.handle;
        const deadline = sys.now() + @as(f64, @floatFromInt(timeout_ms)) / 1000.0;
        var scan_from: usize = 0;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, s.buf.items, scan_from, '\n')) |nl| {
                const line = try s.engine.arena.dupe(u8, s.buf.items[0..nl]);
                const rest = s.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, s.buf.items[0..rest], s.buf.items[nl + 1 ..]);
                s.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            scan_from = s.buf.items.len;
            const left = deadline - sys.now();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = try std.posix.poll(&fds, @intFromFloat(@min(left * 1000, 5000)));
            if (n == 0) continue;
            try s.buf.ensureUnusedCapacity(std.heap.page_allocator, 1 << 16);
            const got = std.posix.read(fd, s.buf.unusedCapacitySlice()) catch return error.Disconnected;
            if (got == 0) return error.Disconnected;
            s.buf.items.len += got;
        }
    }

    fn writeAll(s: *Session, bytes: []const u8) !void {
        const fd = s.child.stdin.?.handle;
        var rem = bytes;
        while (rem.len > 0) {
            const n = std.c.write(fd, rem.ptr, rem.len);
            if (n <= 0) return error.Disconnected;
            rem = rem[@intCast(n)..];
        }
    }

    fn send(s: *Session, id: []const u8, req: Request) !void {
        const msg = try common.stringify(s.engine.arena, .{ .id = id, .op = "synth", .text = req.text, .voice = req.voice, .speed = req.speed, .seed = s.engine.cfg.speech.seed });
        try s.writeAll(msg);
        try s.writeAll("\n");
    }

    fn receive(s: *Session) !Reply {
        const arena = s.engine.arena;
        const line = try s.readLine(s.engine.cfg.speech.request_timeout * 1000);
        const v = common.parse(arena, line) catch return error.BadReply;
        const o = common.getObject(v) orelse return error.BadReply;
        const id = common.str(o, "id") orelse return error.BadReply;
        if (!(common.boolean(o, "ok") orelse false)) {
            return .{ .id = id, .result = .{ .rejected = common.str(o, "error") orelse "（没有说明）" } };
        }
        const b64 = common.str(o, "audio") orelse return error.BadReply;
        const dec = std.base64.standard.Decoder;
        const size = dec.calcSizeForSlice(b64) catch return error.BadReply;
        const audio = try arena.alloc(u8, size);
        dec.decode(audio, b64) catch return error.BadReply;
        var chars: std.ArrayList(subtitle.CharTime) = .empty;
        if (common.array(o, "chars")) |cs| for (cs) |cv| {
            const co = common.getObject(cv) orelse continue;
            try chars.append(arena, .{ .start = common.num(co, "start") orelse continue, .end = common.num(co, "end") orelse continue });
        };
        return .{ .id = id, .result = .{ .ok = .{
            .audio = audio,
            .sample_rate = @intCast(common.int(o, "sample_rate") orelse s.sample_rate),
            .duration = common.num(o, "duration") orelse 0,
            .chars = chars.items,
            .said = common.str(o, "said"),
        } } };
    }

    /// 发结束请求、关标准输入，等进程退出；几秒内不退就强行结束（S6）。
    fn close(s: *Session) void {
        if (s.child.id == null) return;
        s.writeAll("{\"op\":\"quit\"}\n") catch {};
        if (s.child.stdin) |f| {
            f.close(s.engine.io);
            s.child.stdin = null;
        }
        const pid = s.child.id.?;
        var waited: u32 = 0;
        while (waited < 100) : (waited += 1) {
            var status: c_int = 0;
            const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (r == pid) {
                s.child.id = null;
                break;
            }
            sys.sleepMs(100);
        }
        if (s.child.id != null) {
            sys.warn("配音", "{s} 的工作进程 10 秒内没有退出，强行结束", .{s.host});
            s.child.kill(s.engine.io);
        }
        if (s.child.stdout) |f| {
            f.close(s.engine.io);
            s.child.stdout = null;
        }
        if (s.log_file) |f| f.close(s.engine.io);
        s.buf.deinit(std.heap.page_allocator);
    }
};

test "缓存键随音色、语速与文字变化" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg: config.Config = .{};
    const env: config.Env = .{ .root = "/r", .home = "/h", .user_home = "/u" };
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const e = Engine.init(arena, threaded.io(), &cfg, env, .draft, "/tmp/x.log");
    const a = e.key(.{ .id = "1", .text = "你好", .voice = "v1" });
    const b = e.key(.{ .id = "2", .text = "你好", .voice = "v2" });
    const c = e.key(.{ .id = "3", .text = "你好", .voice = "v1", .speed = 1.05 });
    const d = e.key(.{ .id = "4", .text = "你好", .voice = "v1" });
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expect(!std.mem.eql(u8, a, c));
    try std.testing.expectEqualStrings(a, d);
}

test "逐字时间戳：按去掉标注的字数给的也能对上" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cs = [_]subtitle.CharTime{ .{ .start = 0.1, .end = 0.3 }, .{ .start = 0.3, .end = 0.5 }, .{ .start = 0.5, .end = 0.7 } };
    // “[行](hang2)长了”：非空白字符 12 个，去掉标注 3 个。
    const al = alignChars(arena, "[行](hang2)长了", &cs, 1.0).?;
    try std.testing.expectEqual(@as(usize, 12), al.len);
    try std.testing.expectEqual(@as(f64, 0.1), al[0].start); // “[”
    try std.testing.expectEqual(@as(f64, 0.1), al[1].start); // “行”
    try std.testing.expectEqual(@as(f64, 0.3), al[2].start); // “]” 接在“行”后面
    try std.testing.expectEqual(@as(f64, 0.3), al[10].start); // “长”
    try std.testing.expectEqual(@as(f64, 0.5), al[11].start); // “了”
    try std.testing.expect(alignChars(arena, "长了", &cs, 1.0) == null); // 个数不对
    try std.testing.expect(alignChars(arena, "[行](hang2)长了", &cs, 0.5) == null); // 超出音频
}

test "external：列出缺的句子，交回之后命中缓存" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const home = try std.fmt.allocPrint(arena, "/tmp/zz-test-speech-{d}", .{sys.unixTime()});
    defer Io.Dir.cwd().deleteTree(io, home) catch {};
    var cfg: config.Config = .{};
    cfg.speech.model = "测试模型";
    const env: config.Env = .{ .root = "/r", .home = home, .user_home = "/u" };
    var e = Engine.init(arena, io, &cfg, env, .external, "/tmp/x.log");
    const reqs = [_]Request{.{ .id = "s01-1", .text = "[行](hang2)长", .voice = "zf_001", .role = "anchor", .speed = 1.1 }};
    var out = [_]?Clip{null};
    var problems = common.Problems.init(arena);
    try std.testing.expectError(error.SpeechUnavailable, e.synthesize(&reqs, &out, &problems));
    try std.testing.expectEqual(@as(usize, 1), e.pending.items.len);
    try std.testing.expectEqualStrings("行长", e.pending.items[0].plain);
    try std.testing.expectEqualStrings("anchor", e.pending.items[0].role);

    try sys.mkdirp(io, home);
    const file = try std.fmt.allocPrint(arena, "{s}/a.wav", .{home});
    try sys.writeAtomic(io, arena, file, try wav.silence(arena, track_rate, 0.8));
    var warnings: std.ArrayList([]const u8) = .empty;
    const p = e.pending.items[0];
    const c = e.importOne(.{ .id = p.id, .text = p.text, .voice = p.voice, .seed = p.seed, .file = file }, p.speed, &problems, &warnings).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), c.duration, 0.01);

    var e2 = Engine.init(arena, io, &cfg, env, .external, "/tmp/x.log");
    var problems2 = common.Problems.init(arena);
    try e2.synthesize(&reqs, &out, &problems2);
    try std.testing.expect(out[0].?.cached);
    try std.testing.expectEqual(@as(usize, 0), e2.pending.items.len);
}
