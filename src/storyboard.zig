//! 分镜脚本（F1～F4）：智能体与真真之间唯一的接口。
//!
//! 读入时先把 JSON 当作动态值逐项校验（问题用中文写明位置，F2），全部合格后再转成类型化的结构。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const utf8 = @import("utf8.zig");
const Problems = common.Problems;
const Allocator = std.mem.Allocator;

pub const current_version = 1;

pub const Line = struct {
    voice: []const u8,
    text: []const u8,
    speech: ?[]const u8 = null,
    step: u32 = 1,
    refs: []const []const u8 = &.{},
    /// 这一句之后的停顿（秒），覆盖默认值。
    pause: ?f64 = null,
};

/// 场间转场（Y1）：硬切、叠化、品牌红条擦过、推移。
pub const Transition = enum { cut, dissolve, wipe, push };

pub const Scene = struct {
    id: []const u8,
    template: *const catalog.Template,
    data: json.Value,
    steps: u32,
    motion: catalog.Motion,
    /// 分镜里写了 motion；没写时程序按 Y4 轮换运镜。
    motion_given: bool = false,
    /// 进入这个画面的转场；null 时按前后两个画面的模板取默认值。
    transition: ?Transition = null,
    lines: []Line,
    /// 模板最短秒数与分镜给的最短秒数中较大的。
    min_seconds: f64,
    priority: u32,
    /// 同一条稿件的几个画面写同一个 item，画面之间用句间停顿；不写时每个画面自成一条。
    item: ?[]const u8,
    /// 候补：时长不够时才用（A10）。
    reserve: bool,
};

pub const ChartPoint = struct { label: []const u8, value: f64, source: ?[]const u8 = null, evidence: ?[]const u8 = null };

pub const Asset = struct {
    id: []const u8,
    kind: catalog.AssetKind,
    /// 图片：解析成绝对路径的文件。
    file: ?[]const u8 = null,
    credit: ?[]const u8 = null,
    /// 地图：视野、着色、标注。
    view: ?[]const u8 = null,
    highlight: []const []const u8 = &.{},
    pins: []const []const u8 = &.{},
    /// 图表。
    chart_type: ?[]const u8 = null,
    title: ?[]const u8 = null,
    unit: ?[]const u8 = null,
    source: ?[]const u8 = null,
    points: []const ChartPoint = &.{},
    raw: json.Value,
};

pub const Chapter = struct { title: []const u8, start: []const u8 };

pub const Target = struct {
    seconds: f64,
    tolerance: f64 = 0.1,
    /// 删减与补候补之后仍超出范围时，允许在 ±5% 内调语速（A10，深度报告用）。
    adjust_speed: bool = false,
};

pub const Storyboard = struct {
    version: u32,
    id: []const u8,
    title: []const u8,
    date: []const u8,
    program: ?[]const u8,
    width: u32,
    height: u32,
    fps: u32,
    /// 画面风格；null 时用配置里的 video.look。
    look: ?config.Look = null,
    /// 角色 → 音色。分镜没写的角色用配置里的。
    voices: std.StringArrayHashMapUnmanaged([]const u8),
    chapters: []Chapter,
    assets: std.StringArrayHashMapUnmanaged(Asset),
    scenes: []Scene,
    target: ?Target,
    max_scene_seconds: ?f64,
    /// 相对路径的根目录。
    root: []const u8,
    raw: json.Value,

    pub fn sceneIndex(sb: Storyboard, id: []const u8) ?usize {
        for (sb.scenes, 0..) |s, i| if (std.mem.eql(u8, s.id, id)) return i;
        return null;
    }

    pub fn lookOf(sb: Storyboard, cfg: config.Config) config.Look {
        return sb.look orelse cfg.video.look;
    }

    pub fn voiceId(sb: Storyboard, cfg: config.Config, role: []const u8) ?[]const u8 {
        if (sb.voices.get(role)) |v| return v;
        return cfg.voiceFor(role);
    }
};

/// 估计一句话的秒数（由调用方用读法处理与配置的语速实现）。
pub const Estimator = struct {
    ctx: *const anyopaque,
    seconds: *const fn (ctx: *const anyopaque, text: []const u8, speech: ?[]const u8, role: []const u8) f64,
};

/// 查素材与地名的回调（地图视野、地名库由调用方提供）。
pub const Resolver = struct {
    ctx: *const anyopaque,
    fileExists: *const fn (ctx: *const anyopaque, path: []const u8) bool,
    viewExists: *const fn (ctx: *const anyopaque, view: []const u8) bool,
    placeExists: *const fn (ctx: *const anyopaque, place: []const u8) bool,
    regionExists: *const fn (ctx: *const anyopaque, view: []const u8, region: []const u8) bool,
    /// 地图视野没有经人确认（M5、P1）时返回原因，确认过返回 null。默认一律当作没确认。
    mapReview: *const fn (ctx: *const anyopaque, view: []const u8) ?[]const u8 = notReviewed,

    fn notReviewed(_: *const anyopaque, _: []const u8) ?[]const u8 {
        return "地图视野还没有经人与标准地图逐项比对确认";
    }
};

