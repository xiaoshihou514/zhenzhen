//! 出片（L1、L4、N3）：
//!   分镜 → 校验 → 跟读（B4） → 读法处理 → 配音（缓存，另一个线程） ‖ 画面（Typst，并行）
//!   → 时间线（按优先级删减或补候补） → 整条声音（音乐、人声处理、响度） → 字幕（烧进画面的字幕页）
//!   → 运镜与转场（Y1、Y4、Y5） → 分段合成与编码（并行） → 拼接
//!   → 封装（元数据、章节） → 外挂字幕、封面、章节清单 → 成片检查（含版式，R1）
//! 每一步的产物都按输入的散列缓存，重跑时只重做变了的部分。另有预览画面、合成一句与健康检查。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const reading = @import("reading.zig");
const timeline = @import("timeline.zig");
const subtitle = @import("subtitle.zig");
const speech = @import("speech.zig");
const frames = @import("frames.zig");
const compose = @import("compose.zig");
const shots = @import("shots.zig");
const follow = @import("follow.zig");
const encode = @import("encode.zig");
const audio = @import("audio.zig");
const check = @import("check.zig");
const sys = @import("sys.zig");
const commands = @import("commands.zig");
const lint = @import("lint.zig");
const sheet = @import("sheet.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Failed = app_mod.Failed;
const Allocator = std.mem.Allocator;
const Io = std.Io;

fn backendOf(app: *App, draft: bool) error{Failed}!config.Backend {
    if (app.str("backend")) |b| {
        if (std.mem.eql(u8, b, "ssh")) return app.fail("backend 不再有 ssh：到实验室 GPU 配音由调用方负责，用 command 后端（speech.command 写启动命令，例见 examples/speech-ssh.sh）或 external 后端", .{});
        return std.meta.stringToEnum(config.Backend, b) orelse app.fail("backend 只能是 local、command、external 或 draft，实际是“{s}”", .{b});
    }
    return if (draft) .draft else app.cfg.speech.backend;
}

fn join(a: Allocator, parts: []const []const u8) []const u8 {
    return std.fs.path.join(a, parts) catch parts[0];
}

fn cpuCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

// ───────────────────────────── 读法与配音请求 ─────────────────────────────

const LinePlan = struct {
    scene: usize,
    index: usize,
    role: []const u8,
    voice: []const u8,
    text: []const u8,
    speech: reading.Speech,
    rate: f64,
    speed: f64,
};

fn planLines(app: *App, sb: storyboard.Storyboard) ![]LinePlan {
    var out: std.ArrayList(LinePlan) = .empty;
    for (sb.scenes, 0..) |s, i| {
        for (s.lines, 0..) |l, j| {
            try out.append(app.arena, .{
                .scene = i,
                .index = j,
                .role = l.voice,
                .voice = sb.voiceId(app.cfg, l.voice) orelse l.voice,
                .text = l.text,
                .speech = app.speechOf(l.text, l.speech),
                .rate = app.rateFor(l.voice),
                .speed = app.speedFor(l.voice),
            });
        }
    }
    return out.items;
}

fn requests(app: *App, sb: storyboard.Storyboard, plans: []const LinePlan, speed: f64, only: ?[]const bool) ![]speech.Request {
    var out: std.ArrayList(speech.Request) = .empty;
    for (plans) |p| {
        if (only) |o| if (!o[p.scene]) continue;
        try out.append(app.arena, .{
            .id = try std.fmt.allocPrint(app.arena, "{s}-{d}", .{ sb.scenes[p.scene].id, p.index + 1 }),
            .text = p.speech.text,
            .voice = p.voice,
            .role = p.role,
            .speed = p.speed * speed,
            .chars_per_second = p.rate * speed,
        });
    }
    return out.items;
}

const SpeechJob = struct {
    engine: *speech.Engine,
    reqs: []const speech.Request,
    clips: []?speech.Clip,
    problems: common.Problems,
    failed: bool = false,

    fn run(job: *SpeechJob) void {
        job.engine.synthesize(job.reqs, job.clips, &job.problems) catch {
            job.failed = true;
        };
        for (job.clips) |c| {
            if (c == null) job.failed = true;
        }
    }
};

// ───────────────────────────── 画面 ─────────────────────────────

const FrameSet = struct {
    results: []?frames.Rendered,
    errors: []?[]const u8,
    overflow: []const []const u8,
};

fn renderFrames(app: *App, ctx: *const frames.Context, sb: storyboard.Storyboard) !FrameSet {
    const a = app.arena;
    const n = sb.scenes.len;
    const jsons = try a.alloc([]const u8, n);
    for (sb.scenes, 0..) |s, i| jsons[i] = try frames.sceneJson(ctx, s, &app.problems);
    if (!app.problems.ok()) return Failed;
    const results = try a.alloc(?frames.Rendered, n);
    const errors = try a.alloc(?[]const u8, n);
    @memset(results, null);
    @memset(errors, null);
    const t0 = sys.now();
    frames.renderAll(.{ .ctx = ctx, .scenes = sb.scenes, .jsons = jsons, .results = results, .errors = errors }, @max(1, cpuCount() / 2));
    var overflow: std.ArrayList([]const u8) = .empty;
    var cached: usize = 0;
    for (results, 0..) |r, i| {
        if (r) |x| {
            if (x.cached) cached += 1;
            for (x.overflow) |f| try overflow.append(a, try std.fmt.allocPrint(a, "{s}（{s}）.{s}", .{ sb.scenes[i].id, sb.scenes[i].template.name, f }));
        }
    }
    sys.log("画面", "{d} 个画面，缓存命中 {d} 个，用时 {d:.1} 秒", .{ n, cached, sys.now() - t0 });
    return .{ .results = results, .errors = errors, .overflow = overflow.items };
}

/// 片尾说明里由程序给出的几条（Z3）：配音模型、音乐（选曲的署名，H1）、图片来源。
fn creditsOf(app: *App, sb: *const storyboard.Storyboard, music: []const []const u8) ![]const []const u8 {
    const a = app.arena;
    var out: std.ArrayList([]const u8) = .empty;
    const model = app.cfg.speech.model;
    try out.append(a, if (model.len > 0) try std.fmt.allocPrint(a, "配音：{s}（开源语音合成）", .{model}) else "配音：开源语音合成模型");
    try out.appendSlice(a, music);
    var n: usize = 0;
    var names: std.ArrayList([]const u8) = .empty;
    var it = sb.assets.iterator();
    outer: while (it.next()) |e| {
        const x = e.value_ptr.*;
        if (x.kind != .image) continue;
        n += 1;
        const c = std.mem.trim(u8, x.credit orelse "", " ");
        if (c.len == 0) continue;
        for (names.items) |y| if (std.mem.eql(u8, y, c)) continue :outer;
        try names.append(a, c);
    }
    if (n > 0) {
        const shown = names.items[0..@min(names.items.len, 4)];
        try out.append(a, if (shown.len == 0)
            try std.fmt.allocPrint(a, "图片：{d} 张，来自原文网页与报纸版面", .{n})
        else
            try std.fmt.allocPrint(a, "图片：{d} 张，来自{s}{s}", .{ n, try std.mem.join(a, "、", shown), if (names.items.len > shown.len) "等" else "" }));
    }
    return out.items;
}

fn isPortrait(ctx: *const frames.Context, file: ?[]const u8) bool {
    const path = file orelse return false;
    const info = frames.prepareImage(ctx, path) catch return false;
    return info.height > info.width;
}

/// 版式问题（R1）：数字与单位断开、孤字成行、截断，每条写明画面与字段。
fn layoutIssues(a: Allocator, sb: *const storyboard.Storyboard, f: FrameSet, kept: []const usize) !struct { issues: []const []const u8, boxes: usize } {
    var out: std.ArrayList([]const u8) = .empty;
    var boxes: usize = 0;
    for (kept) |oi| {
        const r = f.results[oi] orelse continue;
        const s = sb.scenes[oi];
        for (r.layout) |m| {
            boxes += 1;
            const what: ?[]const u8 = if (m.truncated) "截断" else if (m.broken) "数字与单位断开" else if (m.orphan()) "孤字成行" else null;
            if (what) |w| try out.append(a, try std.fmt.allocPrint(a, "{s}（{s}）.{s} {s}", .{ s.id, s.template.name, m.field, w }));
        }
        // 老模板没有版式元数据时，至少把截断算上。
        if (r.layout.len == 0) for (r.overflow) |o| try out.append(a, try std.fmt.allocPrint(a, "{s}（{s}）.{s} 截断", .{ s.id, s.template.name, o }));
    }
    return .{ .issues = out.items, .boxes = boxes };
}

// ───────────────────────────── 分段编码 ─────────────────────────────

const ClipJob = struct {
    io: Io,
    specs: []const compose.ClipSpec,
    errors: []?[]const u8,
    done: *std.atomic.Value(usize),

    fn work(job: ClipJob, i: usize) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        compose.encodeClip(arena_state.allocator(), job.io, job.specs[i]) catch |e| {
            job.errors[i] = @errorName(e);
        };
        const d = job.done.fetchAdd(1, .monotonic) + 1;
        if (d % 10 == 0 or d == job.specs.len) sys.log("编码", "已编 {d}/{d} 段", .{ d, job.specs.len });
    }
};

