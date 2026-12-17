//! 模板目录（V1）。
//!
//! 每个画面模板在这里声明一次：字段、类型、长度上限、步数规则、最短秒数。
//! 这一份声明同时用来生成提示词里的模板说明（`markdown`）、提交工具的参数模式
//! （`writeSchema`）与分镜校验（`validateData`），不维护第二份。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const utf8 = @import("utf8.zig");
const Problems = common.Problems;
const Allocator = std.mem.Allocator;

pub const AssetKind = enum {
    image,
    map,
    chart,

    pub fn label(k: AssetKind) []const u8 {
        return switch (k) {
            .image => "图片",
            .map => "地图",
            .chart => "图表",
        };
    }
};

pub const Kind = enum {
    /// 文字；`max` 是最多几个字（汉字算 1，ASCII 算半个）。
    text,
    /// 整数，`min`～`max`。
    integer,
    boolean,
    /// 素材编号，指向 `assets` 里 `asset` 种类的素材。
    asset,
    /// 文字数组；`min_items`～`max_items` 项，每项最多 `max` 字。
    text_list,
    /// 对象数组；每项的字段见 `fields`。
    list,
};

pub const Field = struct {
    name: []const u8,
    kind: Kind,
    desc: []const u8,
    required: bool = true,
    max: u32 = 0,
    min: u32 = 0,
    min_items: u32 = 0,
    max_items: u32 = 0,
    asset: AssetKind = .image,
    fields: []const Field = &.{},
};

pub const Steps = union(enum) {
    /// 固定步数。
    fixed: u8,
    /// 步数在范围内任选。
    range: struct { min: u8, max: u8 },
    /// 逐项出现：步数 1 到该数组字段的项数；第 k 步显示前 ceil(k×项数÷步数) 项。
    per_item: []const u8,
    /// 地图逐个标注：步数 1 到标注数。
    per_pin: []const u8,
    /// 图表逐组出现：步数 1 到数据点数。
    per_point: []const u8,
    /// 分页：每步一页。每页宜放 `per_page` 项、最多 `max_per_page` 项，
    /// 所以步数在 ceil(项数÷max_per_page) 到 ceil(项数÷per_page) 之间。
    pages: struct { field: []const u8, per_page: u8, max_per_page: u8 },
};

pub const Use = enum {
    both,
    briefing,
    deep,

    pub fn label(u: Use) []const u8 {
        return switch (u) {
            .both => "两者",
            .briefing => "简报",
            .deep => "深度",
        };
    }
};

pub const Motion = enum {
    none,
    @"push-in",
    @"pull-out",
    @"pan-left",
    @"pan-right",

    pub fn label(m: Motion) []const u8 {
        return switch (m) {
            .none => "不动",
            .@"push-in" => "缓推",
            .@"pull-out" => "缓拉",
            .@"pan-left" => "左移",
            .@"pan-right" => "右移",
        };
    }
};

/// 模板的启用条件。
pub const Gate = enum {
    /// 总是可用。
    always,
    /// 地图：要有视野经人与标准地图逐项比对确认（配置 maps.approved，散列与现在的数据一致；M5、P1）。
    /// 分镜里每个地图画面所用的视野都要确认过，见 storyboard 的校验。
    map_review,
};

/// 按配置与数据算出的启用情况（模板目录、工具说明用）。
pub const Availability = struct {
    /// 至少有一个地图视野经人确认、数据未变。
    maps: bool = false,
};

pub const Template = struct {
    name: []const u8,
    title: []const u8,
    desc: []const u8,
    use: Use,
    fields: []const Field,
    steps: Steps,
    min_seconds: f64,
    motion: Motion = .none,
    /// 本来就没有配音的模板（例如段落转场 segment）：不写 lines 时不必写 min_seconds，用模板的最短秒数。
    silent: bool = false,
    /// 写死停用的模板不能出现在分镜里。
    enabled: bool = true,
    /// 有条件启用（例如地图要等人确认，M5）。
    gate: Gate = .always,
    /// 停用（或条件不满足）时的说明。
    disabled_reason: []const u8 = "",
};

/// 地图视野怎么确认（校验报错里附上）。
pub const map_howto = "确认办法：运行 zz map-review（{\"out\": 目录}）出每个视野的比对图与比对清单，由人对照自然资源部标准地图服务上同范围的标准地图逐项比对，" ++
    "全部通过后把该视野的散列写进配置 maps.approved（例如 {\"maps\": {\"approved\": {\"zhongya\": \"map-review 给出的 sha256\"}}}）；视野数据一变就要重新比对。" ++
    "在此之前请用 anchor、figures 等文字卡说明地理内容";

/// 模板现在能不能用。
pub fn available(t: *const Template, av: Availability) bool {
    if (!t.enabled) return false;
    return switch (t.gate) {
        .always => true,
        .map_review => av.maps,
    };
}

const source_field: Field = .{ .name = "evidence", .kind = .text, .desc = "原文片段（出处检查用，不上画面）", .required = false, .max = 400 };

