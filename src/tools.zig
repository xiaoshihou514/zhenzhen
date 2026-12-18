//! 给智能体的工具（K1、K2）：中文说明与 JSON 参数模式。
//! 模板的字段不在这里写：preview_scene 的模板名单来自模板目录（V1），各模板的 data 模式见 `zz catalog`。

const std = @import("std");
const json = std.json;
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;

pub const Tool = struct { name: []const u8, command: []const u8, description: []const u8, parameters: []const u8 };

pub const tools = [_]Tool{
    .{
        .name = "check_speech",
        .command = "check-speech",
        .description = "播音稿的机械检查：估计配音秒数，列出必须改的问题（读不出来的符号、括号、没有登记读法的拉丁字母词、超过 40 字不停顿的长句、一句超过两个数字、“上图”“如下”一类印刷用语）与需要留意的提醒（多音字等）。text 写显示文字（数字用阿拉伯数字），程序会自己生成配音文字。",
        .parameters =
        \\{"type":"object","additionalProperties":false,"required":["text"],
        \\ "properties":{
        \\  "text":{"type":"string","description":"一句或几句播音稿（显示文字）"},
        \\  "voice":{"type":"string","description":"角色：anchor（主播）、narrator（旁白）、quote（引语），决定按哪个语速估计秒数；默认 anchor"}}}
        ,
    },
    .{
        .name = "locate",
        .command = "locate",
        .description = "查地名库：返回地名编号、标准中文名、所属国家或地区与经纬度。地图标注只能用查得到的地点；查不到时给出相近的候选。",
        .parameters =
        \\{"type":"object","additionalProperties":false,"required":["place"],
        \\ "properties":{"place":{"type":"string","description":"地名，中文标准名、常见别名或英文名"}}}
        ,
    },
    .{
        .name = "find_images",
        .command = "find-images",
        .description = "从一个原文网页里找可用的新闻图片（og:image、JSON-LD、正文大图），尽量取最大的版本（srcset、图床的尺寸参数），下载、转成 JPEG，滤掉标志、占位图、太小或长宽比极端的图，同一张图的不同尺寸与转载合并成一张。每张图返回文件、实际像素（source_width×source_height）、说明文字 caption（取自图片说明、alt 或附近的文字，看不到图时按它挑图）与来源媒体，可直接写进分镜的 assets（kind 为 image）。大图在前；宽度不到 800 像素的图带 small 与警告，画面上会发虚，能换就换。",
        .parameters =
        \\{"type":"object","additionalProperties":false,"required":["url"],
        \\ "properties":{
        \\  "url":{"type":"string","description":"原文网页地址"},
        \\  "media":{"type":"string","description":"来源媒体名，用作图片署名；不写时取网页的站点名"},
        \\  "date":{"type":"string","pattern":"^\\d{4}-\\d{2}-\\d{2}$","description":"文章日期（2026-12-16）；正文里的图只取地址里的日期与它相差三天以内的。不写时从网址里认"},
        \\  "max":{"type":"integer","minimum":1,"maximum":8,"description":"最多返回几张，默认 4"}}}
        ,
    },
    .{
        .name = "make_chart",
        .command = "make-chart",
        .description = "做一张图表（条形 bar、折线 line、前后对比 compare），当场核对每个数据点的出处：evidence 必须逐字出现在 source 指向的原文里（G2），数值按单位换算后必须与片段里的数字相符，允许四舍五入（G3）。合格时返回图表编号与素材，写进分镜的 assets，在 chart 模板里引用；不合格时返回问题清单。最多 8 根条或 12 个点，同一单位。",
        .parameters =
        \\{"type":"object","additionalProperties":false,"required":["type","title","source","points"],
        \\ "properties":{
        \\  "type":{"type":"string","enum":["bar","line","compare"],"description":"bar 条形、line 折线、compare 前后对比"},
        \\  "title":{"type":"string","maxLength":40,"description":"图表标题，不超过 20 字"},
        \\  "unit":{"type":"string","description":"单位，例如“万人”“亿美元”“%”；数值按单位换算后与原文比较"},
        \\  "source":{"type":"string","description":"画面上显示的来源媒体或机构名（不写链接）"},
        \\  "points":{"type":"array","minItems":2,"maxItems":12,"items":{"type":"object","additionalProperties":false,
        \\   "required":["label","value","source","evidence"],
        \\   "properties":{
        \\    "label":{"type":"string","maxLength":20,"description":"标签，不超过 10 字"},
        \\    "value":{"type":"number","description":"数值（按 unit 的单位）"},
        \\    "source":{"type":"string","description":"出处编号（材料编号）"},
        \\    "evidence":{"type":"string","description":"原文片段：从原文里逐字摘出含这个数字的一段"}}}}}}
        ,
    },
    .{
        .name = "preview_scene",
        .command = "preview",
        .description = "按模板与数据渲染一个画面，返回每一步的画面图片与溢出情况（文字到最小字号仍放不下的字段）。用来在交稿前看画面效果，有次数预算。",
        .parameters = "",
    },
    .{
        .name = "validate_storyboard",
        .command = "validate",
        .description = "校验分镜脚本：结构、模板字段、编号引用、素材是否存在、步数、画面节奏、片头片尾的人工智能提示。问题逐条写明位置（例如 scenes[12].lines[3].step）。通过时另给 hints（带代码的质量提示，例如 figure-is-date：数字卡的值只是日期；static-card：文字卡一步超过 12 秒不变），每条写明位置与改法，按提示改；metrics 是按估计时长算的节奏指标（非文字画面占比、最长的连续文字卡段等）与目标是否达到。",
        .parameters =
        \\{"type":"object","required":["storyboard"],
        \\ "properties":{"storyboard":{"type":"object","description":"分镜脚本（格式见真真的文档）"}}}
        ,
    },
};