pub const Options = struct {
    cfg: config.Config,
    root: []const u8,
    resolver: Resolver,
    estimator: ?Estimator = null,
    /// 覆盖分镜里的 pacing.max_scene_seconds。
    max_scene_seconds: ?f64 = null,
    /// 是否要求片头片尾（J7）。只有预览单个画面时才关掉。
    require_bookends: bool = true,
    /// 出地图比对材料（zz map-review）时为真：不查视野是否经人确认。
    map_review: bool = false,
};

const top_fields = [_][]const u8{ "version", "id", "title", "date", "program", "format", "look", "voices", "chapters", "assets", "scenes", "target", "pacing", "root" };
const scene_fields = [_][]const u8{ "id", "template", "data", "steps", "motion", "transition", "lines", "min_seconds", "priority", "item", "reserve" };
const line_fields = [_][]const u8{ "voice", "text", "speech", "step", "refs", "pause" };

fn known(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn joinList(arena: Allocator, list: []const []const u8) []const u8 {
    return std.mem.join(arena, "、", list) catch "";
}

fn unknownFields(arena: Allocator, obj: json.ObjectMap, list: []const []const u8, at: []const u8, problems: *Problems) void {
    var it = obj.iterator();
    while (it.next()) |e| {
        if (!known(list, e.key_ptr.*)) {
            const where = if (at.len == 0) "顶层" else at;
            problems.add("{s}：没有“{s}”这个字段（可用：{s}）", .{ where, e.key_ptr.*, joinList(arena, list) });
        }
    }
}

fn validId(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    }
    return true;
}