pub const templates = [_]Template{
    .{
        .name = "opening",
        .title = "片头",
        .desc = "动画片头：图标、品牌、节目名、副题、日期与人工智能生成提示依次入场，约 3 秒做完（提示文字由程序加，不用写）。配音里必须有一句说明本节目由人工智能生成。",
        .use = .both,
        .fields = &.{
            .{ .name = "program", .kind = .text, .desc = "节目名，例如“晨间简报”", .max = 12 },
            .{ .name = "subtitle", .kind = .text, .desc = "副题", .required = false, .max = 24 },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 6,
    },
    .{
        .name = "front-page",
        .title = "头版",
        .desc = "当期报纸头版的整版图，缓推。",
        .use = .briefing,
        .fields = &.{
            .{ .name = "page", .kind = .asset, .asset = .image, .desc = "头版图片素材" },
            .{ .name = "caption", .kind = .text, .desc = "说明，例如“本期头版”", .required = false, .max = 14 },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 4,
        .motion = .@"push-in",
    },
    .{
        .name = "teasers",
        .title = "提要",
        .desc = "本期最重要的几条，一条一句，配缩略图，逐条出现。",
        .use = .briefing,
        .fields = &.{
            .{ .name = "items", .kind = .list, .min_items = 1, .max_items = 3, .desc = "提要条目", .fields = &.{
                .{ .name = "text", .kind = .text, .desc = "提要一句", .max = 30 },
                .{ .name = "image", .kind = .asset, .asset = .image, .desc = "缩略图素材", .required = false },
            } },
        },
        .steps = .{ .per_item = "items" },
        .min_seconds = 6,
    },
    .{
        .name = "anchor",
        .title = "主持串词",
        .desc = "段落标题（小标签）与串词要点（大字，不小于 64 磅），图标缩小放在左侧。没有 text 时画成段落转场（同 segment）；简报的段落开头请直接用 segment。一张主持卡的配音超过 15 秒时，程序自动按句分步“跟读”（每步显示当前这句）。",
        .use = .both,
        .fields = &.{
            .{ .name = "section", .kind = .text, .desc = "段落标题，例如“要闻”", .max = 10 },
            .{ .name = "text", .kind = .text, .desc = "画面上的串词要点（不必与配音相同）", .required = false, .max = 60 },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 3,
    },
    .{
        .name = "segment",
        .title = "段落转场",
        .desc = "段落开头的 2～3 秒转场（简报）：品牌红擦过，段落名大字，可以列出本段的几条标题。本身没有配音：不写 lines，也不必写 min_seconds（默认 2.5 秒）。",
        .use = .briefing,
        .fields = &.{
            .{ .name = "name", .kind = .text, .desc = "段落名，例如“要闻”", .max = 8 },
            .{ .name = "headlines", .kind = .text_list, .min_items = 0, .max_items = 4, .max = 20, .required = false, .desc = "本段的几条标题" },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 2.5,
        .silent = true,
    },
    .{
        .name = "story",
        .title = "新闻配图",
        .desc = "整幅配图；下三分之一字幕条（角标、地点、屏幕标题）在画面开始 0.3 秒后滑入、6 秒后收成只写地点的小标签；图片署名由程序从素材填。竖幅图（高大于宽）改用左图右文。多步时依次换图（image 之后接 images）。",
        .use = .both,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "屏幕标题", .max = 14 },
            .{ .name = "place", .kind = .text, .desc = "地点", .required = false, .max = 8 },
            .{ .name = "image", .kind = .asset, .asset = .image, .desc = "配图素材" },
            .{ .name = "images", .kind = .list, .min_items = 0, .max_items = 2, .required = false, .desc = "后续几步换用的配图", .fields = &.{
                .{ .name = "image", .kind = .asset, .asset = .image, .desc = "配图素材" },
            } },
            .{ .name = "label", .kind = .text, .desc = "角标，例如“快讯”", .required = false, .max = 4 },
        },
        .steps = .{ .range = .{ .min = 1, .max = 3 } },
        .min_seconds = 4,
        .motion = .@"push-in",
    },
    .{
        .name = "map",
        .title = "地图",
        .desc = "地图、着色的国家或地区、地点标注，逐个标注出现。地点只能用 locate 查得到的。",
        .use = .both,
        .fields = &.{
            .{ .name = "map", .kind = .asset, .asset = .map, .desc = "地图素材" },
            .{ .name = "title", .kind = .text, .desc = "屏幕标题", .required = false, .max = 14 },
        },
        .steps = .{ .per_pin = "map" },
        .min_seconds = 4,
        .gate = .map_review,
        .disabled_reason = "地图视野须与标准地图逐项比对、由人确认后才能用（M5）：确认过的视野写在配置 maps.approved 里，现在还没有；没有配图时请用 anchor、figures 等文字卡",
    },
    .{
        .name = "figures",
        .title = "数字卡",
        .desc = "1 到 3 个关键数字与说明，逐个出现（已出现的卡片居中排）。数字必须来自原文（evidence 给出原文片段）；value 由程序拆成数字与单位排版（数字大字、单位小一号），不要放日期或纯文字。",
        .use = .both,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "标题", .required = false, .max = 14 },
            .{ .name = "items", .kind = .list, .min_items = 1, .max_items = 3, .desc = "数字", .fields = &.{
                .{ .name = "value", .kind = .text, .desc = "数字（含单位），例如“1.2万亿日元”", .max = 10 },
                .{ .name = "label", .kind = .text, .desc = "说明", .max = 16 },
                .{ .name = "note", .kind = .text, .desc = "补充", .required = false, .max = 24 },
                source_field,
            } },
            .{ .name = "source", .kind = .text, .desc = "来源媒体或机构", .required = false, .max = 20 },
        },
        .steps = .{ .per_item = "items" },
        .min_seconds = 4,
    },
    .{
        .name = "quote",
        .title = "引语卡",
        .desc = "引语、说话人、媒体；译成中文的引语 translated 设为真，画面标“译文”。",
        .use = .both,
        .fields = &.{
            .{ .name = "text", .kind = .text, .desc = "引语", .max = 90 },
            .{ .name = "speaker", .kind = .text, .desc = "说话人", .max = 12 },
            .{ .name = "role", .kind = .text, .desc = "职务", .required = false, .max = 20 },
            .{ .name = "media", .kind = .text, .desc = "媒体或场合", .required = false, .max = 16 },
            .{ .name = "translated", .kind = .boolean, .desc = "是否译文", .required = false },
            source_field,
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 4,
    },
    .{
        .name = "chart",
        .title = "图表",
        .desc = "条形、折线或前后对比，逐组出现；图表素材用 make_chart 生成（当场核对出处）。",
        .use = .deep,
        .fields = &.{
            .{ .name = "chart", .kind = .asset, .asset = .chart, .desc = "图表素材" },
        },
        .steps = .{ .per_point = "chart" },
        .min_seconds = 5,
    },
    .{
        .name = "timeline",
        .title = "大事记",
        .desc = "大事记，逐条出现。",
        .use = .deep,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "标题", .required = false, .max = 14 },
            .{ .name = "entries", .kind = .list, .min_items = 2, .max_items = 10, .desc = "条目", .fields = &.{
                .{ .name = "date", .kind = .text, .desc = "日期，例如“2025年3月”", .max = 12 },
                .{ .name = "text", .kind = .text, .desc = "事件", .max = 30 },
                source_field,
            } },
        },
        .steps = .{ .per_item = "entries" },
        .min_seconds = 5,
    },
    .{
        .name = "voices",
        .title = "各方说法",
        .desc = "各方说法，2 到 4 栏，逐栏出现。",
        .use = .deep,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "标题", .required = false, .max = 14 },
            .{ .name = "columns", .kind = .list, .min_items = 2, .max_items = 4, .desc = "各栏", .fields = &.{
                .{ .name = "who", .kind = .text, .desc = "哪一方", .max = 10 },
                .{ .name = "says", .kind = .text, .desc = "说法要点", .max = 50 },
                .{ .name = "media", .kind = .text, .desc = "出处媒体", .required = false, .max = 12 },
                .{ .name = "translated", .kind = .boolean, .desc = "是否译文", .required = false },
                source_field,
            } },
        },
        .steps = .{ .per_item = "columns" },
        .min_seconds = 5,
    },
    .{
        .name = "brief-list",
        .title = "快讯列表",
        .desc = "快讯列表，第 k 步高亮第 k 条（步数一般等于条数）。",
        .use = .briefing,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "标题", .required = false, .max = 10 },
            .{ .name = "items", .kind = .list, .min_items = 2, .max_items = 10, .desc = "快讯", .fields = &.{
                .{ .name = "text", .kind = .text, .desc = "一句标题", .max = 24 },
                .{ .name = "place", .kind = .text, .desc = "地点", .required = false, .max = 6 },
            } },
        },
        .steps = .{ .per_item = "items" },
        .min_seconds = 4,
    },
    .{
        .name = "commentary",
        .title = "评论",
        .desc = "“评论”标签、标题与论点（楷体）。只转述本报评论的论点。",
        .use = .briefing,
        .fields = &.{
            .{ .name = "title", .kind = .text, .desc = "评论标题", .max = 20 },
            .{ .name = "points", .kind = .text_list, .min_items = 1, .max_items = 3, .max = 40, .desc = "论点" },
        },
        .steps = .{ .range = .{ .min = 1, .max = 2 } },
        .min_seconds = 5,
    },
    .{
        .name = "chapter",
        .title = "章节",
        .desc = "章节卡：品牌红擦过，第几部分、标题与问题依次出现，进度条推进。",
        .use = .deep,
        .fields = &.{
            .{ .name = "number", .kind = .integer, .min = 1, .max = 9, .desc = "第几部分" },
            .{ .name = "total", .kind = .integer, .min = 1, .max = 9, .desc = "共几部分", .required = false },
            .{ .name = "title", .kind = .text, .desc = "标题", .max = 14 },
            .{ .name = "question", .kind = .text, .desc = "这一部分要回答的问题", .required = false, .max = 30 },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 3,
    },
    .{
        .name = "sources",
        .title = "参考来源",
        .desc = "参考来源：媒体名一栏、标题一栏（按宽度截断），外文标题可以附中文说明。本报（媒体名与品牌名相同）的稿件自动合并成一行。条目多时分页：每步一页，每页约 7 条、最多 14 条。",
        .use = .deep,
        .fields = &.{
            .{ .name = "entries", .kind = .list, .min_items = 1, .max_items = 28, .desc = "来源", .fields = &.{
                .{ .name = "media", .kind = .text, .desc = "媒体", .max = 16 },
                .{ .name = "title", .kind = .text, .desc = "标题（照原文）", .max = 40 },
                .{ .name = "note", .kind = .text, .desc = "外文标题的中文说明", .required = false, .max = 30 },
            } },
        },
        .steps = .{ .pages = .{ .field = "entries", .per_page = 7, .max_per_page = 14 } },
        .min_seconds = 4,
    },
    .{
        .name = "outro",
        .title = "片尾",
        .desc = "动画片尾：图标、品牌、结束语，右边逐条列出说明要点（notes 之后接程序给的配音、音乐、图片、核查说明），最后是人工智能生成提示（提示文字由程序加）。配音里必须有一句说明本节目由人工智能生成。",
        .use = .both,
        .fields = &.{
            .{ .name = "text", .kind = .text, .desc = "结束语", .max = 40 },
            .{ .name = "notes", .kind = .text_list, .min_items = 0, .max_items = 5, .max = 40, .required = false, .desc = "说明要点（所用模型、来源数、核查删改等）" },
        },
        .steps = .{ .fixed = 1 },
        .min_seconds = 5,
    },
};