pub fn find(name: []const u8) ?Tool {
    for (tools) |t| if (std.mem.eql(u8, t.name, name) or std.mem.eql(u8, t.command, name)) return t;
    return null;
}

/// preview_scene 的参数模式：模板名单取自模板目录（停用的不列；地图看有没有确认过的视野）。
fn previewSchema(arena: Allocator, av: catalog.Availability) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: json.Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("type");
    try s.write("object");
    try s.objectField("additionalProperties");
    try s.write(false);
    try s.objectField("required");
    try s.write(&[_][]const u8{ "template", "data" });
    try s.objectField("properties");
    try s.beginObject();
    try s.objectField("template");
    try s.beginObject();
    try s.objectField("type");
    try s.write("string");
    try s.objectField("enum");
    try s.beginArray();
    for (&catalog.templates) |*t| if (catalog.available(t, av)) try s.write(t.name);
    try s.endArray();
    try s.objectField("description");
    try s.write("画面模板名");
    try s.endObject();
    try s.objectField("data");
    try s.beginObject();
    try s.objectField("type");
    try s.write("object");
    try s.objectField("description");
    try s.write("模板数据，字段见模板目录；素材编号指向 assets");
    try s.endObject();
    try s.objectField("assets");
    try s.beginObject();
    try s.objectField("type");
    try s.write("object");
    try s.objectField("description");
    try s.write("数据里引用到的素材（编号 → 素材），格式与分镜的 assets 相同");
    try s.endObject();
    try s.objectField("steps");
    try s.beginObject();
    try s.objectField("type");
    try s.write("integer");
    try s.objectField("minimum");
    try s.write(1);
    try s.objectField("description");
    try s.write("步数；不写时取模板允许的最多步数，每一步出一张图");
    try s.endObject();
    try s.objectField("look");
    try s.beginObject();
    try s.objectField("type");
    try s.write("string");
    try s.objectField("enum");
    try s.write(&[_][]const u8{ "flat", "diorama" });
    try s.objectField("description");
    try s.write("画面风格（与分镜的 look 相同）：flat 平面，diorama 纸模沙盘；不写时用配置的默认风格");
    try s.endObject();
    try s.endObject();
    try s.endObject();
    return aw.written();
}

pub const Out = struct { name: []const u8, command: []const u8, description: []const u8, parameters: json.Value };

pub fn describe(arena: Allocator, t: Tool, av: catalog.Availability) !Out {
    const text = if (t.parameters.len == 0) try previewSchema(arena, av) else t.parameters;
    const v = try json.parseFromSliceLeaky(json.Value, arena, text, .{});
    return .{ .name = t.name, .command = t.command, .description = t.description, .parameters = v };
}

test "工具的参数模式都是合法的 JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for (tools) |t| {
        const o = try describe(arena_state.allocator(), t, .{});
        try std.testing.expect(o.parameters == .object);
    }
    try std.testing.expect(find("make-chart") != null);
}

test "preview_scene 的模板名单：地图要有确认过的视野才列出" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(std.mem.indexOf(u8, try previewSchema(arena, .{}), "\"map\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, try previewSchema(arena, .{ .maps = true }), "\"map\"") != null);
}