fn validDate(s: []const u8) bool {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return false;
    for (s, 0..) |c, i| {
        if (i == 4 or i == 7) continue;
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn requireString(obj: json.ObjectMap, key: []const u8, at: []const u8, arena: Allocator, problems: *Problems) ?[]const u8 {
    const v = common.field(obj, key) orelse {
        problems.add("{s}：缺少必填字段", .{common.path(arena, at, key)});
        return null;
    };
    return switch (v) {
        .string => |s| if (s.len == 0) blk: {
            problems.add("{s}：不能为空", .{common.path(arena, at, key)});
            break :blk null;
        } else s,
        else => blk: {
            problems.add("{s}：应当是文字，实际是{s}", .{ common.path(arena, at, key), common.typeName(v) });
            break :blk null;
        },
    };
}

fn optString(obj: json.ObjectMap, key: []const u8, at: []const u8, arena: Allocator, problems: *Problems) ?[]const u8 {
    const v = common.field(obj, key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => blk: {
            problems.add("{s}：应当是文字，实际是{s}", .{ common.path(arena, at, key), common.typeName(v) });
            break :blk null;
        },
    };
}

fn optNumber(obj: json.ObjectMap, key: []const u8, at: []const u8, lo: f64, hi: f64, arena: Allocator, problems: *Problems) ?f64 {
    const v = common.field(obj, key) orelse return null;
    const n = common.toF64(v) orelse {
        problems.add("{s}：应当是数字，实际是{s}", .{ common.path(arena, at, key), common.typeName(v) });
        return null;
    };
    if (n < lo or n > hi) {
        problems.add("{s}：应在 {d} 到 {d} 之间，实际是 {d}", .{ common.path(arena, at, key), lo, hi, n });
        return null;
    }
    return n;
}

fn optInt(obj: json.ObjectMap, key: []const u8, at: []const u8, lo: i64, hi: i64, arena: Allocator, problems: *Problems) ?i64 {
    const v = common.field(obj, key) orelse return null;
    const n: i64 = switch (v) {
        .integer => |i| i,
        else => {
            problems.add("{s}：应当是整数，实际是{s}", .{ common.path(arena, at, key), common.typeName(v) });
            return null;
        },
    };
    if (n < lo or n > hi) {
        problems.add("{s}：应在 {d} 到 {d} 之间，实际是 {d}", .{ common.path(arena, at, key), lo, hi, n });
        return null;
    }
    return n;
}

fn stringArray(arena: Allocator, obj: json.ObjectMap, key: []const u8, at: []const u8, problems: *Problems) []const []const u8 {
    const v = common.field(obj, key) orelse return &.{};
    const items = switch (v) {
        .array => |a| a.items,
        else => {
            problems.add("{s}：应当是文字数组，实际是{s}", .{ common.path(arena, at, key), common.typeName(v) });
            return &.{};
        },
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (items, 0..) |item, i| switch (item) {
        .string => |s| out.append(arena, s) catch {},
        else => problems.add("{s}：应当是文字，实际是{s}", .{ common.pathIndex(arena, common.path(arena, at, key), i), common.typeName(item) }),
    };
    return out.items;
}

const AssetCtx = struct {
    assets: *const std.StringArrayHashMapUnmanaged(Asset),
    fn lookup(ctx: *const anyopaque, id: []const u8) ?catalog.AssetInfo {
        const self: *const AssetCtx = @ptrCast(@alignCast(ctx));
        const a = self.assets.get(id) orelse return null;
        return .{ .kind = a.kind, .count = switch (a.kind) {
            .image => 1,
            .map => a.pins.len,
            .chart => a.points.len,
        } };
    }
};

fn resolvePath(arena: Allocator, root: []const u8, p: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    return std.fs.path.join(arena, &.{ root, p }) catch p;
}

pub fn parseAsset(arena: Allocator, id: []const u8, v: json.Value, at: []const u8, opts: Options, root: []const u8, problems: *Problems) ?Asset {
    const obj = common.getObject(v) orelse {
        problems.add("{s}：应当是对象，实际是{s}", .{ at, common.typeName(v) });
        return null;
    };
    if (!validId(id)) problems.add("{s}：素材编号只能用字母、数字与 - _ .", .{at});
    const kind_s = requireString(obj, "kind", at, arena, problems) orelse return null;
    const kind = std.meta.stringToEnum(catalog.AssetKind, kind_s) orelse {
        problems.add("{s}.kind：不认识的素材种类“{s}”（可用：image、map、chart）", .{ at, kind_s });
        return null;
    };
    var a: Asset = .{ .id = id, .kind = kind, .raw = v };
    switch (kind) {
        .image => {
            unknownFields(arena, obj, &.{ "kind", "file", "credit", "width", "height", "url" }, at, problems);
            if (requireString(obj, "file", at, arena, problems)) |f| {
                a.file = resolvePath(arena, root, f);
                if (!opts.resolver.fileExists(opts.resolver.ctx, a.file.?)) {
                    problems.add("{s}.file：素材文件不存在：{s}", .{ at, a.file.? });
                }
            }
            if (requireString(obj, "credit", at, arena, problems)) |c| {
                if (common.hasUrl(c)) problems.add("{s}.credit：署名写媒体名，不写链接", .{at});
                a.credit = c;
            }
        },
        .map => {
            unknownFields(arena, obj, &.{ "kind", "view", "highlight", "pins" }, at, problems);
            a.view = requireString(obj, "view", at, arena, problems);
            if (a.view) |view| {
                if (!opts.resolver.viewExists(opts.resolver.ctx, view)) {
                    problems.add("{s}.view：没有“{s}”这个地图视野（可用：东亚、中国、日本、朝鲜半岛、东南亚、中亚、亚太、世界）", .{ at, view });
                }
            }
            a.highlight = stringArray(arena, obj, "highlight", at, problems);
            for (a.highlight, 0..) |h, i| {
                if (a.view) |view| if (!opts.resolver.regionExists(opts.resolver.ctx, view, h)) {
                    problems.add("{s}.highlight[{d}]：视野“{s}”里没有可着色的“{s}”", .{ at, i, view, h });
                };
            }
            a.pins = stringArray(arena, obj, "pins", at, problems);
            for (a.pins, 0..) |p, i| {
                if (!opts.resolver.placeExists(opts.resolver.ctx, p)) {
                    problems.add("{s}.pins[{d}]：地名库里查不到“{s}”（先用 locate 查）", .{ at, i, p });
                }
            }
        },
        .chart => {
            unknownFields(arena, obj, &.{ "kind", "type", "title", "unit", "source", "points" }, at, problems);
            a.chart_type = requireString(obj, "type", at, arena, problems);
            if (a.chart_type) |t| {
                if (!known(&.{ "bar", "line", "compare" }, t)) problems.add("{s}.type：图表种类只能是 bar（条形）、line（折线）、compare（前后对比），实际是“{s}”", .{ at, t });
            }
            a.title = requireString(obj, "title", at, arena, problems);
            if (a.title) |t| if (utf8.displayLen(t) > 20) problems.add("{s}.title：最多 20 字", .{at});
            a.unit = optString(obj, "unit", at, arena, problems);
            a.source = requireString(obj, "source", at, arena, problems);
            if (a.source) |s| if (common.hasUrl(s)) problems.add("{s}.source：来源写媒体或机构名，不写链接", .{at});
            const pts = common.array(obj, "points") orelse {
                problems.add("{s}.points：缺少数据点", .{at});
                return a;
            };
            const max: usize = if (a.chart_type != null and std.mem.eql(u8, a.chart_type.?, "bar")) 8 else 12;
            if (pts.len < 2 or pts.len > max) problems.add("{s}.points：应有 2 到 {d} 个数据点，实际 {d} 个", .{ at, max, pts.len });
            var list: std.ArrayList(ChartPoint) = .empty;
            for (pts, 0..) |pv, i| {
                const pat = common.pathIndex(arena, common.path(arena, at, "points"), i);
                const po = common.getObject(pv) orelse {
                    problems.add("{s}：应当是对象", .{pat});
                    continue;
                };
                unknownFields(arena, po, &.{ "label", "value", "source", "evidence" }, pat, problems);
                const label = requireString(po, "label", pat, arena, problems) orelse continue;
                if (utf8.displayLen(label) > 10) problems.add("{s}.label：最多 10 字", .{pat});
                const value = common.num(po, "value") orelse {
                    problems.add("{s}.value：缺少数值", .{pat});
                    continue;
                };
                list.append(arena, .{ .label = label, .value = value, .source = common.str(po, "source"), .evidence = common.str(po, "evidence") }) catch {};
            }
            a.points = list.items;
        },
    }
    return a;
}

/// 校验并转换。返回 null 时问题都在 `problems` 里。
pub fn load(arena: Allocator, raw: json.Value, opts: Options, problems: *Problems) ?Storyboard {
    const before = problems.slice().len;
    const obj = common.getObject(raw) orelse {
        problems.add("分镜应当是 JSON 对象，实际是{s}", .{common.typeName(raw)});
        return null;
    };

    // F4：先看版本，版本不对就不往下查。
    const version = common.field(obj, "version") orelse {
        problems.add("version：缺少分镜版本号（当前是 {d}）", .{current_version});
        return null;
    };
    if (version != .integer or version.integer != current_version) {
        problems.add("version：不支持的分镜版本（{s}）；本程序读第 {d} 版", .{ common.stringify(arena, version) catch "?", current_version });
        return null;
    }
    unknownFields(arena, obj, &top_fields, "", problems);

    var sb: Storyboard = .{
        .version = current_version,
        .id = requireString(obj, "id", "", arena, problems) orelse "",
        .title = requireString(obj, "title", "", arena, problems) orelse "",
        .date = requireString(obj, "date", "", arena, problems) orelse "",
        .program = optString(obj, "program", "", arena, problems),
        .width = 1920,
        .height = 1080,
        .fps = 25,
        .voices = .empty,
        .chapters = &.{},
        .assets = .empty,
        .scenes = &.{},
        .target = null,
        .max_scene_seconds = opts.max_scene_seconds,
        .root = opts.root,
        .raw = raw,
    };
    if (sb.id.len > 0 and !validId(sb.id)) problems.add("id：只能用字母、数字与 - _ .（会用作文件名）", .{});
    if (sb.date.len > 0 and !validDate(sb.date)) problems.add("date：应写成 2026-12-16 这样", .{});
    if (optString(obj, "root", "", arena, problems)) |r| sb.root = resolvePath(arena, opts.root, r);
    if (optString(obj, "look", "", arena, problems)) |lk| {
        sb.look = std.meta.stringToEnum(config.Look, lk);
        if (sb.look == null) problems.add("look：画面风格只能是 flat（平面）或 diorama（纸模沙盘）", .{});
    }

    if (common.field(obj, "format")) |fv| {
        if (common.getObject(fv)) |fo| {
            unknownFields(arena, fo, &.{ "width", "height", "fps" }, "format", problems);
            if (optInt(fo, "width", "format", 320, 3840, arena, problems)) |w| sb.width = @intCast(w);
            if (optInt(fo, "height", "format", 180, 2160, arena, problems)) |h| sb.height = @intCast(h);
            if (optInt(fo, "fps", "format", 10, 60, arena, problems)) |f| sb.fps = @intCast(f);
            if (sb.width % 2 != 0 or sb.height % 2 != 0) problems.add("format：宽高必须是偶数（yuv420p）", .{});
        } else problems.add("format：应当是对象", .{});
    }

    if (common.field(obj, "voices")) |vv| {
        if (common.getObject(vv)) |vo| {
            var it = vo.iterator();
            while (it.next()) |e| switch (e.value_ptr.*) {
                .string => |s| sb.voices.put(arena, e.key_ptr.*, s) catch {},
                else => problems.add("voices.{s}：应当是音色编号（文字）", .{e.key_ptr.*}),
            };
        } else problems.add("voices：应当是对象（角色 → 音色编号）", .{});
    }

    if (common.field(obj, "target")) |tv| {
        if (common.getObject(tv)) |to| {
            unknownFields(arena, to, &.{ "seconds", "tolerance", "adjust_speed" }, "target", problems);
            const secs = optNumber(to, "seconds", "target", 5, 4 * 3600, arena, problems);
            const tol = optNumber(to, "tolerance", "target", 0, 0.5, arena, problems) orelse 0.1;
            const adjust = common.boolean(to, "adjust_speed") orelse false;
            if (secs) |s| sb.target = .{ .seconds = s, .tolerance = tol, .adjust_speed = adjust } else problems.add("target.seconds：缺少目标秒数", .{});
        } else problems.add("target：应当是对象，例如 {{\"seconds\": 600, \"tolerance\": 0.1}}", .{});
    }
    if (common.field(obj, "pacing")) |pv| {
        if (common.getObject(pv)) |po| {
            unknownFields(arena, po, &.{"max_scene_seconds"}, "pacing", problems);
            if (sb.max_scene_seconds == null) sb.max_scene_seconds = optNumber(po, "max_scene_seconds", "pacing", 3, 120, arena, problems);
        } else problems.add("pacing：应当是对象", .{});
    }

    // 素材。
    var o2 = opts;
    o2.root = sb.root;
    if (common.field(obj, "assets")) |av| {
        if (common.getObject(av)) |ao| {
            var it = ao.iterator();
            while (it.next()) |e| {
                const at = std.fmt.allocPrint(arena, "assets.{s}", .{e.key_ptr.*}) catch "assets";
                if (parseAsset(arena, e.key_ptr.*, e.value_ptr.*, at, o2, sb.root, problems)) |a| sb.assets.put(arena, e.key_ptr.*, a) catch {};
            }
        } else problems.add("assets：应当是对象（素材编号 → 素材）", .{});
    }

    // 画面。
    const scene_values = common.array(obj, "scenes") orelse {
        problems.add("scenes：缺少画面列表", .{});
        return null;
    };
    if (scene_values.len == 0) problems.add("scenes：至少要有一个画面", .{});
    const asset_ctx: AssetCtx = .{ .assets = &sb.assets };
    const lookup: catalog.AssetLookup = .{ .ctx = &asset_ctx, .lookup = AssetCtx.lookup };
    var scenes: std.ArrayList(Scene) = .empty;
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    var image_use: std.StringArrayHashMapUnmanaged(usize) = .empty;
    for (scene_values, 0..) |sv, si| {
        const at = common.pathIndex(arena, "scenes", si);
        const so = common.getObject(sv) orelse {
            problems.add("{s}：应当是对象", .{at});
            continue;
        };
        unknownFields(arena, so, &scene_fields, at, problems);
        const id = requireString(so, "id", at, arena, problems) orelse "";
        if (id.len > 0) {
            if (!validId(id)) problems.add("{s}.id：只能用字母、数字与 - _ .", .{at});
            if (seen.get(id)) |prev| problems.add("{s}.id：编号“{s}”与 scenes[{d}] 重复", .{ at, id, prev }) else seen.put(arena, id, si) catch {};
        }
        const tname = requireString(so, "template", at, arena, problems) orelse continue;
        const t = catalog.find(tname) orelse {
            problems.add("{s}.template：没有模板“{s}”（可用：{s}）", .{ at, tname, catalog.names(arena) });
            continue;
        };
        if (!t.enabled) problems.add("{s}.template：模板 {s} 已停用：{s}", .{ at, t.name, t.disabled_reason });
        const data = common.field(so, "data") orelse blk: {
            problems.add("{s}.data：缺少画面数据", .{at});
            break :blk json.Value{ .object = .empty };
        };
        if (t.gate == .map_review and !opts.map_review) checkMapReview(data, &sb.assets, at, opts, problems);
        const check = catalog.validateData(arena, t, data, common.path(arena, at, "data"), lookup, problems);
        for (check.images.items) |img| {
            const gop = image_use.getOrPut(arena, img) catch continue;
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }
        const steps: u32 = @intCast(optInt(so, "steps", at, 1, 20, arena, problems) orelse 1);
        catalog.checkSteps(t, steps, check, at, problems);
        var motion = t.motion;
        if (optString(so, "motion", at, arena, problems)) |m| {
            motion = std.meta.stringToEnum(catalog.Motion, m) orelse blk: {
                problems.add("{s}.motion：不认识的运镜“{s}”（可用：none、push-in、pull-out、pan-left、pan-right）", .{ at, m });
                break :blk t.motion;
            };
        }
        const motion_given = common.field(so, "motion") != null;
        var transition: ?Transition = null;
        if (optString(so, "transition", at, arena, problems)) |tr| {
            transition = std.meta.stringToEnum(Transition, tr) orelse blk: {
                problems.add("{s}.transition：不认识的转场“{s}”（可用：cut、dissolve、wipe、push）", .{ at, tr });
                break :blk null;
            };
        }
        const min_given = optNumber(so, "min_seconds", at, 0, 600, arena, problems);
        const priority: u32 = @intCast(optInt(so, "priority", at, 0, 100, arena, problems) orelse 0);
        const item = optString(so, "item", at, arena, problems);
        const reserve = common.boolean(so, "reserve") orelse false;

        // 逐句。
        var lines: std.ArrayList(Line) = .empty;
        const line_values = common.array(so, "lines") orelse &.{};
        // 本来就没有配音的模板（例如段落转场 segment）用模板自带的最短秒数，不必再写。
        if (line_values.len == 0 and min_given == null and !t.silent) {
            problems.add("{s}.lines：没有配音的画面要写 min_seconds（segment 这类本来就没有配音的模板除外）", .{at});
        }
        var last_step: u32 = 1;
        var entered = std.bit_set.IntegerBitSet(32).initEmpty();
        for (line_values, 0..) |lv, li| {
            const lat = common.pathIndex(arena, common.path(arena, at, "lines"), li);
            const lo = common.getObject(lv) orelse {
                problems.add("{s}：应当是对象", .{lat});
                continue;
            };
            unknownFields(arena, lo, &line_fields, lat, problems);
            const role = requireString(lo, "voice", lat, arena, problems) orelse "anchor";
            if (sb.voices.get(role) == null and opts.cfg.voiceFor(role) == null) {
                problems.add("{s}.voice：角色“{s}”没有对应的音色（在 voices 里写，或用 anchor、narrator、quote）", .{ lat, role });
            }
            const text = requireString(lo, "text", lat, arena, problems) orelse continue;
            if (!std.unicode.utf8ValidateSlice(text)) problems.add("{s}.text：不是合法的 UTF-8 文字", .{lat});
            if (common.hasUrl(text)) problems.add("{s}.text：字幕里不能出现链接", .{lat});
            const speech = optString(lo, "speech", lat, arena, problems);
            const step: u32 = @intCast(optInt(lo, "step", lat, 1, 20, arena, problems) orelse last_step);
            if (step > steps) problems.add("{s}.step：画面只有 {d} 步，这里写了第 {d} 步", .{ lat, steps, step });
            if (step < last_step) problems.add("{s}.step：步号不能往回走（上一句是第 {d} 步）", .{ lat, last_step });
            if (li == 0 and step != 1) problems.add("{s}.step：第一句应从第 1 步开始", .{lat});
            if (step < 32) entered.set(step);
            last_step = @max(last_step, step);
            const refs = stringArray(arena, lo, "refs", lat, problems);
            const pause = optNumber(lo, "pause", lat, 0, 5, arena, problems);
            lines.append(arena, .{ .voice = role, .text = text, .speech = speech, .step = step, .refs = refs, .pause = pause }) catch {};
        }
        if (line_values.len > 0) {
            var k: u32 = 1;
            while (k <= steps and k < 32) : (k += 1) {
                if (!entered.isSet(k)) problems.add("{s}：第 {d} 步没有哪一句切进去（lines[].step 要覆盖 1 到 {d}）", .{ at, k, steps });
            }
        }
        scenes.append(arena, .{
            .id = id,
            .template = t,
            .data = data,
            .steps = steps,
            .motion = motion,
            .motion_given = motion_given,
            .transition = transition,
            .lines = lines.items,
            .min_seconds = @max(t.min_seconds, min_given orelse 0),
            .priority = priority,
            .item = item,
            .reserve = reserve,
        }) catch {};
    }
    sb.scenes = scenes.items;

    // 同一张图片全片最多用两次（J5）。
    var iu = image_use.iterator();
    while (iu.next()) |e| {
        if (e.value_ptr.* > 2) problems.add("assets.{s}：同一张图片全片最多用两次，这里用了 {d} 次", .{ e.key_ptr.*, e.value_ptr.* });
    }

    // 章节。
    if (common.array(obj, "chapters")) |chs| {
        var list: std.ArrayList(Chapter) = .empty;
        var last_index: ?usize = null;
        for (chs, 0..) |cv, ci| {
            const at = common.pathIndex(arena, "chapters", ci);
            const co = common.getObject(cv) orelse {
                problems.add("{s}：应当是对象 {{\"title\", \"start\"}}", .{at});
                continue;
            };
            unknownFields(arena, co, &.{ "title", "start" }, at, problems);
            const title = requireString(co, "title", at, arena, problems) orelse continue;
            const start = requireString(co, "start", at, arena, problems) orelse continue;
            const idx = sb.sceneIndex(start) orelse {
                problems.add("{s}.start：没有编号为“{s}”的画面", .{ at, start });
                continue;
            };
            if (last_index) |li| if (idx <= li) problems.add("{s}.start：章节要按画面顺序排列", .{at});
            last_index = idx;
            list.append(arena, .{ .title = title, .start = start }) catch {};
        }
        sb.chapters = list.items;
    } else if (common.field(obj, "chapters") != null) problems.add("chapters：应当是数组", .{});

    // 片头片尾与人工智能提示（J7）。
    if (opts.require_bookends and sb.scenes.len > 0) {
        const first = sb.scenes[0];
        const last = sb.scenes[sb.scenes.len - 1];
        if (!std.mem.eql(u8, first.template.name, "opening")) problems.add("scenes[0]：第一个画面必须是片头 opening（J7）", .{});
        if (!std.mem.eql(u8, last.template.name, "outro")) problems.add("scenes[{d}]：最后一个画面必须是片尾 outro（J7）", .{sb.scenes.len - 1});
        for ([_]Scene{ first, last }, [_][]const u8{ "片头", "片尾" }) |s, name| {
            var said = false;
            for (s.lines) |l| {
                if (std.mem.indexOf(u8, l.text, "人工智能") != null) said = true;
            }
            if (!said) problems.add("{s}画面“{s}”：配音里必须有一句说明由人工智能生成（例如“{s}”）", .{ name, s.id, opts.cfg.video.ai_label });
            // 片头片尾不能被时长调整删掉。
            if (s.priority != 0 or s.reserve) problems.add("{s}画面“{s}”：不能写 priority 或 reserve，时长调整时片头片尾不能删（J7）", .{ name, s.id });
        }
    }

    // 画面节奏（J5）：每一步的估计时长不超过上限。
    if (sb.max_scene_seconds) |limit| if (opts.estimator) |est| {
        for (sb.scenes, 0..) |s, si| {
            var step_secs = [_]f64{0} ** 21;
            for (s.lines) |l| step_secs[@min(l.step, 20)] += est.seconds(est.ctx, l.text, l.speech, l.voice) + opts.cfg.pauses.sentence_max;
            for (step_secs, 0..) |secs, k| {
                if (secs > limit) problems.add("scenes[{d}]（{s}）第 {d} 步约 {d:.1} 秒，超过 {d} 秒的上限：拆成几步或换画面（J5）", .{ si, s.id, k, secs, limit });
            }
        }
    };

    if (problems.slice().len > before) return null;
    return sb;
}

/// 地图画面所用的视野要经人确认、数据未变（M5、P1）；素材缺失等另有报错。
fn checkMapReview(data: json.Value, assets: *const std.StringArrayHashMapUnmanaged(Asset), at: []const u8, opts: Options, problems: *Problems) void {
    const o = common.getObject(data) orelse return;
    const id = common.str(o, "map") orelse return;
    const a = assets.get(id) orelse return;
    if (a.kind != .map) return;
    const view = a.view orelse return;
    if (opts.resolver.mapReview(opts.resolver.ctx, view)) |why| {
        problems.add("{s}.data.map：{s}，map 模板暂不能用这个视野（M5）。{s}", .{ at, why, catalog.map_howto });
    }
}

/// 读文件并解析成 JSON 值。
pub fn readValue(arena: Allocator, io: std.Io, file: []const u8, problems: *Problems) ?json.Value {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 << 20)) catch |e| {
        problems.add("读不了分镜文件 {s}：{s}", .{ file, @errorName(e) });
        return null;
    };
    return common.parse(arena, bytes) catch |e| {
        problems.add("分镜文件 {s} 不是合法的 JSON：{s}", .{ file, @errorName(e) });
        return null;
    };
}

// ───────────────────────────── 测试 ─────────────────────────────

const TestResolver = struct {
    fn fileExists(_: *const anyopaque, p: []const u8) bool {
        return !std.mem.endsWith(u8, p, "missing.jpg");
    }
    fn viewExists(_: *const anyopaque, v: []const u8) bool {
        return std.mem.eql(u8, v, "东亚");
    }
    fn placeExists(_: *const anyopaque, p: []const u8) bool {
        return std.mem.eql(u8, p, "东京");
    }
    fn regionExists(_: *const anyopaque, _: []const u8, r: []const u8) bool {
        return std.mem.eql(u8, r, "日本");
    }
};

fn testOptions() Options {
    const dummy = struct {
        const x: u8 = 0;
    };
    return .{
        .cfg = .{},
        .root = "/tmp",
        .resolver = .{ .ctx = &dummy.x, .fileExists = TestResolver.fileExists, .viewExists = TestResolver.viewExists, .placeExists = TestResolver.placeExists, .regionExists = TestResolver.regionExists },
    };
}

const good =
    \\{"version":1,"id":"t-1","title":"测试","date":"2026-12-16",
    \\ "voices":{"anchor":"zf_001"},
    \\ "chapters":[{"title":"片头","start":"s01"},{"title":"要闻","start":"s02"}],
    \\ "assets":{"img-1":{"kind":"image","file":"a.jpg","credit":"共同社"}},
    \\ "scenes":[
    \\  {"id":"s01","template":"opening","data":{"program":"晨间简报"},
    \\   "lines":[{"voice":"anchor","text":"本节目由人工智能生成。"}]},
    \\  {"id":"s02","template":"story","data":{"title":"日本拟提高自付比例","place":"东京","image":"img-1"},"steps":2,
    \\   "lines":[{"voice":"anchor","text":"日本政府15日公布方案。"},{"voice":"anchor","text":"70至74岁老人。","step":2,"refs":["A05"]}]},
    \\  {"id":"s03","template":"outro","data":{"text":"感谢收看"},
    \\   "lines":[{"voice":"anchor","text":"本节目由人工智能生成，感谢收看。"}]}
    \\ ]}
;

test "合格的分镜" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const v = try common.parse(arena, good);
    const sb = load(arena, v, testOptions(), &problems);
    if (!problems.ok()) {
        for (problems.slice()) |p| std.debug.print("{s}\n", .{p});
    }
    try std.testing.expect(sb != null);
    try std.testing.expectEqual(@as(usize, 3), sb.?.scenes.len);
    try std.testing.expectEqual(@as(u32, 2), sb.?.scenes[1].lines[1].step);
    try std.testing.expectEqualStrings("/tmp/a.jpg", sb.?.assets.get("img-1").?.file.?);
}