pub fn find(name: []const u8) ?*const Template {
    for (&templates) |*t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

pub fn names(arena: Allocator) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (templates, 0..) |t, i| {
        if (i > 0) out.appendSlice(arena, "、") catch {};
        out.appendSlice(arena, t.name) catch {};
    }
    return out.items;
}

// ───────────────────────────── 校验 ─────────────────────────────

/// 校验时查素材的回调：返回素材种类，以及（地图）标注数、（图表）数据点数。
pub const AssetInfo = struct { kind: AssetKind, count: usize = 0 };
pub const AssetLookup = struct {
    ctx: *const anyopaque,
    lookup: *const fn (ctx: *const anyopaque, id: []const u8) ?AssetInfo,
};

pub const DataCheck = struct {
    /// 数组字段的项数，供步数规则用。
    item_counts: std.StringHashMapUnmanaged(usize) = .empty,
    /// 用到的图片素材编号（统计重复使用，J5）。
    images: std.ArrayList([]const u8) = .empty,
};

/// 按模板声明校验 `data`，问题写进 `problems`。返回步数规则要用的计数。
pub fn validateData(
    arena: Allocator,
    t: *const Template,
    data: json.Value,
    at: []const u8,
    assets: AssetLookup,
    problems: *Problems,
) DataCheck {
    var out: DataCheck = .{};
    const obj = common.getObject(data) orelse {
        problems.add("{s}：应当是对象，实际是{s}", .{ at, common.typeName(data) });
        return out;
    };
    checkFields(arena, t.fields, obj, at, assets, problems, &out, true);
    return out;
}