// ───────────────────────────── 出片 ─────────────────────────────

const Timing = struct { stage: []const u8, seconds: f64 };

/// 用了后备配音（H7）：为什么换，以及主配音的完整问题清单。
const FallbackUsed = struct { reason: []const u8, primary_problems: []const []const u8 };

/// 结果里的 speech：引擎的统计，加 fallback_used；用了后备配音时另有 fallback_reason 与主配音的完整问题清单
/// primary_problems（警告里只提第一条）。统计里空的可选项与别处一样不写。
const SpeechReport = struct {
    stats: speech.Stats,
    fallback: ?FallbackUsed,

    pub fn jsonStringify(self: SpeechReport, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        inline for (std.meta.fields(speech.Stats)) |f| {
            const v = @field(self.stats, f.name);
            var emit = true;
            if (comptime @typeInfo(f.type) == .optional) {
                emit = jw.options.emit_null_optional_fields or v != null;
            }
            if (emit) {
                try jw.objectField(f.name);
                try jw.write(v);
            }
        }
        try jw.objectField("fallback_used");
        try jw.write(self.fallback != null);
        if (self.fallback) |fb| {
            try jw.objectField("fallback_reason");
            try jw.write(fb.reason);
            try jw.objectField("primary_problems");
            try jw.write(fb.primary_problems);
        }
        try jw.endObject();
    }
};

const RenderState = struct {
    stage: []const u8 = "校验",
    timings: std.ArrayList(Timing) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,
    /// 用了后备配音时记下的原因与主配音的问题清单（H7）。
    fallback: ?FallbackUsed = null,
    last: f64,

    fn mark(st: *RenderState, a: Allocator, stage: []const u8) void {
        const t = sys.now();
        st.timings.append(a, .{ .stage = st.stage, .seconds = @round((t - st.last) * 10) / 10 }) catch {};
        st.stage = stage;
        st.last = t;
    }
};

fn writeRenderJson(app: *App, work: []const u8, v: anytype) void {
    const p = join(app.arena, &.{ work, "render.json" });
    const bytes = common.stringifyPretty(app.arena, v) catch return;
    sys.writeAtomic(app.io, app.arena, p, bytes) catch {};
}

fn stopped(app: *App, work: []const u8, st: *RenderState, engine: ?*const speech.Engine, ok: bool) !Reply {
    const body = .{
        .ok = ok,
        .stage = st.stage,
        .problems = app.problems.slice(),
        .warnings = st.warnings.items,
        // external 后端：等调用方合成的句子（交回 import-speech 后原样重跑）。
        .pending = if (engine) |e| e.pending.items else &[_]speech.Pending{},
        .speech = SpeechReport{ .stats = if (engine) |e| e.stats else speech.Stats{}, .fallback = st.fallback },
        .timings = st.timings.items,
        .render_json = join(app.arena, &.{ work, "render.json" }),
    };
    writeRenderJson(app, work, body);
    return .{ .ok = ok, .body = try common.stringify(app.arena, body) };
}