test "问题写明位置" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const bad = try std.mem.replaceOwned(u8, arena, good, "\"step\":2,\"refs\"", "\"step\":3,\"refs\"");
    const v = try common.parse(arena, bad);
    try std.testing.expect(load(arena, v, testOptions(), &problems) == null);
    var found = false;
    for (problems.slice()) |p| {
        if (std.mem.startsWith(u8, p, "scenes[1].lines[1].step")) found = true;
    }
    try std.testing.expect(found);
}

test "画面风格 look：不写时用配置，写错了报错" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const opts = testOptions();
    const plain = load(arena, try common.parse(arena, good), opts, &problems).?;
    try std.testing.expectEqual(config.Look.flat, plain.lookOf(opts.cfg));
    var cfg2 = opts.cfg;
    cfg2.video.look = .diorama;
    try std.testing.expectEqual(config.Look.diorama, plain.lookOf(cfg2));
    const with = try std.mem.replaceOwned(u8, arena, good, "\"date\":\"2026-12-16\",", "\"date\":\"2026-12-16\",\"look\":\"diorama\",");
    const sb = load(arena, try common.parse(arena, with), opts, &problems).?;
    try std.testing.expectEqual(config.Look.diorama, sb.lookOf(opts.cfg));
    const bad = try std.mem.replaceOwned(u8, arena, good, "\"date\":\"2026-12-16\",", "\"date\":\"2026-12-16\",\"look\":\"3d\",");
    try std.testing.expect(load(arena, try common.parse(arena, bad), opts, &problems) == null);
    var found = false;
    for (problems.slice()) |p| found = found or std.mem.startsWith(u8, p, "look：");
    try std.testing.expect(found);
}