fn checkFields(
    arena: Allocator,
    fields: []const Field,
    obj: json.ObjectMap,
    at: []const u8,
    assets: AssetLookup,
    problems: *Problems,
    out: *DataCheck,
    top: bool,
) void {
    // 未声明的字段：多半是拼错了。
    var it = obj.iterator();
    while (it.next()) |e| {
        if (fieldByName(fields, e.key_ptr.*) == null) {
            problems.add("{s}：没有“{s}”这个字段（可用：{s}）", .{ at, e.key_ptr.*, fieldNames(arena, fields) });
        }
    }
    for (fields) |f| {
        const p = common.path(arena, at, f.name);
        const v = common.field(obj, f.name) orelse {
            if (f.required) problems.add("{s}：缺少必填字段（{s}）", .{ p, f.desc });
            if (top and (f.kind == .list or f.kind == .text_list)) out.item_counts.put(arena, f.name, 0) catch {};
            continue;
        };
        checkValue(arena, f, v, p, assets, problems, out, top);
    }
}

fn checkValue(
    arena: Allocator,
    f: Field,
    v: json.Value,
    p: []const u8,
    assets: AssetLookup,
    problems: *Problems,
    out: *DataCheck,
    top: bool,
) void {
    switch (f.kind) {
        .text => checkText(f, v, p, problems),
        .integer => {
            const n: ?i64 = switch (v) {
                .integer => |i| i,
                else => null,
            };
            if (n) |i| {
                if (i < f.min or i > f.max) problems.add("{s}：应在 {d} 到 {d} 之间，实际是 {d}", .{ p, f.min, f.max, i });
            } else problems.add("{s}：应当是整数，实际是{s}", .{ p, common.typeName(v) });
        },
        .boolean => if (v != .bool) problems.add("{s}：应当是 true 或 false，实际是{s}", .{ p, common.typeName(v) }),
        .asset => {
            const id = switch (v) {
                .string => |s| s,
                else => {
                    problems.add("{s}：应当是素材编号（字符串），实际是{s}", .{ p, common.typeName(v) });
                    return;
                },
            };
            if (assets.lookup(assets.ctx, id)) |info| {
                if (info.kind != f.asset) {
                    problems.add("{s}：素材“{s}”是{s}，这里要{s}", .{ p, id, info.kind.label(), f.asset.label() });
                } else if (top) {
                    out.item_counts.put(arena, f.name, info.count) catch {};
                }
                if (info.kind == .image) out.images.append(arena, id) catch {};
            } else {
                problems.add("{s}：assets 里没有素材“{s}”", .{ p, id });
            }
        },
        .text_list, .list => {
            const items = switch (v) {
                .array => |a| a.items,
                else => {
                    problems.add("{s}：应当是数组，实际是{s}", .{ p, common.typeName(v) });
                    return;
                },
            };
            if (items.len < f.min_items or (f.max_items > 0 and items.len > f.max_items)) {
                problems.add("{s}：应有 {d} 到 {d} 项，实际 {d} 项", .{ p, f.min_items, f.max_items, items.len });
            }
            if (top) out.item_counts.put(arena, f.name, items.len) catch {};
            for (items, 0..) |item, i| {
                const ip = common.pathIndex(arena, p, i);
                if (f.kind == .text_list) {
                    checkText(f, item, ip, problems);
                } else if (common.getObject(item)) |o| {
                    checkFields(arena, f.fields, o, ip, assets, problems, out, false);
                } else {
                    problems.add("{s}：应当是对象，实际是{s}", .{ ip, common.typeName(item) });
                }
            }
        },
    }
}

