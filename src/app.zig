//! 命令共用的运行环境：请求、配置、地名库、出处原文与分镜读入。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const reading = @import("reading.zig");
const mapview = @import("mapview.zig");
const evidence = @import("evidence.zig");
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// 命令的结果：`body` 是完整的 JSON 文字（含 `ok`）。
pub const Reply = struct { ok: bool, body: []const u8 };

/// 命令出错时返回它，问题在 `App.problems` 里。
pub const Failed = error.Failed;

pub const App = struct {
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    env: config.Env,
    cfg: config.Config,
    req: json.ObjectMap,
    /// `--in` 给的文件（分镜的相对路径按它所在目录解析）。
    in_path: ?[]const u8,
    problems: common.Problems,
    places_cache: ?mapview.Places = null,
    lexicon_cache: ?[]const reading.Entry = null,

    // ───────────── 请求取值 ─────────────

    pub fn str(app: *App, key: []const u8) ?[]const u8 {
        return common.str(app.req, key);
    }

    pub fn need(app: *App, key: []const u8, what: []const u8) error{Failed}![]const u8 {
        const v = common.field(app.req, key) orelse {
            app.problems.add("请求缺少 {s}（{s}）", .{ key, what });
            return Failed;
        };
        return switch (v) {
            .string => |s| if (std.mem.trim(u8, s, " \t\r\n").len == 0) blk: {
                app.problems.add("请求的 {s} 不能为空（{s}）", .{ key, what });
                break :blk Failed;
            } else s,
            else => blk: {
                app.problems.add("请求的 {s} 应当是文字（{s}），实际是{s}", .{ key, what, common.typeName(v) });
                break :blk Failed;
            },
        };
    }

    pub fn flag(app: *App, key: []const u8) bool {
        return common.boolean(app.req, key) orelse false;
    }

    pub fn fail(app: *App, comptime fmt: []const u8, args: anytype) error{Failed} {
        app.problems.add(fmt, args);
        return Failed;
    }

    pub fn expand(app: *App, p: []const u8) []const u8 {
        return config.expand(app.arena, app.env, p);
    }

    /// 结果写成 JSON。
    pub fn ok(app: *App, v: anytype) !Reply {
        return .{ .ok = true, .body = try common.stringify(app.arena, v) };
    }

    // ───────────── 读法、语速 ─────────────

    pub fn lexicon(app: *App) []const reading.Entry {
        if (app.lexicon_cache) |l| return l;
        const out = app.arena.alloc(reading.Entry, app.cfg.lexicon.len) catch return &.{};
        for (app.cfg.lexicon, out) |e, *o| o.* = .{ .text = e.text, .speech = e.speech, .check = e.check };
        app.lexicon_cache = out;
        return out;
    }

    /// 显示文字 → 配音文字（S14）。
    pub fn speechOf(app: *App, text: []const u8, given: ?[]const u8) reading.Speech {
        if (given) |s| return .{ .text = s, .segments = &.{} };
        return reading.toSpeech(app.arena, text, app.lexicon()) catch .{ .text = text, .segments = &.{} };
    }

    /// 角色或音色编号 → 每秒字数。直接给音色编号时，按用到它的角色算。
    pub fn rateFor(app: *App, role: []const u8) f64 {
        const c = app.cfg;
        if (c.voiceFor(role) != null) return c.rateFor(role);
        for ([_][]const u8{ "anchor", "narrator", "quote" }) |r| {
            if (std.mem.eql(u8, c.voiceFor(r).?, role)) return c.rateFor(r);
        }
        for (c.speech.extra_voices) |p| if (std.mem.eql(u8, p.voice, role)) return p.chars_per_second;
        return 4.0;
    }

    /// 角色（或音色编号）的语速系数。
    pub fn speedFor(app: *App, role: []const u8) f64 {
        const c = app.cfg;
        if (c.voiceFor(role) != null) return c.speedFor(role);
        for ([_][]const u8{ "anchor", "narrator", "quote" }) |r| {
            if (std.mem.eql(u8, c.voiceFor(r).?, role)) return c.speedFor(r);
        }
        for (c.speech.extra_voices) |p| if (std.mem.eql(u8, p.voice, role)) return p.speed;
        return 1.0;
    }

    pub fn estimate(app: *App, text: []const u8, speech: ?[]const u8, role: []const u8) f64 {
        const sp = app.speechOf(text, speech);
        return utf8.spokenLen(sp.text) / @max(0.5, app.rateFor(role)) + app.cfg.speech.line_overhead;
    }

    // ───────────── 地名库与地图 ─────────────

    pub fn places(app: *App) *const mapview.Places {
        if (app.places_cache == null) app.places_cache = mapview.Places.load(app.arena, app.io, &app.cfg, app.env);
        return &app.places_cache.?;
    }

    // ───────────── 分镜 ─────────────

    fn resolverFileExists(ctx: *const anyopaque, p: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        return sys.exists(app.io, p);
    }
    fn resolverViewExists(ctx: *const anyopaque, v: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        return app.places().view(v) != null;
    }
    fn resolverPlaceExists(ctx: *const anyopaque, p: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        return app.places().locate(p) != null;
    }
    fn resolverRegionExists(ctx: *const anyopaque, view: []const u8, region: []const u8) bool {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        const v = app.places().view(view) orelse return false;
        return v.hasRegion(region);
    }
    fn resolverMapReview(ctx: *const anyopaque, view: []const u8) ?[]const u8 {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        const v = app.places().view(view) orelse return null; // 视野不存在另有报错
        return mapview.reviewProblem(app.arena, &app.cfg, v);
    }
    fn estimatorSeconds(ctx: *const anyopaque, text: []const u8, speech: ?[]const u8, role: []const u8) f64 {
        const app: *App = @ptrCast(@alignCast(@constCast(ctx)));
        return app.estimate(text, speech, role);
    }

    pub fn options(app: *App, root: []const u8) storyboard.Options {
        return .{
            .cfg = app.cfg,
            .root = root,
            .resolver = .{
                .ctx = app,
                .fileExists = resolverFileExists,
                .viewExists = resolverViewExists,
                .placeExists = resolverPlaceExists,
                .regionExists = resolverRegionExists,
                .mapReview = resolverMapReview,
            },
            .estimator = .{ .ctx = app, .seconds = estimatorSeconds },
            .max_scene_seconds = if (common.num(app.req, "max_scene_seconds")) |n| n else null,
        };
    }

    pub const Loaded = struct {
        value: json.Value,
        root: []const u8,
        /// 分镜文件的路径（直接给对象时为 null）。
        path: ?[]const u8,
    };

    /// 取请求里的分镜：`storyboard` 是对象或路径；请求本身带 `scenes` 时把整个请求当作分镜。
    pub fn storyboardValue(app: *App) error{Failed}!Loaded {
        const cwd = sys.cwd(app.io, app.arena);
        const in_dir = if (app.in_path) |p| (std.fs.path.dirname(sys.absolute(app.io, app.arena, p)) orelse cwd) else cwd;
        const root_given = if (app.str("root")) |r| sys.absolute(app.io, app.arena, r) else null;
        if (common.field(app.req, "storyboard")) |v| switch (v) {
            .string => |p| {
                const abs = sys.absolute(app.io, app.arena, p);
                const value = storyboard.readValue(app.arena, app.io, abs, &app.problems) orelse return Failed;
                return .{ .value = value, .root = root_given orelse (std.fs.path.dirname(abs) orelse cwd), .path = abs };
            },
            .object => return .{ .value = v, .root = root_given orelse cwd, .path = null },
            else => return app.fail("请求的 storyboard 应当是分镜对象或分镜文件的路径，实际是{s}", .{common.typeName(v)}),
        };
        if (common.field(app.req, "scenes") != null) {
            var copy: json.ObjectMap = .empty;
            var it = app.req.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "config") or std.mem.eql(u8, e.key_ptr.*, "max_scene_seconds")) continue;
                copy.put(app.arena, e.key_ptr.*, e.value_ptr.*) catch {};
            }
            return .{ .value = .{ .object = copy }, .root = root_given orelse in_dir, .path = app.in_path };
        }
        return app.fail("请求缺少 storyboard（分镜对象或分镜文件的路径）", .{});
    }

    pub fn loadStoryboard(app: *App) error{Failed}!struct { sb: storyboard.Storyboard, loaded: Loaded } {
        const loaded = try app.storyboardValue();
        const sb = storyboard.load(app.arena, loaded.value, app.options(loaded.root), &app.problems) orelse return Failed;
        return .{ .sb = sb, .loaded = loaded };
    }

    // ───────────── 出处原文（G1） ─────────────

    /// 按编号取原文：先看请求里的 `sources`，再读 `sources_dir/<编号>.txt`。
    pub fn source(app: *App, id: []const u8) ?[]const u8 {
        if (common.field(app.req, "sources")) |sv| if (common.getObject(sv)) |so| {
            if (common.str(so, id)) |t| return t;
        };
        const dir = app.str("sources_dir") orelse return null;
        if (std.mem.indexOfAny(u8, id, "/\\") != null or std.mem.startsWith(u8, id, ".")) return null;
        const p = std.fmt.allocPrint(app.arena, "{s}/{s}.txt", .{ app.expand(dir), id }) catch return null;
        return sys.readFile(app.io, app.arena, p, 32 << 20) catch null;
    }

    pub fn hasSources(app: *App) bool {
        return common.field(app.req, "sources") != null or app.str("sources_dir") != null;
    }

    /// 一组编号对应的原文；取不到的编号记进 `missing`。
    pub fn sourcesFor(app: *App, refs: []const []const u8, missing: *std.ArrayList([]const u8)) []const evidence.Source {
        var out: std.ArrayList(evidence.Source) = .empty;
        for (refs) |r| {
            if (app.source(r)) |t| {
                out.append(app.arena, .{ .id = r, .text = t }) catch {};
            } else missing.append(app.arena, r) catch {};
        }
        return out.items;
    }
};

/// 请求里的字符串数组。
pub fn stringList(arena: Allocator, v: ?json.Value) []const []const u8 {
    const items = switch (v orelse return &.{}) {
        .array => |a| a.items,
        .string => |s| return (arena.dupe([]const u8, &.{s}) catch &.{}),
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |it| if (it == .string) out.append(arena, it.string) catch {};
    return out.items;
}