test "版本不对给出明确报错" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const v = try common.parse(arena, "{\"version\":2,\"scenes\":[]}");
    try std.testing.expect(load(arena, v, testOptions(), &problems) == null);
    try std.testing.expectEqual(@as(usize, 1), problems.slice().len);
    try std.testing.expect(std.mem.indexOf(u8, problems.slice()[0], "不支持的分镜版本") != null);
}

const map_storyboard =
    \\{"version":1,"id":"t-map","title":"测试","date":"2026-12-17",
    \\ "assets":{"m":{"kind":"map","view":"东亚","highlight":["日本"],"pins":["东京"]}},
    \\ "scenes":[
    \\  {"id":"s01","template":"opening","data":{"program":"晨间简报"},
    \\   "lines":[{"voice":"anchor","text":"本节目由人工智能生成。"}]},
    \\  {"id":"s02","template":"map","data":{"map":"m"},
    \\   "lines":[{"voice":"anchor","text":"东京今天举行会谈。"}]},
    \\  {"id":"s03","template":"outro","data":{"text":"感谢收看"},
    \\   "lines":[{"voice":"anchor","text":"本节目由人工智能生成，感谢收看。"}]}
    \\ ]}
;

const ApprovedResolver = struct {
    fn mapReview(_: *const anyopaque, v: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, v, "东亚")) null else "没确认";
    }
};