fn checkText(f: Field, v: json.Value, p: []const u8, problems: *Problems) void {
    const s = switch (v) {
        .string => |s| s,
        else => {
            problems.add("{s}：应当是文字，实际是{s}", .{ p, common.typeName(v) });
            return;
        },
    };
    if (std.mem.trim(u8, s, " \t\r\n").len == 0 and f.required) {
        problems.add("{s}：不能为空", .{p});
        return;
    }
    if (!std.unicode.utf8ValidateSlice(s)) {
        problems.add("{s}：不是合法的 UTF-8 文字", .{p});
        return;
    }
    const len = utf8.displayLen(s);
    if (f.max > 0 and len > @as(f64, @floatFromInt(f.max))) {
        problems.add("{s}：最多 {d} 字，实际约 {d} 字：“{s}”", .{ p, f.max, @as(u32, @intFromFloat(@ceil(len))), s });
    }
    if (common.hasUrl(s) and !std.mem.eql(u8, f.name, "evidence")) {
        problems.add("{s}：画面文字里不能出现链接（来源由程序从素材填）", .{p});
    }
}

fn fieldByName(fields: []const Field, name: []const u8) ?Field {
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

fn fieldNames(arena: Allocator, fields: []const Field) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields, 0..) |f, i| {
        if (i > 0) out.appendSlice(arena, "、") catch {};
        out.appendSlice(arena, f.name) catch {};
    }
    return out.items;
}

/// 按步数规则检查 `steps`；返回允许的上限（出错时为 null）。
pub fn checkSteps(t: *const Template, steps: u32, counts: DataCheck, at: []const u8, problems: *Problems) void {
    const lo: u32, const hi: u32 = switch (t.steps) {
        .fixed => |n| .{ n, n },
        .range => |r| .{ r.min, r.max },
        .per_item, .per_pin, .per_point => |name| blk: {
            const n: u32 = @intCast(counts.item_counts.get(name) orelse 1);
            break :blk .{ 1, @max(1, n) };
        },
        .pages => |pg| pageRange(pg.per_page, pg.max_per_page, @intCast(counts.item_counts.get(pg.field) orelse 1)),
    };
    if (steps < lo or steps > hi) {
        if (lo == hi) {
            problems.add("{s}.steps：模板 {s} 应为 {d} 步，实际 {d} 步", .{ at, t.name, lo, steps });
        } else {
            problems.add("{s}.steps：模板 {s} 应为 {d} 到 {d} 步，实际 {d} 步", .{ at, t.name, lo, hi, steps });
        }
    }
}

/// 分页模板的步数范围：至少 ceil(n÷max_per_page) 页，至多 ceil(n÷per_page) 页。
fn pageRange(per_page: u32, max_per_page: u32, n: u32) struct { u32, u32 } {
    const hi = @max(1, (n + per_page - 1) / per_page);
    const lo = @max(1, (n + max_per_page - 1) / max_per_page);
    return .{ @min(lo, hi), hi };
}

// ───────────────────────────── 文档 ─────────────────────────────

fn kindLabel(f: Field) []const u8 {
    return switch (f.kind) {
        .text => "文字",
        .integer => "整数",
        .boolean => "真假",
        .asset => switch (f.asset) {
            .image => "图片素材编号",
            .map => "地图素材编号",
            .chart => "图表素材编号",
        },
        .text_list => "文字数组",
        .list => "数组",
    };
}