pub fn renderCmd(app: *App) !Reply {
    const a = app.arena;
    const io = app.io;
    var st: RenderState = .{ .last = sys.now() };
    const lr = try app.loadStoryboard();
    var sb = lr.sb;
    const loaded = lr.loaded;
    const out_dir = sys.absolute(io, a, app.expand(try app.need("out", "输出目录")));
    const draft = app.flag("draft");
    const backend = try backendOf(app, draft);
    const stop_after = app.str("stop_after");
    if (stop_after) |s| if (!std.mem.eql(u8, s, "frames") and !std.mem.eql(u8, s, "speech")) return app.fail("stop_after 只能是 frames 或 speech", .{});
    const work = join(a, &.{ out_dir, "work" });
    try sys.mkdirp(io, work);
    sys.log("出片", "{s}：{d} 个画面，{s}，配音后端 {s}", .{ sb.id, sb.scenes.len, if (draft) "草稿" else "正式", @tagName(backend) });
    const burn = common.boolean(app.req, "subtitles") orelse app.cfg.video.subtitles;

    // 保存分镜，之后可以原样重跑（S11、L4）。相对路径的根目录写进去。
    {
        var copy: json.ObjectMap = .empty;
        var it = loaded.value.object.iterator();
        while (it.next()) |e| try copy.put(a, e.key_ptr.*, e.value_ptr.*);
        try copy.put(a, "root", .{ .string = sb.root });
        try sys.writeAtomic(io, a, join(a, &.{ work, "storyboard.json" }), try common.stringifyPretty(a, json.Value{ .object = copy }));
    }

    // 出处检查（G1～G5）：有对不上的就不出片；无法判断的写进警告。
    st.mark(a, "出处检查");
    var evidence_checked: usize = 0;
    var evidence_unknown: usize = 0;
    if (app.hasSources()) {
        var checks: std.ArrayList(commands.Check) = .empty;
        try commands.checkStoryboard(app, sb, &checks);
        evidence_checked = checks.items.len;
        for (checks.items) |c| {
            if (std.mem.eql(u8, c.verdict, "mismatch")) {
                app.problems.add("出处不符：{s}：{s}", .{ c.where, c.reason });
            } else if (std.mem.eql(u8, c.verdict, "unknown")) {
                evidence_unknown += 1;
                try st.warnings.append(a, try std.fmt.allocPrint(a, "出处无法判断：{s}：{s}", .{ c.where, c.reason }));
            }
        }
        if (!app.problems.ok()) return stopped(app, work, &st, null, false);
        sys.log("出片", "出处检查：{d} 项，无法判断 {d} 项", .{ evidence_checked, evidence_unknown });
    } else {
        try st.warnings.append(a, "没有给原文（sources 或 sources_dir），没有做出处检查");
    }

    // 主持卡太长时改成跟读（B4）：每句一步。
    const followed = try follow.apply(a, &app.cfg, sb.scenes);
    if (followed > 0) sys.log("出片", "{d} 张主持卡估计超过 {d:.0} 秒，改成跟读", .{ followed, app.cfg.video.follow_after });

    // 读法处理（S14）。
    st.mark(a, "配音与画面");
    var plans = try planLines(app, sb);
    var reqs = try requests(app, sb, plans, 1.0, null);
    var clips = try a.alloc(?speech.Clip, reqs.len);
    @memset(clips, null);

    var engine = speech.Engine.init(a, io, &app.cfg, app.env, backend, join(a, &.{ work, "speech.log" }));
    engine.environ = app.environ;
    var job: SpeechJob = .{ .engine = &engine, .reqs = reqs, .clips = clips, .problems = common.Problems.init(a) };
    const do_speech = stop_after == null or std.mem.eql(u8, stop_after.?, "speech");
    const do_frames = stop_after == null or std.mem.eql(u8, stop_after.?, "frames");
    // 配音在另一个线程里做（远端主要是等），同时在本机渲染画面。
    var thread: ?std.Thread = null;
    if (do_speech) {
        thread = std.Thread.spawn(.{}, SpeechJob.run, .{&job}) catch null;
        if (thread == null) job.run();
    }

    // 选曲（H1）：片尾说明要列出用到的曲目（music.credits），所以在画面之前选好；声音那一步按它混音。
    const music = try audio.select(a, io, &app.cfg, app.env, sb.date, sb.program orelse sb.title, sb.scenes);
    for (music.warnings) |w| try st.warnings.append(a, w);

    const size: frames.Size = if (draft) .{ .width = 640, .height = 360 } else .{ .width = sb.width, .height = sb.height };
    const tdir = app.expand(app.cfg.paths.templates);
    var ctx: frames.Context = .{
        .arena = a,
        .io = io,
        .cfg = &app.cfg,
        .env = app.env,
        .sb = &sb,
        .work = work,
        .size = size,
        .templates_hash = frames.templatesHash(a, io, tdir),
        .places = app.places(),
        .subtitles = burn,
        .credits = try creditsOf(app, &sb, music.credits),
    };
    var fs: ?FrameSet = null;
    if (do_frames) {
        fs = renderFrames(app, &ctx, sb) catch |e| blk: {
            if (e != error.Failed) app.problems.add("画面准备失败：{s}", .{@errorName(e)});
            break :blk null;
        };
    }
    if (thread) |t| t.join();
    // 主配音起不来或有句子合成不了：整部节目改用后备配音重配（H7，不混用两种声音）。片尾说明里写着配音模型，
    // 所以画面再过一遍（只有片尾说明那一张会重画，其余命中缓存）。
    if (do_speech and job.failed and (backend == .local or backend == .command)) if (config.withFallback(app.cfg.speech)) |fb| {
        // 主配音的问题清单整份留着（日志与结果里都有），警告里只提第一条。
        const probs = job.problems.slice();
        const why = if (probs.len > 0) probs[0] else "没有说明";
        const primary = app.cfg.speech.model;
        for (probs) |p| sys.warn("配音", "主配音：{s}", .{p});
        sys.warn("配音", "主配音 {s} 没有完成（{s}），整部节目改用后备配音 {s} 重配", .{ primary, why, fb.model });
        try st.warnings.append(a, try std.fmt.allocPrint(a, "主配音 {s} 没有完成（{s}；共 {d} 条问题），整部节目改用后备配音 {s}（不混用两种声音）；主配音恢复后原样重跑即换回", .{ primary, why, probs.len, fb.model }));
        st.fallback = .{ .reason = why, .primary_problems = probs };
        app.cfg.speech = fb;
        plans = try planLines(app, sb);
        reqs = try requests(app, sb, plans, 1.0, null);
        clips = try a.alloc(?speech.Clip, reqs.len);
        @memset(clips, null);
        engine = speech.Engine.init(a, io, &app.cfg, app.env, fb.backend, join(a, &.{ work, "speech.log" }));
        engine.environ = app.environ;
        job = .{ .engine = &engine, .reqs = reqs, .clips = clips, .problems = common.Problems.init(a) };
        job.run();
        if (fs != null) {
            ctx.credits = try creditsOf(app, &sb, music.credits);
            fs = renderFrames(app, &ctx, sb) catch |e| blk: {
                if (e != error.Failed) app.problems.add("画面准备失败：{s}", .{@errorName(e)});
                break :blk null;
            };
        }
    };
    if (fs) |f| {
        for (f.errors, 0..) |e, i| if (e) |name| app.problems.add("画面 {s}（{s}）渲染失败：{s}（日志见标准错误）", .{ sb.scenes[i].id, sb.scenes[i].template.name, name });
        for (f.overflow) |o| try st.warnings.append(a, try std.fmt.allocPrint(a, "文字溢出，已截断：{s}", .{o}));
    } else if (do_frames) {
        st.stage = "画面";
        return stopped(app, work, &st, &engine, false);
    }
    if (!app.problems.ok()) {
        st.stage = "画面";
        return stopped(app, work, &st, &engine, false);
    }
    if (do_speech and job.failed) {
        for (job.problems.slice()) |p| app.problems.add("{s}", .{p});
        if (app.problems.ok()) app.problems.add("配音没有全部完成", .{});
        st.stage = "配音";
        sys.warn("出片", "配音没有完成：分镜、画面与已合成的配音都已保留，之后原样重跑即可补做", .{});
        return stopped(app, work, &st, &engine, false);
    }
    for (job.problems.slice()) |p| try st.warnings.append(a, p);
    if (stop_after != null) {
        st.mark(a, stop_after.?);
        return stopped(app, work, &st, &engine, true);
    }
    const f = fs.?;

    // 时间线与时长调整（T1～T4、A10）。
    st.mark(a, "时间线");
    var durations = try a.alloc([]f64, sb.scenes.len);
    var line_clip = try a.alloc([]speech.Clip, sb.scenes.len);
    for (sb.scenes, 0..) |s, i| {
        durations[i] = try a.alloc(f64, s.lines.len);
        line_clip[i] = try a.alloc(speech.Clip, s.lines.len);
    }
    for (plans, clips) |p, c| {
        durations[p.scene][p.index] = c.?.duration;
        line_clip[p.scene][p.index] = c.?;
    }
    var keep = try a.alloc(bool, sb.scenes.len);
    for (sb.scenes, 0..) |s, i| keep[i] = !s.reserve;
    var dropped: std.ArrayList([]const u8) = .empty;
    var added: std.ArrayList([]const u8) = .empty;
    var speed: f64 = 1.0;
    if (sb.target) |t| {
        const lo = t.seconds * (1 - t.tolerance);
        const hi = t.seconds * (1 + t.tolerance);
        const all = try a.alloc(bool, sb.scenes.len);
        @memset(all, true);
        const full = try timeline.build(a, try commands.sceneInputs(a, app.cfg, sb, durations, all), app.cfg.pauses, sb.fps);
        const items = try a.alloc(timeline.FitIn, sb.scenes.len);
        for (sb.scenes, 0..) |s, i| items[i] = .{ .seconds = full.scenes[i].duration, .priority = s.priority, .reserve = s.reserve };
        const fit = try timeline.fit(a, items, lo, hi);
        for (sb.scenes, 0..) |s, i| {
            if (keep[i] and !fit.keep[i]) try dropped.append(a, s.id);
            if (!keep[i] and fit.keep[i]) try added.append(a, s.id);
        }
        @memcpy(keep, fit.keep);
        if (dropped.items.len > 0) try st.warnings.append(a, try std.fmt.allocPrint(a, "时长超出，按优先级删去画面：{s}", .{try std.mem.join(a, "、", dropped.items)}));
        if (added.items.len > 0) try st.warnings.append(a, try std.fmt.allocPrint(a, "时长不够，补上候补画面：{s}", .{try std.mem.join(a, "、", added.items)}));
        if (!fit.within and t.adjust_speed and backend != .draft) {
            // 删减与补候补之后仍超出：在 ±5% 内调语速，重新合成用到的句子（T4 的例外）。
            var spoken: f64 = 0;
            for (plans) |p| {
                if (keep[p.scene]) spoken += durations[p.scene][p.index];
            }
            const goal = if (fit.total > hi) hi else lo;
            const rest = fit.total - spoken;
            if (spoken > 0 and goal > rest) {
                speed = std.math.clamp(spoken / (goal - rest), 0.95, 1.05);
                sys.log("出片", "调整语速到 {d:.3}，重新合成", .{speed});
                const reqs2 = try requests(app, sb, plans, speed, keep);
                const clips2 = try a.alloc(?speech.Clip, reqs2.len);
                @memset(clips2, null);
                var job2: SpeechJob = .{ .engine = &engine, .reqs = reqs2, .clips = clips2, .problems = common.Problems.init(a) };
                job2.run();
                if (job2.failed) {
                    for (job2.problems.slice()) |p| app.problems.add("{s}", .{p});
                    st.stage = "配音（调语速）";
                    return stopped(app, work, &st, &engine, false);
                }
                var k: usize = 0;
                for (plans) |p| {
                    if (!keep[p.scene]) continue;
                    durations[p.scene][p.index] = clips2[k].?.duration;
                    line_clip[p.scene][p.index] = clips2[k].?;
                    k += 1;
                }
                try st.warnings.append(a, try std.fmt.allocPrint(a, "时长仍超出范围，语速调整为 {d:.3}", .{speed}));
            }
        }
    }
    var kept_idx: std.ArrayList(usize) = .empty;
    for (keep, 0..) |k, i| if (k) try kept_idx.append(a, i);
    if (kept_idx.items.len == 0) return app.fail("删减之后没有画面了", .{});
    const tl = try timeline.build(a, try commands.sceneInputs(a, app.cfg, sb, durations, keep), app.cfg.pauses, sb.fps);
    sys.log("出片", "时间线：{d} 个画面，总长 {s}（{d:.1} 秒）", .{ kept_idx.items.len, common.clock(a, tl.total), tl.total });

    // 章节（T3、C4）：被删的画面开的章挪到下一个保留的画面。
    var chapters: std.ArrayList(encode.Chapter) = .empty;
    for (sb.chapters) |ch| {
        const orig = sb.sceneIndex(ch.start) orelse continue;
        for (kept_idx.items, 0..) |oi, k| {
            if (oi >= orig) {
                const start = tl.scenes[k].start;
                if (chapters.items.len > 0 and chapters.items[chapters.items.len - 1].start >= start) break;
                try chapters.append(a, .{ .title = ch.title, .start = start, .end = tl.total });
                break;
            }
        }
    }
    if (chapters.items.len == 0) try chapters.append(a, .{ .title = sb.title, .start = 0, .end = tl.total });
    chapters.items[0].start = 0;
    for (chapters.items[0 .. chapters.items.len - 1], 1..) |*c, i| c.end = chapters.items[i].start;

    // 整条声音（C2、H1～H5）：人声处理、按时间线铺句子、音乐（侧链闪避）与底噪、响度（先量后加增益）。
    st.mark(a, "声音");
    const silent_audio = backend == .draft and engine.draft_kind == .silence;
    var voice_lines: std.ArrayList(audio.VoiceLine) = .empty;
    for (tl.lines) |l| {
        const oi = kept_idx.items[l.scene];
        try voice_lines.append(a, .{ .path = line_clip[oi][l.index].path, .role = sb.scenes[oi].lines[l.index].voice, .start = l.start, .end = l.end });
    }
    var scene_cues: std.ArrayList(audio.SceneCue) = .empty;
    for (tl.scenes, 0..) |x, k| {
        const s = sb.scenes[kept_idx.items[k]];
        try scene_cues.append(a, .{ .start = x.start, .duration = x.duration, .template = s.template.name, .has_text = audio.hasText(s.data), .voice_start = if (x.lines_end > x.lines_start) tl.lines[x.lines_start].start else null });
    }
    const mixed = audio.mix(a, io, &app.cfg, app.env, .{
        .lines = voice_lines.items,
        .cues = scene_cues.items,
        .total = tl.total,
        .selection = music,
        .dir = join(a, &.{ work, "audio" }),
        .voice_fx = !draft and app.cfg.audio.voice_fx,
        .plain = silent_audio,
        .rate = speech.track_rate,
    }) catch |e| {
        app.problems.add("声音处理失败：{s}", .{@errorName(e)});
        return stopped(app, work, &st, &engine, false);
    };
    for (mixed.warnings) |w| try st.warnings.append(a, w);
    const audio_path = mixed.path;
    const loud = mixed.loudness;

    // 字幕（U1～U3）：先切好字幕，烧进画面（Z1）与外挂 SRT 用同一套。
    st.mark(a, "字幕");
    var sub_lines: std.ArrayList(subtitle.LineIn) = .empty;
    for (tl.lines) |l| {
        const oi = kept_idx.items[l.scene];
        const line = sb.scenes[oi].lines[l.index];
        const plan = blk: {
            for (plans) |p| if (p.scene == oi and p.index == l.index) break :blk p;
            unreachable;
        };
        const segs = try a.alloc(subtitle.Segment, plan.speech.segments.len);
        for (plan.speech.segments, segs) |x, *y| y.* = .{ .text_start = x.text_start, .text_end = x.text_end, .speech_start = x.speech_start, .speech_end = x.speech_end };
        try sub_lines.append(a, .{ .text = line.text, .speech = plan.speech.text, .segments = segs, .start = l.start, .end = l.end, .chars = line_clip[oi][l.index].chars });
    }
    const cues = try subtitle.build(a, sub_lines.items, .{ .max_chars = @floatFromInt(app.cfg.check.max_subtitle_chars), .min_seconds = app.cfg.check.min_subtitle_seconds });
    var cue_pages: []const []const u8 = &.{};
    if (burn and cues.len > 0) {
        const texts = try a.alloc([]const u8, cues.len);
        for (cues, texts) |c, *t| t.* = c.text;
        cue_pages = frames.renderCues(&ctx, texts) catch |e| blk: {
            try st.warnings.append(a, try std.fmt.allocPrint(a, "字幕没能烧进画面（{s}），只出外挂字幕", .{@errorName(e)}));
            break :blk &.{};
        };
    }

    // 运镜与转场（Y1、Y4、Y5、P4）。
    const shot_in = try a.alloc(shots.In, kept_idx.items.len);
    for (kept_idx.items, 0..) |oi, k| {
        const s = sb.scenes[oi];
        const o = common.getObject(s.data);
        const img_id = if (o) |x| common.str(x, "image") else null;
        const img = if (img_id) |id| (if (sb.assets.get(id)) |asset| asset.file else null) else null;
        const portrait = isPortrait(&ctx, img);
        shot_in[k] = .{
            .template = s.template.name,
            .motion = s.motion,
            .motion_given = s.motion_given,
            .transition = s.transition,
            .duration = tl.scenes[k].duration,
            .image = img,
            .has_text = if (o) |x| (common.str(x, "text") orelse @as([]const u8, "")).len > 0 or common.field(x, "follow") != null else false,
            .portrait = portrait,
        };
    }
    const shot_plan = try shots.plan(a, shot_in, app.cfg.video.zoom);
    if (!app.cfg.video.transitions) for (shot_plan) |*x| {
        x.transition = .{};
    };
    var n_transitions: usize = 0;
    for (shot_plan) |x| {
        if (x.transition.kind != .cut) n_transitions += 1;
    }

    // 分段合成与编码（C1）。
    st.mark(a, "编码");
    const encoder = compose.pickEncoder(a, io, &app.cfg, draft);
    const conc: usize = @max(1, app.cfg.video.concurrency);
    const settings: compose.EncodeSettings = .{
        .encoder = encoder,
        .crf = if (draft) 30 else app.cfg.video.crf,
        .fps = sb.fps,
        .draft = draft,
        .vaapi_device = app.cfg.video.vaapi_device,
        .threads = @intCast(@max(2, cpuCount() / conc)),
    };
    sys.log("编码", "编码器 {s}，并发 {d}，转场 {d} 处，字幕 {s}", .{ @tagName(encoder), conc, n_transitions, if (cue_pages.len > 0) "烧进画面" else "外挂" });
    const clip_dir = join(a, &.{ work, "clips" });
    try sys.mkdirp(io, clip_dir);
    var clip_paths = try a.alloc([]const u8, kept_idx.items.len);
    var specs: std.ArrayList(compose.ClipSpec) = .empty;
    const scene_specs = try a.alloc(compose.Scene, kept_idx.items.len);
    const scene_keys = try a.alloc([]const u8, kept_idx.items.len);
    for (kept_idx.items, 0..) |oi, k| {
        const r = f.results[oi].?;
        const so = tl.scenes[k];
        const animate = app.cfg.video.animate;
        scene_specs[k] = .{
            .bases = r.bases,
            .base_width = r.base_width,
            .base_height = r.base_height,
            // 不做逐元素入场时，固定层就是完整的文字层（按步整页淡入）。
            .fixed = if (animate) r.fixed else r.overlays,
            .elements = if (animate) r.elements else &.{},
            .step_starts = so.step_starts,
            .frames = so.frames,
            .shot = shot_plan[k].shot,
        };
        var kp: std.ArrayList([]const u8) = .empty;
        const sh = shot_plan[k].shot;
        try kp.appendSlice(a, &.{ r.key, @tagName(sh.kind), @tagName(encoder), if (animate) "anim" else "flat" });
        try kp.append(a, try std.fmt.allocPrint(a, "{d}|{d}x{d}|{d}|{d}|{d:.4}|{d:.4}|{any}|{d:.3}|{any}", .{ so.frames, size.width, size.height, sb.fps, settings.crf, sh.amount, sh.zoom, sh.auto_focus, app.cfg.video.crossfade, draft }));
        if (sh.focus) |fc| try kp.append(a, try std.fmt.allocPrint(a, "{d:.4},{d:.4}", .{ fc[0], fc[1] }));
        for (so.step_starts) |x| try kp.append(a, try std.fmt.allocPrint(a, "{d:.3}", .{x}));
        scene_keys[k] = common.hashHex(a, kp.items);
    }
    for (kept_idx.items, 0..) |oi, k| {
        const s = sb.scenes[oi];
        const so = tl.scenes[k];
        const tr = shot_plan[k].transition;
        // 这个画面里的字幕（相对画面开头）。
        var scue: std.ArrayList(compose.Cue) = .empty;
        if (cue_pages.len == cues.len) {
            for (cues, 0..) |c, ci| {
                if (c.end <= so.start or c.start >= so.start + so.duration) continue;
                try scue.append(a, .{ .start = @max(0, c.start - so.start), .end = @min(so.duration, c.end - so.start), .page = cue_pages[ci] });
            }
        }
        var kp: std.ArrayList([]const u8) = .empty;
        try kp.append(a, scene_keys[k]);
        // 转场画进这一段的开头：缓存键要包含前一个画面（Y1、W3）。
        try kp.append(a, try std.fmt.allocPrint(a, "{s}|{d:.3}", .{ @tagName(tr.kind), tr.seconds }));
        if (tr.kind != .cut and k > 0) try kp.append(a, scene_keys[k - 1]);
        // 字幕页按它在 work 里的相对路径记（路径里的散列已含字幕文字）：出片目录换了位置也能命中缓存。
        for (scue.items) |c| {
            const rel = if (std.mem.startsWith(u8, c.page, work)) c.page[work.len..] else c.page;
            try kp.append(a, try std.fmt.allocPrint(a, "{d:.3}-{d:.3}:{s}", .{ c.start, c.end, rel }));
        }
        const path = try std.fmt.allocPrint(a, "{s}/{s}-{s}.mp4", .{ clip_dir, s.id, common.hashHex(a, kp.items) });
        clip_paths[k] = path;
        if (sys.exists(io, path)) continue;
        try specs.append(a, .{
            .out = path,
            .width = size.width,
            .height = size.height,
            .scene = scene_specs[k],
            .prev = if (k > 0 and tr.kind != .cut) scene_specs[k - 1] else null,
            .transition = tr,
            .subtitles = scue.items,
            .look = .{ .crossfade = app.cfg.video.crossfade },
            .settings = settings,
            .ffmpeg = app.cfg.paths.ffmpeg,
            .log_path = try std.fmt.allocPrint(a, "{s}.log", .{path}),
        });
    }
    sys.log("编码", "共 {d} 段，缓存命中 {d} 段", .{ kept_idx.items.len, kept_idx.items.len - specs.items.len });
    if (specs.items.len > 0) {
        const errs = try a.alloc(?[]const u8, specs.items.len);
        @memset(errs, null);
        var done = std.atomic.Value(usize).init(0);
        sys.parallelFor(conc, specs.items.len, ClipJob{ .io = io, .specs = specs.items, .errors = errs, .done = &done }, ClipJob.work);
        for (errs, 0..) |e, i| if (e) |name| app.problems.add("片段 {s} 编码失败：{s}（日志：{s}）", .{ std.fs.path.basename(specs.items[i].out), name, specs.items[i].log_path });
        if (!app.problems.ok()) return stopped(app, work, &st, &engine, false);
    }

    // 拼接、封装（C1、C3、C4）。
    st.mark(a, "封装");
    const video_only = join(a, &.{ work, "video.mp4" });
    encode.concat(a, io, app.cfg.paths.ffmpeg, clip_paths, join(a, &.{ work, "clips.txt" }), video_only) catch |e| {
        app.problems.add("拼接失败：{s}", .{@errorName(e)});
        return stopped(app, work, &st, &engine, false);
    };
    const meta_path = join(a, &.{ work, "metadata.txt" });
    const description = try std.fmt.allocPrint(a, "{s}（{s}）。{s}。", .{ sb.title, sb.date, app.cfg.video.ai_label });
    try sys.writeAtomic(io, a, meta_path, try encode.metadataFile(a, .{ .title = sb.title, .date = sb.date, .comment = app.cfg.video.ai_label, .description = description, .chapters = chapters.items }));
    try sys.mkdirp(io, out_dir);
    const video = try std.fmt.allocPrint(a, "{s}/{s}.mp4", .{ out_dir, sb.id });
    encode.mux(a, io, app.cfg.paths.ffmpeg, video_only, audio_path, meta_path, video) catch |e| {
        app.problems.add("封装失败：{s}", .{@errorName(e)});
        return stopped(app, work, &st, &engine, false);
    };

    // 外挂字幕、章节清单、封面。
    st.mark(a, "字幕与封面");
    const srt_path = try std.fmt.allocPrint(a, "{s}/{s}.srt", .{ out_dir, sb.id });
    {
        var aw: std.Io.Writer.Allocating = .init(a);
        try subtitle.writeSrt(&aw.writer, cues);
        try sys.writeAtomic(io, a, srt_path, aw.written());
    }
    const chapters_path = try std.fmt.allocPrint(a, "{s}/{s}.chapters.txt", .{ out_dir, sb.id });
    try sys.writeAtomic(io, a, chapters_path, try encode.chaptersText(a, chapters.items));
    // 封面（B9）：本期片名最醒目，配主图；另出一张 1280×720 的。做不出来时退回片头画面（C4）。
    const cover_path = try std.fmt.allocPrint(a, "{s}/{s}.jpg", .{ out_dir, sb.id });
    const cover_small = try std.fmt.allocPrint(a, "{s}/{s}-720.jpg", .{ out_dir, sb.id });
    cover: {
        const png = join(a, &.{ work, "cover", "cover.png" });
        var tmp_problems = common.Problems.init(a);
        if (frames.renderCover(&ctx, frames.mainImage(&ctx, &tmp_problems), png)) {
            const r1 = sys.run(a, io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", png, "-vf", try std.fmt.allocPrint(a, "scale={d}:{d}:flags=lanczos", .{ size.width, size.height }), "-q:v", "2", cover_path }, .{ .timeout_s = 60 });
            const r2 = sys.run(a, io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", png, "-vf", "scale=1280:720:flags=lanczos", "-q:v", "2", cover_small }, .{ .timeout_s = 60 });
            if (r1.ok and r2.ok) break :cover;
        } else |_| {}
        const r0 = f.results[kept_idx.items[0]].?;
        var cover_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer cover_arena.deinit();
        compose.still(cover_arena.allocator(), io, app.cfg.paths.ffmpeg, r0.bases[0], r0.base_width, r0.base_height, r0.overlays[0], size.width, size.height, cover_path) catch |e| {
            try st.warnings.append(a, try std.fmt.allocPrint(a, "封面没有做出来：{s}", .{@errorName(e)}));
        };
    }

    // 时间线记录（T3）。
    {
        const SO = struct { id: []const u8, template: []const u8, start: f64, duration: f64, frames: u64, step_starts: []const f64, transition: []const u8, motion: []const u8 };
        const LO = struct { scene: []const u8, line: usize, start: f64, end: f64, voice: []const u8, text: []const u8, speech: []const u8, audio: []const u8 };
        var so: std.ArrayList(SO) = .empty;
        for (tl.scenes, 0..) |x, k| {
            const s = sb.scenes[kept_idx.items[k]];
            try so.append(a, .{ .id = s.id, .template = s.template.name, .start = x.start, .duration = x.duration, .frames = x.frames, .step_starts = x.step_starts, .transition = @tagName(shot_plan[k].transition.kind), .motion = @tagName(shot_plan[k].shot.kind) });
        }
        var lo: std.ArrayList(LO) = .empty;
        for (tl.lines) |l| {
            const oi = kept_idx.items[l.scene];
            const plan = blk: {
                for (plans) |p| if (p.scene == oi and p.index == l.index) break :blk p;
                unreachable;
            };
            try lo.append(a, .{ .scene = sb.scenes[oi].id, .line = l.index, .start = l.start, .end = l.end, .voice = plan.voice, .text = plan.text, .speech = plan.speech.text, .audio = line_clip[oi][l.index].path });
        }
        try sys.writeAtomic(io, a, join(a, &.{ work, "timeline.json" }), try common.stringifyPretty(a, .{ .fps = tl.fps, .total = tl.total, .total_frames = tl.total_frames, .speed = speed, .scenes = so.items, .lines = lo.items, .chapters = chapters.items }));
    }
    // 联络表的输入（R4：work/frames.json），以及实际时间线上的质量提示与节奏指标（R2、R3）。
    try sheet.writeFrames(a, io, work, sb, tl, kept_idx.items, f.results);
    const trans_names = try a.alloc([]const u8, shot_plan.len);
    for (shot_plan, trans_names) |x, *n| n.* = @tagName(x.transition.kind);
    const quality = try lint.review(a, io, &app.cfg, sb, tl, keep, trans_names, false);

    // 成片检查（Q1、R1）。
    st.mark(a, "成片检查");
    const layout = try layoutIssues(a, &sb, f, kept_idx.items);
    const target: ?[2]f64 = if (sb.target) |t| .{ t.seconds * (1 - t.tolerance), t.seconds * (1 + t.tolerance) } else null;
    const report = try check.run(a, io, &app.cfg, .{
        .video = video,
        .width = size.width,
        .height = size.height,
        .fps = sb.fps,
        .target = target,
        .draft = draft,
        .silent_audio = silent_audio,
        .expect_chapters = chapters.items.len,
        .ai_label = app.cfg.video.ai_label,
        .intended_silences = try timeline.silences(a, tl, 0.05),
        .cues = cues,
        .overflow = f.overflow,
        .layout = layout.issues,
        .layout_boxes = layout.boxes,
    });
    try sys.writeAtomic(io, a, join(a, &.{ work, "check.json" }), try common.stringifyPretty(a, report));
    st.mark(a, "完成");
    for (report.items) |it| {
        if (!it.passed and !it.advisory) app.problems.add("成片检查“{s}”不合格：{s}", .{ it.name, it.detail });
    }
    sys.log("出片", "{s}：{s}，{s}（{d:.1} 秒）", .{ if (report.passed) "完成" else "成片检查不合格", video, common.clock(a, tl.total), tl.total });

    const body = .{
        .ok = report.passed,
        .problems = app.problems.slice(),
        .video = video,
        .srt = srt_path,
        .cover = cover_path,
        .cover_720 = cover_small,
        .chapters = chapters_path,
        .duration = tl.total,
        .transitions = n_transitions,
        .subtitles_burned = cue_pages.len > 0,
        .scenes = kept_idx.items.len,
        .dropped = dropped.items,
        .added = added.items,
        .speed = speed,
        .encoder = @tagName(encoder),
        .loudness = loud,
        .music = music.credits,
        .speech = SpeechReport{ .stats = engine.stats, .fallback = st.fallback },
        .evidence = .{ .checked = evidence_checked, .unknown = evidence_unknown },
        .warnings = st.warnings.items,
        .hints = quality.hints,
        .metrics = quality.metrics,
        .timings = st.timings.items,
        .check = report,
        .render_json = join(a, &.{ work, "render.json" }),
    };
    writeRenderJson(app, work, body);
    return .{ .ok = report.passed, .body = try common.stringify(a, body) };
}

// ───────────────────────────── 单独的成片检查 ─────────────────────────────

pub fn checkCmd(app: *App) !Reply {
    const a = app.arena;
    const video = sys.absolute(app.io, a, app.expand(try app.need("video", "成片路径")));
    if (!sys.exists(app.io, video)) return app.fail("成片不存在：{s}", .{video});
    const dir = std.fs.path.dirname(video) orelse ".";
    const stem = std.fs.path.stem(video);
    // 分镜：请求里给的，或出片时保存的 work/storyboard.json。
    if (common.field(app.req, "storyboard") == null) {
        try app.req.put(a, "storyboard", .{ .string = join(a, &.{ dir, "work", "storyboard.json" }) });
    }
    const sb = (try app.loadStoryboard()).sb;
    const tl_path = app.str("timeline") orelse join(a, &.{ dir, "work", "timeline.json" });
    const srt_path = app.str("srt") orelse try std.fmt.allocPrint(a, "{s}/{s}.srt", .{ dir, stem });
    const draft = app.flag("draft");
    var intended: std.ArrayList([2]f64) = .empty;
    var expect_chapters: usize = @max(1, sb.chapters.len);
    if (sys.readFile(app.io, a, tl_path, 64 << 20)) |bytes| {
        const v = try common.parse(a, bytes);
        const o = common.getObject(v) orelse return app.fail("时间线文件不对：{s}", .{tl_path});
        const total = common.num(o, "total") orelse 0;
        var cursor: f64 = 0;
        if (common.array(o, "lines")) |ls| for (ls) |lv| {
            const lo = common.getObject(lv) orelse continue;
            const s = common.num(lo, "start") orelse continue;
            const e = common.num(lo, "end") orelse continue;
            if (s - cursor > 0.05) try intended.append(a, .{ cursor, s });
            cursor = @max(cursor, e);
        };
        if (total - cursor > 0.05) try intended.append(a, .{ cursor, total });
        if (common.array(o, "chapters")) |cs| expect_chapters = cs.len;
    } else |_| sys.warn("检查", "没有时间线 {s}：停顿以外的静音按全片判断", .{tl_path});
    const cues = if (sys.readFile(app.io, a, srt_path, 16 << 20)) |bytes| try check.parseSrt(a, bytes) else |_| &[_]subtitle.Cue{};
    const target: ?[2]f64 = if (sb.target) |t| .{ t.seconds * (1 - t.tolerance), t.seconds * (1 + t.tolerance) } else null;
    const report = try check.run(a, app.io, &app.cfg, .{
        .video = video,
        .width = if (draft) 640 else sb.width,
        .height = if (draft) 360 else sb.height,
        .fps = sb.fps,
        .target = target,
        .draft = draft,
        .silent_audio = app.flag("silent"),
        .expect_chapters = expect_chapters,
        .ai_label = app.cfg.video.ai_label,
        .intended_silences = intended.items,
        .cues = cues,
    });
    for (report.items) |it| {
        if (!it.passed and !it.advisory) app.problems.add("“{s}”不合格：{s}", .{ it.name, it.detail });
    }
    return .{ .ok = report.passed, .body = try common.stringify(a, .{ .ok = report.passed, .problems = app.problems.slice(), .passed = report.passed, .duration = report.duration, .loudness = report.loudness, .items = report.items }) };
}

// ───────────────────────────── 预览一个画面（K2 preview_scene） ─────────────────────────────

pub fn previewCmd(app: *App) !Reply {
    const a = app.arena;
    const io = app.io;
    const tname = try app.need("template", "画面模板名");
    const t = catalog.find(tname) orelse return app.fail("没有模板“{s}”（可用：{s}）", .{ tname, catalog.names(a) });
    const data = common.field(app.req, "data") orelse return app.fail("请求缺少 data（模板数据）", .{});
    const assets = common.field(app.req, "assets") orelse json.Value{ .object = .empty };
    const root = if (app.str("root")) |r| sys.absolute(io, a, app.expand(r)) else sys.cwd(io, a);

    // 步数：不写时取模板允许的最多步数。
    var steps: i64 = 1;
    if (common.int(app.req, "steps")) |n| {
        steps = n;
    } else {
        // 先按素材数出数组项与标注、数据点的个数。
        var o2 = app.options(root);
        o2.require_bookends = false;
        var tmp = common.Problems.init(a);
        var assets_map: std.StringArrayHashMapUnmanaged(storyboard.Asset) = .empty;
        if (common.getObject(assets)) |ao| {
            var it = ao.iterator();
            while (it.next()) |e| if (storyboard.parseAsset(a, e.key_ptr.*, e.value_ptr.*, "assets", o2, root, &tmp)) |x| try assets_map.put(a, e.key_ptr.*, x);
        }
        const Lookup = struct {
            m: *const std.StringArrayHashMapUnmanaged(storyboard.Asset),
            fn f(ctx: *const anyopaque, id: []const u8) ?catalog.AssetInfo {
                const self: *const @This() = @ptrCast(@alignCast(ctx));
                const x = self.m.get(id) orelse return null;
                return .{ .kind = x.kind, .count = switch (x.kind) {
                    .image => 1,
                    .map => x.pins.len,
                    .chart => x.points.len,
                } };
            }
        };
        const lk: Lookup = .{ .m = &assets_map };
        const counts = catalog.validateData(a, t, data, "data", .{ .ctx = &lk, .lookup = Lookup.f }, &tmp);
        steps = catalog.maxSteps(t, counts);
    }
    var scene: json.ObjectMap = .empty;
    try scene.put(a, "id", .{ .string = "preview" });
    try scene.put(a, "template", .{ .string = tname });
    try scene.put(a, "data", data);
    try scene.put(a, "steps", .{ .integer = steps });
    try scene.put(a, "min_seconds", .{ .integer = 1 });
    var scenes = json.Array.init(a);
    try scenes.append(.{ .object = scene });
    var top: json.ObjectMap = .empty;
    try top.put(a, "version", .{ .integer = storyboard.current_version });
    try top.put(a, "id", .{ .string = "preview" });
    try top.put(a, "title", .{ .string = app.str("title") orelse "预览" });
    try top.put(a, "date", .{ .string = app.str("date") orelse sys.today(a) });
    if (app.str("program")) |p| try top.put(a, "program", .{ .string = p });
    if (app.str("look")) |lk| try top.put(a, "look", .{ .string = lk });
    try top.put(a, "assets", assets);
    try top.put(a, "scenes", .{ .array = scenes });
    var opts = app.options(root);
    opts.require_bookends = false;
    opts.max_scene_seconds = null;
    const sb = storyboard.load(a, .{ .object = top }, opts, &app.problems) orelse return Failed;

    const full = app.flag("full");
    const size: frames.Size = if (full) .{ .width = 1920, .height = 1080 } else .{ .width = 960, .height = 540 };
    const scene_json_ctx_work = join(a, &.{ app.expand("$ZZ_HOME/cache"), "preview" });
    const tdir = app.expand(app.cfg.paths.templates);
    const ctx: frames.Context = .{
        .arena = a,
        .io = io,
        .cfg = &app.cfg,
        .env = app.env,
        .sb = &sb,
        .work = scene_json_ctx_work,
        .size = size,
        .templates_hash = frames.templatesHash(a, io, tdir),
        .places = app.places(),
    };
    const sj = try frames.sceneJson(&ctx, sb.scenes[0], &app.problems);
    if (!app.problems.ok()) return Failed;
    const r = frames.renderScene(&ctx, sb.scenes[0], sj) catch |e| return app.fail("画面渲染失败：{s}（Typst 的报错见标准错误）", .{@errorName(e)});
    const out_dir = if (app.str("out")) |o| sys.absolute(io, a, app.expand(o)) else try std.fmt.allocPrint(a, "{s}/frames/{s}", .{ scene_json_ctx_work, r.key });
    try sys.mkdirp(io, out_dir);
    var images: std.ArrayList([]const u8) = .empty;
    for (r.overlays, 0..) |ov, k| {
        const b = r.bases[@min(k, r.bases.len - 1)];
        const p = try std.fmt.allocPrint(a, "{s}/{s}-step{d}.png", .{ out_dir, tname, k + 1 });
        var still_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer still_arena.deinit();
        compose.still(still_arena.allocator(), io, app.cfg.paths.ffmpeg, b, r.base_width, r.base_height, ov, size.width, size.height, p) catch |e| return app.fail("合成预览图失败：{s}", .{@errorName(e)});
        try images.append(a, p);
    }
    return app.ok(.{ .ok = true, .template = tname, .steps = steps, .images = images.items, .overflow = r.overflow, .overflowed = r.overflow.len > 0 });
}

// ───────────────────────────── 一句配音与健康检查（S9） ─────────────────────────────

fn voiceOf(app: *App, v: []const u8) []const u8 {
    return app.cfg.voiceFor(v) orelse v;
}

pub fn speakCmd(app: *App) !Reply {
    const a = app.arena;
    const text = try app.need("text", "显示文字");
    const role = app.str("voice") orelse "anchor";
    const sp = app.speechOf(text, app.str("speech"));
    const backend = try backendOf(app, false);
    const speed = common.num(app.req, "speed") orelse app.speedFor(role);
    var engine = speech.Engine.init(a, app.io, &app.cfg, app.env, backend, app.expand("$ZZ_HOME/cache/speech.log"));
    engine.environ = app.environ;
    const reqs = [_]speech.Request{.{ .id = "speak", .text = sp.text, .voice = voiceOf(app, role), .role = role, .speed = speed, .chars_per_second = app.rateFor(role) * speed / app.speedFor(role) }};
    var clips = [_]?speech.Clip{null};
    engine.synthesize(&reqs, &clips, &app.problems) catch {
        if (app.problems.ok()) app.problems.add("没有合成出来", .{});
        return .{ .ok = false, .body = try common.stringify(a, .{ .ok = false, .problems = app.problems.slice(), .pending = engine.pending.items, .backend = engine.stats.backend }) };
    };
    const c = clips[0] orelse return app.fail("没有合成出来", .{});
    return app.ok(.{ .ok = true, .file = c.path, .duration = c.duration, .speech = sp.text, .voice = reqs[0].voice, .cached = c.cached, .backend = engine.stats.backend, .host = engine.stats.host, .model = engine.stats.model, .chars = c.chars });
}

pub fn healthCmd(app: *App) !Reply {
    const a = app.arena;
    const role = app.str("voice") orelse "anchor";
    const backend = try backendOf(app, false);
    if (backend == .external) return app.fail("external 后端由调用方合成，zz 这边没有健康检查：请直接试调用方的配音函数", .{});
    const text = app.str("text") orelse "这是真真的配音健康检查。今天是十二月十六日，现在测试一句话。";
    var engine = speech.Engine.init(a, app.io, &app.cfg, app.env, backend, app.expand("$ZZ_HOME/cache/health.log"));
    engine.environ = app.environ;
    engine.no_cache = true;
    const reqs = [_]speech.Request{.{ .id = "health", .text = text, .voice = voiceOf(app, role), .role = role, .speed = app.speedFor(role), .chars_per_second = app.rateFor(role) }};
    var clips = [_]?speech.Clip{null};
    const t0 = sys.now();
    engine.synthesize(&reqs, &clips, &app.problems) catch {};
    const wall = sys.now() - t0;
    const s = engine.stats;
    const c = clips[0] orelse {
        if (app.problems.ok()) app.problems.add("配音健康检查失败：没有合成出来", .{});
        return .{ .ok = false, .body = try common.stringify(a, .{ .ok = false, .problems = app.problems.slice(), .backend = s.backend, .seconds = wall, .log = engine.log_path }) };
    };
    sys.log("健康检查", "{s}：{s}，{s}，音色 {s}，合成 {d:.2} 秒的声音用时 {d:.1} 秒", .{ s.host orelse "本机", s.model orelse "", s.device orelse "", reqs[0].voice, c.duration, wall });
    return app.ok(.{ .ok = true, .backend = s.backend, .host = s.host, .model = s.model, .device = s.device, .voice = reqs[0].voice, .duration = c.duration, .seconds = @round(wall * 100) / 100, .load_seconds = s.load_seconds, .file = c.path });
}

/// 收下调用方合成的配音（external 后端）：`{"items": [{text, voice, speed, file, chars?, id?, seed?}]}`。
/// 每项照 render、speak 结果里 pending 的一项原样带回，另加 file（音频文件）。
pub fn importSpeechCmd(app: *App) !Reply {
    const a = app.arena;
    const items = common.array(app.req, "items") orelse return app.fail("要给 items：[{{text, voice, speed, file, chars?}}]，每项照 pending 的一项带回，另加 file", .{});
    if (items.len == 0) return app.fail("items 是空的", .{});
    var engine = speech.Engine.init(a, app.io, &app.cfg, app.env, .external, app.expand("$ZZ_HOME/cache/speech.log"));
    const Done = struct { id: []const u8, file: []const u8, duration: f64, chars: bool };
    var done: std.ArrayList(Done) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    for (items, 0..) |v, i| {
        const it = json.parseFromValueLeaky(speech.Import, a, v, .{ .ignore_unknown_fields = true }) catch |e| {
            app.problems.add("items[{d}]：格式不对（{s}）：要有 text、voice、file，speed 是数", .{ i, @errorName(e) });
            continue;
        };
        const speed = it.speed orelse app.speedFor(it.voice);
        var one = it;
        one.voice = voiceOf(app, it.voice);
        if (engine.importOne(one, speed, &app.problems, &warnings)) |c| {
            try done.append(a, .{ .id = it.id, .file = c.path, .duration = @round(c.duration * 1000) / 1000, .chars = c.chars.len > 0 });
        }
    }
    sys.log("配音", "收下调用方的配音 {d} 句，不合格 {d} 句", .{ done.items.len, items.len - done.items.len });
    return .{ .ok = app.problems.ok(), .body = try common.stringify(a, .{ .ok = app.problems.ok(), .imported = done.items, .problems = app.problems.slice(), .warnings = warnings.items }) };
}

// ───────────────────────────── 测试 ─────────────────────────────

test "结果的 speech：统计照写，用了后备配音时多出原因与主配音的问题清单" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stats: speech.Stats = .{ .requested = 3, .cached = 1, .synthesized = 2, .backend = "local", .model = "Kokoro-82M-v1.1-zh" };
    try std.testing.expectEqualStrings(
        "{\"requested\":3,\"cached\":1,\"synthesized\":2,\"backend\":\"local\",\"model\":\"Kokoro-82M-v1.1-zh\",\"seconds\":0,\"fallback_used\":false}",
        try common.stringify(arena, SpeechReport{ .stats = stats, .fallback = null }),
    );
    try std.testing.expectEqualStrings(
        "{\"requested\":3,\"cached\":1,\"synthesized\":2,\"backend\":\"local\",\"model\":\"Kokoro-82M-v1.1-zh\",\"seconds\":0," ++
            "\"fallback_used\":true,\"fallback_reason\":\"配音工作进程（command）启动失败：连不上\",\"primary_problems\":[\"配音工作进程（command）启动失败：连不上\",\"配音“s03-1”合成失败：超时\"]}",
        try common.stringify(arena, SpeechReport{ .stats = stats, .fallback = .{
            .reason = "配音工作进程（command）启动失败：连不上",
            .primary_problems = &.{ "配音工作进程（command）启动失败：连不上", "配音“s03-1”合成失败：超时" },
        } }),
    );
}