test "地图画面：视野没确认时报错并说明怎么确认，确认了就通过" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = try common.parse(arena, map_storyboard);
    // 没有确认（默认）：报错，写明位置与确认办法。
    var problems = Problems.init(arena);
    try std.testing.expect(load(arena, v, testOptions(), &problems) == null);
    var text: std.ArrayList(u8) = .empty;
    for (problems.slice()) |p| try text.appendSlice(arena, p);
    try std.testing.expectEqual(@as(usize, 1), problems.slice().len);
    try std.testing.expect(std.mem.startsWith(u8, problems.slice()[0], "scenes[1].data.map："));
    try std.testing.expect(std.mem.indexOf(u8, text.items, "zz map-review") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "maps.approved") != null);
    // 视野确认过：通过。
    var opts = testOptions();
    opts.resolver.mapReview = ApprovedResolver.mapReview;
    var p2 = Problems.init(arena);
    const sb = load(arena, v, opts, &p2);
    for (p2.slice()) |p| std.debug.print("{s}\n", .{p});
    try std.testing.expect(sb != null);
    // 出比对材料时不查确认。
    var p3 = Problems.init(arena);
    var o3 = testOptions();
    o3.map_review = true;
    try std.testing.expect(load(arena, v, o3, &p3) != null);
    // 只声明、不用的地图素材不报这一条（与原来一样）。
    const unused = try std.mem.replaceOwned(u8, arena, map_storyboard, "\"template\":\"map\",\"data\":{\"map\":\"m\"}", "\"template\":\"anchor\",\"data\":{\"section\":\"要闻\"}");
    var p4 = Problems.init(arena);
    try std.testing.expect(load(arena, try common.parse(arena, unused), testOptions(), &p4) != null);
}