fn writeFieldDoc(w: *std.Io.Writer, f: Field, indent: usize) !void {
    try w.splatByteAll(' ', indent);
    try w.print("- `{s}`（{s}{s}", .{ f.name, kindLabel(f), if (f.required) "，必填" else "，可省" });
    switch (f.kind) {
        .text => if (f.max > 0) try w.print("，不超过 {d} 字", .{f.max}),
        .integer => try w.print("，{d}～{d}", .{ f.min, f.max }),
        .text_list => try w.print("，{d}～{d} 项，每项不超过 {d} 字", .{ f.min_items, f.max_items, f.max }),
        .list => try w.print("，{d}～{d} 项", .{ f.min_items, f.max_items }),
        else => {},
    }
    try w.print("）：{s}\n", .{f.desc});
    for (f.fields) |sub| try writeFieldDoc(w, sub, indent + 2);
}

fn stepsDoc(w: *std.Io.Writer, s: Steps) !void {
    switch (s) {
        .fixed => |n| try w.print("{d} 步", .{n}),
        .range => |r| try w.print("{d}～{d} 步", .{ r.min, r.max }),
        .per_item => |f| try w.print("逐项：1 到 `{s}` 的项数", .{f}),
        .per_pin => try w.print("逐个标注：1 到标注数", .{}),
        .per_point => try w.print("逐组：1 到数据点数", .{}),
        .pages => |pg| try w.print("分页：每步一页，`{s}` 每页约 {d} 项、最多 {d} 项（步数在 ceil(项数÷{d}) 到 ceil(项数÷{d}) 之间）", .{ pg.field, pg.per_page, pg.max_per_page, pg.max_per_page, pg.per_page }),
    }
}

/// 给提示词用的模板说明（Markdown）。`av` 决定有条件启用的模板（地图）算不算启用。
pub fn markdown(w: *std.Io.Writer, include_disabled: bool, av: Availability) !void {
    try w.writeAll("## 画面模板\n\n");
    try w.writeAll("每个画面写 `template`、`data`、`steps`；`lines[].step` 指第几句时切到第几步（从 1 开始，不减）。\n");
    try w.writeAll("运镜 `motion` 可选：");
    inline for (@typeInfo(Motion).@"enum".fields, 0..) |m, i| {
        if (i > 0) try w.writeAll("、");
        try w.print("`{s}`（{s}）", .{ m.name, @as(Motion, @enumFromInt(m.value)).label() });
    }
    try w.writeAll("；不写时照片画面在推、横移、拉之间自动轮换，文字卡缓慢漂移。\n");
    try w.writeAll("转场 `transition` 可选（进入这个画面时）：`cut`（硬切）、`dissolve`（叠化）、`wipe`（品牌红条擦过）、`push`（推移）；不写时按前后模板自动选：照片接照片硬切，文字卡之间推移，进入章节卡、段落转场擦过。转场不改变时长。\n\n");
    for (&templates) |*t| {
        const on = available(t, av);
        if (!on and !include_disabled) continue;
        try w.print("### `{s}` {s}（{s}）\n\n{s}\n\n", .{ t.name, t.title, t.use.label(), t.desc });
        if (!on) try w.print("**停用**：{s}\n\n", .{t.disabled_reason});
        if (on and t.gate == .map_review) try w.writeAll("只能用经人确认过的视野（配置 maps.approved）；别的视野校验时会报错。\n\n");
        try w.writeAll("步数：");
        try stepsDoc(w, t.steps);
        try w.print("；最短 {d} 秒；默认运镜 `{s}`。\n\n字段：\n\n", .{ t.min_seconds, @tagName(t.motion) });
        for (t.fields) |f| try writeFieldDoc(w, f, 0);
        try w.writeAll("\n");
    }
}

// ───────────────────────────── 参数模式 ─────────────────────────────

fn writeFieldSchema(s: *json.Stringify, f: Field) json.Stringify.Error!void {
    try s.beginObject();
    try s.objectField("description");
    try s.write(f.desc);
    switch (f.kind) {
        .text => {
            try s.objectField("type");
            try s.write("string");
            if (f.max > 0) {
                try s.objectField("maxLength");
                try s.write(f.max * 2); // ASCII 算半个字，上限按码位放宽
            }
        },
        .integer => {
            try s.objectField("type");
            try s.write("integer");
            try s.objectField("minimum");
            try s.write(f.min);
            try s.objectField("maximum");
            try s.write(f.max);
        },
        .boolean => {
            try s.objectField("type");
            try s.write("boolean");
        },
        .asset => {
            try s.objectField("type");
            try s.write("string");
        },
        .text_list => {
            try s.objectField("type");
            try s.write("array");
            try s.objectField("minItems");
            try s.write(f.min_items);
            try s.objectField("maxItems");
            try s.write(f.max_items);
            try s.objectField("items");
            try s.beginObject();
            try s.objectField("type");
            try s.write("string");
            try s.endObject();
        },
        .list => {
            try s.objectField("type");
            try s.write("array");
            try s.objectField("minItems");
            try s.write(f.min_items);
            try s.objectField("maxItems");
            try s.write(f.max_items);
            try s.objectField("items");
            try writeObjectSchema(s, f.fields);
        },
    }
    try s.endObject();
}

fn writeObjectSchema(s: *json.Stringify, fields: []const Field) json.Stringify.Error!void {
    try s.beginObject();
    try s.objectField("type");
    try s.write("object");
    try s.objectField("additionalProperties");
    try s.write(false);
    try s.objectField("properties");
    try s.beginObject();
    for (fields) |f| {
        try s.objectField(f.name);
        try writeFieldSchema(s, f);
    }
    try s.endObject();
    try s.objectField("required");
    try s.beginArray();
    for (fields) |f| if (f.required) try s.write(f.name);
    try s.endArray();
    try s.endObject();
}

/// 每个模板 `data` 的 JSON 参数模式，以及整个目录的机器可读描述。
pub fn writeCatalogJson(s: *json.Stringify, include_disabled: bool, av: Availability) !void {
    try s.beginArray();
    for (&templates) |*t| {
        const on = available(t, av);
        if (!on and !include_disabled) continue;
        try s.beginObject();
        try s.objectField("name");
        try s.write(t.name);
        try s.objectField("title");
        try s.write(t.title);
        try s.objectField("description");
        try s.write(t.desc);
        try s.objectField("use");
        try s.write(t.use.label());
        try s.objectField("enabled");
        try s.write(on);
        if (!on) {
            try s.objectField("disabled_reason");
            try s.write(t.disabled_reason);
        }
        try s.objectField("min_seconds");
        try s.write(t.min_seconds);
        try s.objectField("silent");
        try s.write(t.silent);
        try s.objectField("motion");
        try s.write(@tagName(t.motion));
        try s.objectField("steps");
        try s.beginObject();
        switch (t.steps) {
            .fixed => |n| {
                try s.objectField("min");
                try s.write(n);
                try s.objectField("max");
                try s.write(n);
            },
            .range => |r| {
                try s.objectField("min");
                try s.write(r.min);
                try s.objectField("max");
                try s.write(r.max);
            },
            .per_item => |f| {
                try s.objectField("per_item");
                try s.write(f);
            },
            .per_pin => |f| {
                try s.objectField("per_pin");
                try s.write(f);
            },
            .per_point => |f| {
                try s.objectField("per_point");
                try s.write(f);
            },
            .pages => |pg| {
                try s.objectField("pages");
                try s.write(pg.field);
                try s.objectField("per_page");
                try s.write(pg.per_page);
                try s.objectField("max_per_page");
                try s.write(pg.max_per_page);
            },
        }
        try s.endObject();
        try s.objectField("data_schema");
        try writeObjectSchema(s, t.fields);
        try s.endObject();
    }
    try s.endArray();
}

/// 模板允许的最多步数（预览时不写步数就用它）。
pub fn maxSteps(t: *const Template, counts: DataCheck) u32 {
    return switch (t.steps) {
        .fixed => |n| n,
        .range => |r| r.max,
        .per_item, .per_pin, .per_point => |name| @intCast(@max(1, counts.item_counts.get(name) orelse 1)),
        .pages => |pg| pageRange(pg.per_page, pg.max_per_page, @intCast(counts.item_counts.get(pg.field) orelse 1))[1],
    };
}

/// 可见的项数：第 k 步（从 1 起）共 `steps` 步、`n` 项时显示前几项。
pub fn shownItems(k: u32, steps: u32, n: u32) u32 {
    if (steps == 0 or n == 0) return n;
    return @intCast((@as(u64, k) * n + steps - 1) / steps);
}

test "模板目录自洽" {
    for (templates) |t| {
        switch (t.steps) {
            .per_item => |name| {
                const f = fieldByName(t.fields, name) orelse return error.TestUnexpectedResult;
                try std.testing.expect(f.kind == .list or f.kind == .text_list);
            },
            .per_pin, .per_point => |name| {
                const f = fieldByName(t.fields, name) orelse return error.TestUnexpectedResult;
                try std.testing.expect(f.kind == .asset);
            },
            .pages => |pg| {
                const f = fieldByName(t.fields, pg.field) orelse return error.TestUnexpectedResult;
                try std.testing.expect(f.kind == .list or f.kind == .text_list);
                try std.testing.expect(pg.per_page > 0 and pg.per_page <= pg.max_per_page);
            },
            else => {},
        }
        try std.testing.expect(t.min_seconds > 0);
    }
    try std.testing.expect(find("segment").?.silent);
    try std.testing.expect(!find("anchor").?.silent);
    try std.testing.expect(find("story") != null);
    // 地图：没有确认过的视野时停用，有了才启用；别的模板不受影响。
    try std.testing.expect(!available(find("map").?, .{}));
    try std.testing.expect(available(find("map").?, .{ .maps = true }));
    try std.testing.expect(available(find("story").?, .{}));
    try std.testing.expectEqual(@as(u32, 2), shownItems(1, 2, 3));
    try std.testing.expectEqual(@as(u32, 3), shownItems(2, 2, 3));
    try std.testing.expectEqual(@as(u32, 1), shownItems(1, 3, 3));
}