test "缺片尾、缺人工智能提示、图片用三次" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const v = try common.parse(arena,
        \\{"version":1,"id":"t","title":"t","date":"2026-12-16",
        \\ "assets":{"i":{"kind":"image","file":"a.jpg","credit":"x"}},
        \\ "scenes":[
        \\  {"id":"a","template":"opening","data":{"program":"x"},"lines":[{"voice":"anchor","text":"大家好"}]},
        \\  {"id":"b","template":"story","data":{"title":"x","image":"i"},"lines":[{"voice":"anchor","text":"一"}]},
        \\  {"id":"c","template":"story","data":{"title":"x","image":"i"},"lines":[{"voice":"anchor","text":"二"}]},
        \\  {"id":"d","template":"story","data":{"title":"x","image":"i"},"lines":[{"voice":"anchor","text":"三"}]}
        \\ ]}
    );
    try std.testing.expect(load(arena, v, testOptions(), &problems) == null);
    var text: std.ArrayList(u8) = .empty;
    for (problems.slice()) |p| try text.appendSlice(arena, p);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "片尾 outro") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "人工智能生成") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "最多用两次") != null);
}

test "没有配音的段落转场不必写 min_seconds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with_segment = try std.mem.replaceOwned(u8, arena, good, "  {\"id\":\"s02\"",
        \\  {"id":"seg","template":"segment","data":{"name":"要闻","headlines":["日本拟提高自付比例"]}},
        \\  {"id":"s02"
    );
    var problems = Problems.init(arena);
    const sb = load(arena, try common.parse(arena, with_segment), testOptions(), &problems);
    try std.testing.expect(problems.ok());
    try std.testing.expectEqual(@as(f64, 2.5), sb.?.scenes[1].min_seconds);

    // 主持卡没有配音时仍要写 min_seconds。
    const with_anchor = try std.mem.replaceOwned(u8, arena, good, "  {\"id\":\"s02\"",
        \\  {"id":"seg","template":"anchor","data":{"section":"要闻"}},
        \\  {"id":"s02"
    );
    var p2 = Problems.init(arena);
    try std.testing.expect(load(arena, try common.parse(arena, with_anchor), testOptions(), &p2) == null);
    try std.testing.expect(std.mem.indexOf(u8, p2.slice()[0], "min_seconds") != null);
}