const NoAssets = struct {
    fn lookup(_: *const anyopaque, id: []const u8) ?AssetInfo {
        if (std.mem.eql(u8, id, "img-1")) return .{ .kind = .image };
        if (std.mem.eql(u8, id, "chart-1")) return .{ .kind = .chart, .count = 5 };
        return null;
    }
};

test "模板目录：地图按确认情况显示为停用或启用" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try markdown(&aw.writer, false, .{});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "`map`") == null);
    aw.clearRetainingCapacity();
    try markdown(&aw.writer, true, .{});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "**停用**：地图视野") != null);
    aw.clearRetainingCapacity();
    try markdown(&aw.writer, false, .{ .maps = true });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "`map`") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "**停用**") == null);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jw: std.Io.Writer.Allocating = .init(arena);
    var s: json.Stringify = .{ .writer = &jw.writer };
    try writeCatalogJson(&s, true, .{});
    const v = try common.parse(arena, jw.written());
    var seen = false;
    for (v.array.items) |t| {
        if (!std.mem.eql(u8, common.str(t.object, "name").?, "map")) continue;
        seen = true;
        try std.testing.expect(!common.boolean(t.object, "enabled").?);
        try std.testing.expect(common.str(t.object, "disabled_reason") != null);
    }
    try std.testing.expect(seen);
}

test "分页模板的步数" {
    try std.testing.expectEqual(@as(u32, 1), pageRange(7, 14, 3)[0]);
    try std.testing.expectEqual(@as(u32, 1), pageRange(7, 14, 3)[1]);
    try std.testing.expectEqual(@as(u32, 1), pageRange(7, 14, 14)[0]);
    try std.testing.expectEqual(@as(u32, 2), pageRange(7, 14, 14)[1]);
    try std.testing.expectEqual(@as(u32, 2), pageRange(7, 14, 15)[0]);
    try std.testing.expectEqual(@as(u32, 3), pageRange(7, 14, 15)[1]);
    try std.testing.expectEqual(@as(u32, 1), pageRange(7, 14, 0)[0]);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dummy: u8 = 0;
    const assets: AssetLookup = .{ .ctx = &dummy, .lookup = NoAssets.lookup };
    var entries: std.ArrayList(u8) = .empty;
    try entries.appendSlice(arena, "{\"entries\":[");
    for (0..20) |i| {
        if (i > 0) try entries.appendSlice(arena, ",");
        try entries.appendSlice(arena, "{\"media\":\"维基百科\",\"title\":\"Rogun Dam\",\"note\":\"罗贡水电站\"}");
    }
    try entries.appendSlice(arena, "]}");
    const data = try common.parse(arena, entries.items);
    var problems = Problems.init(arena);
    const c = validateData(arena, find("sources").?, data, "scenes[0].data", assets, &problems);
    try std.testing.expect(problems.ok());
    checkSteps(find("sources").?, 1, c, "scenes[0]", &problems);
    try std.testing.expectEqual(@as(usize, 1), problems.slice().len);
    var p2 = Problems.init(arena);
    checkSteps(find("sources").?, 2, c, "scenes[0]", &p2);
    checkSteps(find("sources").?, 3, c, "scenes[0]", &p2);
    try std.testing.expect(p2.ok());
    try std.testing.expectEqual(@as(u32, 3), maxSteps(find("sources").?, c));
}

test "段落转场模板" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dummy: u8 = 0;
    const assets: AssetLookup = .{ .ctx = &dummy, .lookup = NoAssets.lookup };
    var problems = Problems.init(arena);
    const data = try common.parse(arena,
        \\{"name":"要闻","headlines":["自民维新就安保文件达成一致","中东部新一轮雨雪冰冻来袭"]}
    );
    _ = validateData(arena, find("segment").?, data, "scenes[3].data", assets, &problems);
    try std.testing.expect(problems.ok());
    const bad = try common.parse(arena,
        \\{"name":"要闻","headlines":["一","二","三","四","五"]}
    );
    _ = validateData(arena, find("segment").?, bad, "scenes[3].data", assets, &problems);
    try std.testing.expectEqual(@as(usize, 1), problems.slice().len);
}

test "按目录校验数据" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problems = Problems.init(arena);
    const dummy: u8 = 0;
    const assets: AssetLookup = .{ .ctx = &dummy, .lookup = NoAssets.lookup };
    const data = try common.parse(arena,
        \\{"title":"日本拟提高七旬老人自付比例的方案今天公布","image":"img-2","colour":"red"}
    );
    _ = validateData(arena, find("story").?, data, "scenes[0].data", assets, &problems);
    try std.testing.expectEqual(@as(usize, 3), problems.slice().len);

    var p2 = Problems.init(arena);
    const d2 = try common.parse(arena,
        \\{"chart":"chart-1"}
    );
    const c = validateData(arena, find("chart").?, d2, "scenes[1].data", assets, &p2);
    try std.testing.expect(p2.ok());
    checkSteps(find("chart").?, 6, c, "scenes[1]", &p2);
    try std.testing.expectEqual(@as(usize, 1), p2.slice().len);
}
