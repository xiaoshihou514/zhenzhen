//! 质量提示（R2）：按每个画面的模板、数据、起止、每步起点与用到的图片，给出带代码的提示，
//! 让调用方（aya）按代码决定哪些退回给智能体、哪些只作提醒。
//!
//! 规则都是纯函数，输入是 `Scene` 的列表：validate 用估计的时间线（各角色的每秒字数加停顿），
//! render 用配音之后的实际时间线。`scenesFrom` 把分镜与时间线转成这种输入，`review` 再加上量图片
//! 宽度（ffprobe），一次给出提示与节奏指标（metrics.zig）。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const catalog = @import("catalog.zig");
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const timeline = @import("timeline.zig");
const metrics = @import("metrics.zig");
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const Allocator = std.mem.Allocator;

/// 文字卡一步超过这么多秒没有变化，算“静止”（static-card，R3 的静止时长）。
pub const static_limit: f64 = 12;
/// 同一张图这么多秒内不得再出现（P4）。
pub const repeat_window: f64 = 60;
/// 宽度不到这么多像素的图算小图（P2）。
pub const min_image_width: u32 = 800;
/// 同一模板连着用这么多次就提示。
pub const template_run_limit: usize = 4;
/// timeline 至少几条。
pub const min_timeline_entries: usize = 3;

/// 非文字画面的模板：照片、地图、图表、示意图。别的模板画面上有图（不是列表里的小图）时也算，
/// 例如带照片的人物卡。
pub const visual_templates = [_][]const u8{ "story", "teasers", "front-page", "map", "chart", "diagram" };
/// 带屏幕标题（下三分之一字幕条）的模板。
pub const lower_third_templates = [_][]const u8{ "story", "map" };

pub const Code = enum {
    @"figure-is-date",
    @"timeline-short",
    @"voices-single",
    @"image-repeat-60s",
    @"image-small",
    @"anchor-empty",
    @"anchor-repeat",
    @"template-run",
    @"static-card",
    @"lower-third-label",
};

/// 画面上的一张图。
pub const Image = struct {
    /// 素材编号（提示里用）。
    asset: []const u8,
    /// 素材文件（绝对路径）：判断是不是同一张图。
    file: []const u8,
    /// 在画面数据里的位置，例如 `data.images[0].image`。
    field: []const u8 = "",
    /// 宽度（像素）；量不出时为 0，不查尺寸。
    width: u32 = 0,
    /// 出现在第几步到第几步（从 0 起，含两端）。
    first_step: usize = 0,
    last_step: usize = 0,
    /// 列表里的小图（例如提要的缩略图）：不查重复与尺寸。
    thumbnail: bool = false,
};

/// 规则的输入：一个保留的画面。
pub const Scene = struct {
    /// 在分镜 scenes 里的下标（提示里的位置用它）。
    index: usize,
    id: []const u8,
    template: []const u8,
    data: json.Value,
    /// 全片里的起点与时长（秒），以及第 k 步（下标 k）相对画面开头的起点。
    start: f64,
    duration: f64,
    step_starts: []const f64,
    images: []const Image = &.{},
    /// 所在章节的标题；没有章节时为空。
    chapter: []const u8 = "",
    /// 这个画面开一章（被删的画面开的章算到它之后第一个保留的画面）。
    chapter_start: bool = false,
    /// 同一条稿件的几个画面写同一个 item。
    item: ?[]const u8 = null,
    /// 进入这个画面的转场；不是 "cut" 的算一次转场。分镜还没有这个字段，暂时一律是 "cut"。
    transition: []const u8 = "cut",

    pub fn steps(s: Scene) usize {
        return @max(1, s.step_starts.len);
    }

    /// 第 k 步（下标）的起止，相对画面开头。
    pub fn stepStart(s: Scene, k: usize) f64 {
        return if (k < s.step_starts.len) s.step_starts[k] else 0;
    }
    pub fn stepEnd(s: Scene, k: usize) f64 {
        return if (k + 1 < s.step_starts.len) s.step_starts[k + 1] else s.duration;
    }

    pub fn end(s: Scene) f64 {
        return s.start + s.duration;
    }
};

pub const Hint = struct {
    code: []const u8,
    /// 画面编号。
    scene: []const u8,
    /// 位置，例如 `scenes[5].data.items[0].value`（下标从 0 数，与校验的问题相同）。
    where: []const u8,
    message: []const u8,
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (eql(x, s)) return true;
    return false;
}

/// 非文字画面：照片、地图、图表、示意图，或画面上有整幅的图。
pub fn visual(s: Scene) bool {
    if (inList(&visual_templates, s.template)) return true;
    for (s.images) |im| if (!im.thumbnail) return true;
    return false;
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn dataStr(s: Scene, key: []const u8) ?[]const u8 {
    const o = common.getObject(s.data) orelse return null;
    const v = common.str(o, key) orelse return null;
    const t = trimmed(v);
    return if (t.len == 0) null else t;
}

fn dataList(s: Scene, key: []const u8) ?[]json.Value {
    const o = common.getObject(s.data) orelse return null;
    return common.array(o, key);
}

// ───────────────────────────── 图片重复（P4） ─────────────────────────────

pub const Repeat = struct {
    /// 再次出现的画面与上一次出现的画面（在输入列表里的位置）。
    pos: usize,
    prev: usize,
    image: Image,
    /// 上一次消失到这一次出现隔了几秒。
    gap: f64,
};

/// 同一张图（同一个文件）在上一次出现之后 60 秒内又出现。中间隔着别的画面也算；同一画面里
/// 连着几步用同一张图算一次出现；列表里的小图不算。
pub fn imageRepeats(arena: Allocator, scenes: []const Scene) ![]Repeat {
    const Last = struct { pos: usize, end: f64 };
    var last: std.StringHashMapUnmanaged(Last) = .empty;
    var out: std.ArrayList(Repeat) = .empty;
    for (scenes, 0..) |s, i| {
        for (s.images) |im| {
            if (im.thumbnail) continue;
            const from = s.start + s.stepStart(im.first_step);
            const to = s.start + s.stepEnd(im.last_step);
            if (last.get(im.file)) |prev| {
                const gap = from - prev.end;
                if (gap < repeat_window) try out.append(arena, .{ .pos = i, .prev = prev.pos, .image = im, .gap = @max(0, gap) });
            }
            try last.put(arena, im.file, .{ .pos = i, .end = to });
        }
    }
    return out.items;
}

// ───────────────────────────── 数字卡的值 ─────────────────────────────

pub const FigureKind = enum { number, date, no_digits };

fn digitVal(cp: u21) ?u8 {
    if (cp >= '0' and cp <= '9') return @intCast(cp - '0');
    if (cp >= 0xFF10 and cp <= 0xFF19) return @intCast(cp - 0xFF10);
    return null;
}

/// 日期里可以出现的字（修饰与连接）。
fn dateWord(cp: u21) bool {
    const words = "年月日号度前后左右底初末中上下旬起止以来至到约近春夏秋冬季半期间今内份及和、，,-—–~～/.·";
    var it = utf8.iter(words);
    while (it.next()) |c| if (c.cp == cp) return true;
    return utf8.isSpace(cp);
}

fn rangeMark(cp: u21) bool {
    return cp == '-' or cp == 0x2014 or cp == 0x2013 or cp == '~' or cp == 0xFF5E or cp == 0x81F3 or cp == 0x5230; // - — – ~ ～ 至 到
}

/// 汉字数字（“一年”“两倍”）：算有数字，但不当作日期。
fn cnDigit(cp: u21) bool {
    const words = "〇零一二三四五六七八九十百千万亿两半";
    var it = utf8.iter(words);
    while (it.next()) |c| if (c.cp == cp) return true;
    return false;
}

/// 一个数字后面跟这个字时，是不是日期的一部分：四位数的“年”、1～12 的“月”、1～31 的“日”“号”。
fn dateUnit(unit: u21, value: u64, digits: usize, decimal: bool) bool {
    if (decimal) return false;
    return switch (unit) {
        0x5E74 => digits == 4, // 年
        0x6708 => value >= 1 and value <= 12, // 月
        0x65E5, 0x53F7 => value >= 1 and value <= 31, // 日、号
        else => false,
    };
}

/// 数字卡的值是数量、只是日期（年份、月、日），还是不含数字。
pub fn classifyFigure(v: []const u8) FigureKind {
    var buf: [64]u21 = undefined;
    var n: usize = 0;
    var it = utf8.iter(v);
    while (it.next()) |c| {
        if (n == buf.len) break;
        buf[n] = c.cp;
        n += 1;
    }
    const cps = buf[0..n];
    var has_digit = false;
    for (cps) |cp| if (digitVal(cp) != null or cnDigit(cp)) {
        has_digit = true;
    };
    if (!has_digit) return .no_digits;
    var i: usize = 0;
    while (i < n) {
        if (digitVal(cps[i]) == null) {
            if (!dateWord(cps[i]) or cnDigit(cps[i])) return .number;
            i += 1;
            continue;
        }
        // 一串数字（可带小数点），看它后面的字。
        var j = i;
        var value: u64 = 0;
        var digits: usize = 0;
        var decimal = false;
        while (j < n) : (j += 1) {
            if (digitVal(cps[j])) |d| {
                value = value *| 10 +| d;
                digits += 1;
            } else if (cps[j] == '.' and j + 1 < n and digitVal(cps[j + 1]) != null) {
                decimal = true;
            } else break;
        }
        var unit: u21 = if (j < n) cps[j] else 0;
        // “1967-1985年”“3至5月”：前一个数用后一个数的单位。
        if (rangeMark(unit) and j + 1 < n and digitVal(cps[j + 1]) != null) {
            var k = j + 1;
            while (k < n and (digitVal(cps[k]) != null or cps[k] == '.')) k += 1;
            unit = if (k < n) cps[k] else 0;
            if (!dateUnit(unit, value, digits, decimal)) return .number;
            i = j + 1;
            continue;
        }
        if (!dateUnit(unit, value, digits, decimal)) return .number;
        i = j + 1;
    }
    return .date;
}

// ───────────────────────────── 提示 ─────────────────────────────

const Entry = struct { pos: usize, seq: usize, hint: Hint };

const Out = struct {
    arena: Allocator,
    scenes: []const Scene,
    items: std.ArrayList(Entry) = .empty,

    fn add(o: *Out, code: Code, pos: usize, field: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const s = o.scenes[pos];
        const where = if (field.len == 0)
            try std.fmt.allocPrint(o.arena, "scenes[{d}]", .{s.index})
        else
            try std.fmt.allocPrint(o.arena, "scenes[{d}].{s}", .{ s.index, field });
        try o.items.append(o.arena, .{ .pos = pos, .seq = o.items.items.len, .hint = .{
            .code = @tagName(code),
            .scene = s.id,
            .where = where,
            .message = try std.fmt.allocPrint(o.arena, fmt, args),
        } });
    }
};

fn figureHints(o: *Out, pos: usize) !void {
    const s = o.scenes[pos];
    if (!eql(s.template, "figures")) return;
    const items = dataList(s, "items") orelse return;
    for (items, 0..) |it, k| {
        const io = common.getObject(it) orelse continue;
        const v = common.str(io, "value") orelse continue;
        const field = try std.fmt.allocPrint(o.arena, "data.items[{d}].value", .{k});
        switch (classifyFigure(v)) {
            .number => {},
            .date => try o.add(.@"figure-is-date", pos, field, "数字卡的“{s}”只是日期或年份，不是数量：数字卡放金额、比例、人数、次数等数量，日期写进说明（label），或改用大事记（timeline）", .{v}),
            .no_digits => try o.add(.@"figure-is-date", pos, field, "数字卡的“{s}”不含数字：数字卡只放数量，文字要点改用 anchor、voices 等文字卡", .{v}),
        }
    }
}

fn listHints(o: *Out, pos: usize) !void {
    const s = o.scenes[pos];
    if (eql(s.template, "timeline")) {
        const n = if (dataList(s, "entries")) |l| l.len else 0;
        if (n < min_timeline_entries) try o.add(.@"timeline-short", pos, "data.entries", "大事记只有 {d} 条（至少 {d} 条，条数少时两条之间空着半屏）：补足条目，或把这几件事并进别的画面（figures、anchor）", .{ n, min_timeline_entries });
    } else if (eql(s.template, "voices")) {
        const n = if (dataList(s, "columns")) |l| l.len else 0;
        if (n == 1) try o.add(.@"voices-single", pos, "data.columns", "各方说法只有 1 栏：至少写两方的说法，只有一方时改用引语卡（quote）", .{});
    }
}

fn anchorEmpty(o: *Out, pos: usize) !void {
    const s = o.scenes[pos];
    if (!eql(s.template, "anchor")) return;
    if (dataStr(s, "text") != null) return;
    try o.add(.@"anchor-empty", pos, "data.text", "主持卡只有段落标签“{s}”，没有文字：写上这一段的要点（text），或去掉这张卡（段落开头改用段落转场）", .{dataStr(s, "section") orelse ""});
}

fn staticCard(o: *Out, pos: usize) !void {
    const s = o.scenes[pos];
    if (visual(s)) return;
    var parts: std.ArrayList([]const u8) = .empty;
    for (0..s.steps()) |k| {
        const len = s.stepEnd(k) - s.stepStart(k);
        if (len <= static_limit) continue;
        try parts.append(o.arena, if (s.steps() == 1)
            try std.fmt.allocPrint(o.arena, "整张卡约 {d:.1} 秒", .{len})
        else
            try std.fmt.allocPrint(o.arena, "第 {d} 步约 {d:.1} 秒", .{ k + 1, len }));
    }
    if (parts.items.len == 0) return;
    try o.add(.@"static-card", pos, "", "{s}画面没有变化（超过 {d:.0} 秒）：多分几步（每步出一项或一个要点，用 (step) 切），或换成照片、地图、图表", .{ try std.mem.join(o.arena, "、", parts.items), static_limit });
}

fn lowerThird(o: *Out, pos: usize) !void {
    const s = o.scenes[pos];
    if (!inList(&lower_third_templates, s.template)) return;
    const title = dataStr(s, "title") orelse return;
    var label: ?[]const u8 = null;
    if (s.chapter.len > 0 and eql(title, trimmed(s.chapter))) label = s.chapter;
    if (label == null) {
        // 前一张主持卡的段落标签。
        var j = pos;
        while (j > 0) {
            j -= 1;
            if (!eql(o.scenes[j].template, "anchor")) continue;
            if (dataStr(o.scenes[j], "section")) |sec| if (eql(sec, title)) {
                label = sec;
            };
            break;
        }
    }
    const l = label orelse return;
    try o.add(.@"lower-third-label", pos, "data.title", "屏幕标题“{s}”与段落标签“{s}”相同：字幕条写这条新闻的要点（冷开场写钩子句或片名），不要重复段落名", .{ title, l });
}

fn imageHints(o: *Out) !void {
    for (try imageRepeats(o.arena, o.scenes)) |r| {
        const prev = o.scenes[r.prev];
        try o.add(.@"image-repeat-60s", r.pos, r.image.field, "图片 {s} 在 {s}（{s}）出现过，隔 {d:.0} 秒又出现：同一张图 60 秒内不要重复用（P4），换一张图，或改用地图、图表、文字卡", .{ r.image.asset, prev.id, common.clock(o.arena, prev.start), r.gap });
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (o.scenes, 0..) |s, i| {
        for (s.images) |im| {
            if (im.thumbnail or im.width == 0 or im.width >= min_image_width) continue;
            if (seen.contains(im.file)) continue;
            try seen.put(o.arena, im.file, {});
            try o.add(.@"image-small", i, im.field, "图片 {s} 宽 {d} 像素（不到 {d}）：铺满画面会发虚，换大一些的图（find-images 的结果里挑宽的），或改用地图、图表", .{ im.asset, im.width, min_image_width });
        }
    }
}

fn anchorRepeats(o: *Out) !void {
    // 按主持卡的先后看：连着的几张主持卡（中间可以隔着别的画面）文字相同。
    var group: std.ArrayList(usize) = .empty;
    var text: ?[]const u8 = null;
    var i: usize = 0;
    while (i <= o.scenes.len) : (i += 1) {
        const cur: ?[]const u8 = if (i < o.scenes.len) blk: {
            if (!eql(o.scenes[i].template, "anchor")) continue;
            break :blk dataStr(o.scenes[i], "text");
        } else null;
        if (cur != null and text != null and eql(cur.?, text.?)) {
            try group.append(o.arena, i);
            continue;
        }
        if (group.items.len >= 2) {
            var ids: std.ArrayList([]const u8) = .empty;
            var secs: f64 = 0;
            for (group.items) |g| {
                try ids.append(o.arena, o.scenes[g].id);
                secs += o.scenes[g].duration;
            }
            try o.add(.@"anchor-repeat", group.items[0], "data.text", "{d} 张主持卡的文字相同（{s}，共约 {d:.0} 秒）：合并成一张，或改写成不同的要点（结尾可改用跟读或结语要点）", .{ group.items.len, try std.mem.join(o.arena, "、", ids.items), secs });
        }
        group.clearRetainingCapacity();
        text = cur;
        if (cur != null) try group.append(o.arena, i);
    }
}

fn templateRuns(o: *Out) !void {
    var start: usize = 0;
    var i: usize = 1;
    while (i <= o.scenes.len) : (i += 1) {
        if (i < o.scenes.len and eql(o.scenes[i].template, o.scenes[start].template)) continue;
        const n = i - start;
        if (n >= template_run_limit) {
            const first = o.scenes[start];
            const last = o.scenes[i - 1];
            try o.add(.@"template-run", start, "", "连续 {d} 个画面都是 {s}（{s}～{s}，约 {d:.0} 秒）：中间换用照片、地图、图表或别的版式", .{ n, first.template, first.id, last.id, last.end() - first.start });
        }
        start = i;
    }
}

fn byScene(_: void, a: Entry, b: Entry) bool {
    if (a.pos != b.pos) return a.pos < b.pos;
    return a.seq < b.seq;
}

/// 全部提示，按画面先后排（同一画面里按规则的先后）。
pub fn hints(arena: Allocator, scenes: []const Scene) ![]Hint {
    var o: Out = .{ .arena = arena, .scenes = scenes };
    for (0..scenes.len) |i| {
        try figureHints(&o, i);
        try listHints(&o, i);
        try anchorEmpty(&o, i);
        try staticCard(&o, i);
        try lowerThird(&o, i);
    }
    try imageHints(&o);
    try anchorRepeats(&o);
    try templateRuns(&o);
    std.mem.sort(Entry, o.items.items, {}, byScene);
    const out = try arena.alloc(Hint, o.items.items.len);
    for (o.items.items, out) |e, *h| h.* = e.hint;
    return out;
}

// ───────────────────────────── 由分镜与时间线得到输入 ─────────────────────────────

/// 素材文件 → 宽度（像素）。
pub const Widths = std.StringHashMapUnmanaged(u32);

fn addImage(arena: Allocator, sb: storyboard.Storyboard, widths: *const Widths, out: *std.ArrayList(Image), id: []const u8, field: []const u8, first: usize, last: usize, thumbnail: bool) !void {
    const a = sb.assets.get(id) orelse return;
    if (a.kind != .image) return;
    const file = a.file orelse return;
    try out.append(arena, .{ .asset = id, .file = file, .field = field, .width = widths.get(file) orelse 0, .first_step = first, .last_step = last, .thumbnail = thumbnail });
}

/// 画面上的图与它们出现在哪几步。哪些字段是图片按模板目录的声明来认（V1）；story 每步换底图
/// （image、images[0]、images[1]……，不够时沿用最后一张，与模板相同）；列表里的图算小图。
pub fn imagesOf(arena: Allocator, sb: storyboard.Storyboard, s: storyboard.Scene, widths: *const Widths) ![]Image {
    const data = common.getObject(s.data) orelse return &.{};
    const steps: usize = @max(1, s.steps);
    var out: std.ArrayList(Image) = .empty;
    if (eql(s.template.name, "story")) {
        const Pick = struct { id: []const u8, field: []const u8 };
        var picks: std.ArrayList(Pick) = .empty;
        if (common.str(data, "image")) |id| try picks.append(arena, .{ .id = id, .field = "data.image" });
        if (common.array(data, "images")) |items| for (items, 0..) |it, k| {
            const io = common.getObject(it) orelse continue;
            if (common.str(io, "image")) |id| try picks.append(arena, .{ .id = id, .field = try std.fmt.allocPrint(arena, "data.images[{d}].image", .{k}) });
        };
        if (picks.items.len == 0) return &.{};
        for (0..steps) |k| {
            const p = picks.items[@min(k + 1, picks.items.len) - 1];
            if (out.items.len > 0) {
                const prev = &out.items[out.items.len - 1];
                if (eql(prev.asset, p.id) and prev.last_step + 1 == k) {
                    prev.last_step = k;
                    continue;
                }
            }
            try addImage(arena, sb, widths, &out, p.id, p.field, k, k, false);
        }
        return out.items;
    }
    for (s.template.fields) |f| switch (f.kind) {
        .asset => if (f.asset == .image) {
            if (common.str(data, f.name)) |id| try addImage(arena, sb, widths, &out, id, try std.fmt.allocPrint(arena, "data.{s}", .{f.name}), 0, steps - 1, false);
        },
        .list => {
            const items = common.array(data, f.name) orelse continue;
            const per_item = switch (s.template.steps) {
                .per_item => |name| eql(name, f.name),
                else => false,
            };
            for (f.fields) |g| {
                if (g.kind != .asset or g.asset != .image) continue;
                for (items, 0..) |it, idx| {
                    const io = common.getObject(it) orelse continue;
                    const id = common.str(io, g.name) orelse continue;
                    // 逐项出现的列表：这一项从哪一步起出现。
                    var first: usize = 0;
                    if (per_item) {
                        while (first + 1 < steps and catalog.shownItems(@intCast(first + 1), @intCast(steps), @intCast(items.len)) <= idx) first += 1;
                    }
                    try addImage(arena, sb, widths, &out, id, try std.fmt.allocPrint(arena, "data.{s}[{d}].{s}", .{ f.name, idx, g.name }), first, steps - 1, true);
                }
            }
        },
        else => {},
    };
    return out.items;
}

/// 由分镜与时间线（估计或实际）得到规则的输入。`keep` 标出保留的画面，与时间线的画面依次对应；
/// `transitions` 是进入每个保留画面的转场（与时间线的画面依次对应），没有时一律按硬切（"cut"）算。
pub fn scenesFrom(arena: Allocator, sb: storyboard.Storyboard, tl: timeline.Timeline, keep: []const bool, transitions: ?[]const []const u8, widths: *const Widths) ![]Scene {
    var out: std.ArrayList(Scene) = .empty;
    var chapter: []const u8 = "";
    var pending = false;
    var k: usize = 0;
    for (sb.scenes, 0..) |s, i| {
        for (sb.chapters) |ch| if (eql(ch.start, s.id)) {
            chapter = ch.title;
            pending = true;
        };
        if (!keep[i]) continue;
        if (k >= tl.scenes.len) break;
        const t = tl.scenes[k];
        const transition = if (transitions) |ts| (if (k < ts.len) ts[k] else "cut") else "cut";
        k += 1;
        try out.append(arena, .{
            .index = i,
            .id = s.id,
            .template = s.template.name,
            .data = s.data,
            .start = t.start,
            .duration = t.duration,
            .step_starts = t.step_starts,
            .images = try imagesOf(arena, sb, s, widths),
            .chapter = chapter,
            .chapter_start = pending,
            .item = s.item,
            .transition = transition,
        });
        pending = false;
    }
    return out.items;
}

/// 用 ffprobe 量图片宽度；量不出时用素材里写的 width，再不行记 0（不查尺寸）。
pub fn measureWidths(arena: Allocator, io: std.Io, ffprobe: []const u8, sb: storyboard.Storyboard) !Widths {
    var w: Widths = .empty;
    var it = sb.assets.iterator();
    while (it.next()) |e| {
        const a = e.value_ptr.*;
        if (a.kind != .image) continue;
        const file = a.file orelse continue;
        if (w.contains(file)) continue;
        var width: u32 = 0;
        const r = sys.run(arena, io, &.{ ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width", "-of", "csv=p=0", file }, .{ .timeout_s = 30 });
        if (r.ok) width = std.fmt.parseInt(u32, std.mem.trim(u8, r.stdout, " \r\n,"), 10) catch 0;
        if (width == 0) if (common.getObject(a.raw)) |o| {
            if (common.int(o, "width")) |x| width = @intCast(@max(0, @min(x, 1 << 20)));
        };
        try w.put(arena, file, width);
    }
    return w;
}

pub const Review = struct { hints: []const Hint, metrics: metrics.Metrics };

/// 一次给出提示与节奏指标。`transitions` 见 scenesFrom；`estimated` 为真表示时间线是估计的（validate）。
pub fn review(arena: Allocator, io: std.Io, cfg: *const config.Config, sb: storyboard.Storyboard, tl: timeline.Timeline, keep: []const bool, transitions: ?[]const []const u8, estimated: bool) !Review {
    const widths = try measureWidths(arena, io, cfg.paths.ffprobe, sb);
    const scenes = try scenesFrom(arena, sb, tl, keep, transitions, &widths);
    return .{ .hints = try hints(arena, scenes), .metrics = try metrics.compute(arena, scenes, estimated) };
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

/// 测试用的画面：每步等长。
pub fn testScene(arena: Allocator, index: usize, id: []const u8, template: []const u8, data_json: []const u8, start: f64, duration: f64, steps: usize) !Scene {
    const ss = try arena.alloc(f64, steps);
    for (ss, 0..) |*x, k| x.* = duration * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(steps));
    return .{ .index = index, .id = id, .template = template, .data = try common.parse(arena, data_json), .start = start, .duration = duration, .step_starts = ss };
}

fn codes(arena: Allocator, hs: []const Hint) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (hs) |h| try list.append(arena, try std.fmt.allocPrint(arena, "{s}@{s}", .{ h.code, h.scene }));
    return std.mem.join(arena, " ", list.items);
}

test "数字卡的值：日期、年份、不含数字" {
    try testing.expectEqual(FigureKind.date, classifyFigure("2027年度"));
    try testing.expectEqual(FigureKind.date, classifyFigure("18日"));
    try testing.expectEqual(FigureKind.date, classifyFigure("21日前后"));
    try testing.expectEqual(FigureKind.date, classifyFigure("1976年"));
    try testing.expectEqual(FigureKind.date, classifyFigure("2025年3月"));
    try testing.expectEqual(FigureKind.date, classifyFigure("12月15日"));
    try testing.expectEqual(FigureKind.date, classifyFigure("1967-1985年"));
    try testing.expectEqual(FigureKind.date, classifyFigure("3月"));
    try testing.expectEqual(FigureKind.no_digits, classifyFigure("哈吉、乌吉"));
    try testing.expectEqual(FigureKind.no_digits, classifyFigure("创纪录"));
    try testing.expectEqual(FigureKind.number, classifyFigure("一年"));
    try testing.expectEqual(FigureKind.number, classifyFigure("18个月至两年"));
    try testing.expectEqual(FigureKind.number, classifyFigure("约52%"));
    try testing.expectEqual(FigureKind.number, classifyFigure("2.5倍"));
    try testing.expectEqual(FigureKind.number, classifyFigure("第21次"));
    try testing.expectEqual(FigureKind.number, classifyFigure("30年"));
    try testing.expectEqual(FigureKind.number, classifyFigure("105%至123%"));
    try testing.expectEqual(FigureKind.number, classifyFigure("3000至3500公里"));
    try testing.expectEqual(FigureKind.number, classifyFigure("13个月"));
    try testing.expectEqual(FigureKind.number, classifyFigure("40日元"));
    try testing.expectEqual(FigureKind.number, classifyFigure("2.5月"));
}

test "figure-is-date、timeline-short、voices-single、anchor-empty" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const scenes = [_]Scene{
        try testScene(a, 0, "f", "figures", "{\"items\":[{\"value\":\"2027年度\",\"label\":\"x\"},{\"value\":\"约52%\",\"label\":\"y\"},{\"value\":\"哈吉、乌吉\",\"label\":\"z\"}]}", 0, 9, 3),
        try testScene(a, 1, "t", "timeline", "{\"entries\":[{\"date\":\"1月\",\"text\":\"a\"},{\"date\":\"2月\",\"text\":\"b\"}]}", 9, 8, 2),
        try testScene(a, 2, "v", "voices", "{\"columns\":[{\"who\":\"甲\",\"says\":\"a\"}]}", 17, 6, 1),
        try testScene(a, 3, "a", "anchor", "{\"section\":\"要闻\"}", 23, 3, 1),
        try testScene(a, 4, "a2", "anchor", "{\"section\":\"要闻\",\"text\":\"要点\"}", 26, 3, 1),
    };
    const hs = try hints(a, &scenes);
    try testing.expectEqualStrings("figure-is-date@f figure-is-date@f timeline-short@t voices-single@v anchor-empty@a", try codes(a, hs));
    try testing.expectEqualStrings("scenes[0].data.items[0].value", hs[0].where);
    try testing.expectEqualStrings("scenes[0].data.items[2].value", hs[1].where);
    try testing.expect(std.mem.indexOf(u8, hs[1].message, "不含数字") != null);
}

test "image-repeat-60s 与 image-small：隔着别的画面也算，缩略图不算" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var s0 = try testScene(a, 0, "teasers", "teasers", "{}", 0, 10, 1);
    s0.images = &.{.{ .asset = "i1", .file = "/x/1.jpg", .width = 300, .thumbnail = true }};
    var s1 = try testScene(a, 1, "s1", "story", "{}", 10, 10, 1);
    s1.images = &.{.{ .asset = "i1", .file = "/x/1.jpg", .field = "data.image", .width = 640 }};
    const s2 = try testScene(a, 2, "s2", "figures", "{\"items\":[]}", 20, 10, 2);
    var s3 = try testScene(a, 3, "s3", "story", "{}", 30, 10, 2);
    // 同一画面连着两步用同一张图算一次；第三张是另一个编号指向同一个文件。
    s3.images = &.{
        .{ .asset = "i1", .file = "/x/1.jpg", .field = "data.image", .width = 640, .first_step = 0, .last_step = 1 },
    };
    const s4 = try testScene(a, 4, "s4", "anchor", "{\"section\":\"x\",\"text\":\"y\"}", 40, 70, 1);
    var s5 = try testScene(a, 5, "s5", "story", "{}", 110, 10, 1);
    s5.images = &.{.{ .asset = "i9", .file = "/x/1.jpg", .field = "data.image", .width = 640 }};
    const scenes = [_]Scene{ s0, s1, s2, s3, s4, s5 };
    const reps = try imageRepeats(a, &scenes);
    try testing.expectEqual(@as(usize, 1), reps.len);
    try testing.expectEqual(@as(usize, 3), reps[0].pos);
    try testing.expectApproxEqAbs(@as(f64, 10), reps[0].gap, 1e-9);
    const hs = try hints(a, &scenes);
    // s1 的小图只报一次；s5 与 s3 隔了 70 秒，不算重复；s4 一步 70 秒是静止的文字卡。
    try testing.expectEqualStrings("image-small@s1 image-repeat-60s@s3 static-card@s4", try codes(a, hs));
    try testing.expectEqualStrings("scenes[3].data.image", hs[1].where);
}

test "anchor-repeat、template-run、static-card" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const scenes = [_]Scene{
        try testScene(a, 0, "e1", "anchor", "{\"section\":\"结语\",\"text\":\"片名\"}", 0, 13, 1),
        try testScene(a, 1, "e2", "anchor", "{\"section\":\"结语\",\"text\":\"片名\"}", 13, 13, 1),
        try testScene(a, 2, "e3", "anchor", "{\"section\":\"结语\",\"text\":\"片名\"}", 26, 13, 1),
        try testScene(a, 3, "e4", "anchor", "{\"section\":\"结语\",\"text\":\"另一句\"}", 39, 5, 1),
        try testScene(a, 4, "f", "figures", "{\"items\":[]}", 44, 30, 3),
    };
    const hs = try hints(a, &scenes);
    try testing.expectEqualStrings("static-card@e1 anchor-repeat@e1 template-run@e1 static-card@e2 static-card@e3", try codes(a, hs));
    try testing.expect(std.mem.indexOf(u8, hs[1].message, "e1、e2、e3") != null);
    try testing.expect(std.mem.indexOf(u8, hs[2].message, "连续 4 个画面都是 anchor") != null);
}

test "static-card 按步算，非文字画面不算" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var f = try testScene(a, 0, "f", "figures", "{\"items\":[]}", 0, 30, 3);
    f.step_starts = &.{ 0, 4, 17 }; // 4 秒、13 秒、13 秒
    const s = try testScene(a, 1, "s", "story", "{}", 30, 20, 1);
    const hs = try hints(a, &.{ f, s });
    try testing.expectEqual(@as(usize, 1), hs.len);
    try testing.expectEqualStrings("static-card", hs[0].code);
    try testing.expect(std.mem.indexOf(u8, hs[0].message, "第 2 步约 13.0 秒、第 3 步约 13.0 秒") != null);
}

test "lower-third-label：章节标题或前一张主持卡的段落标签" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var cold = try testScene(a, 1, "cold", "story", "{\"title\":\"开篇\"}", 0, 8, 1);
    cold.chapter = "开篇";
    const anchor = try testScene(a, 2, "seg", "anchor", "{\"section\":\"要闻\",\"text\":\"x\"}", 8, 4, 1);
    var s1 = try testScene(a, 3, "s1", "story", "{\"title\":\"要闻\"}", 12, 8, 1);
    s1.chapter = "第一部分";
    var s2 = try testScene(a, 4, "s2", "story", "{\"title\":\"日本拟提高自付比例\"}", 20, 8, 1);
    s2.chapter = "第一部分";
    const hs = try hints(a, &.{ cold, anchor, s1, s2 });
    try testing.expectEqualStrings("lower-third-label@cold lower-third-label@s1", try codes(a, hs));
    try testing.expectEqualStrings("scenes[1].data.title", hs[0].where);
}

const TestResolver = struct {
    fn yes(_: *const anyopaque, _: []const u8) bool {
        return true;
    }
    fn region(_: *const anyopaque, _: []const u8, _: []const u8) bool {
        return true;
    }
};

test "由分镜与时间线得到输入：章节、每步的底图、缩略图" {
    var st = std.heap.ArenaAllocator.init(testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const dummy: u8 = 0;
    const opts: storyboard.Options = .{
        .cfg = .{},
        .root = "/r",
        .require_bookends = false,
        .resolver = .{ .ctx = &dummy, .fileExists = TestResolver.yes, .viewExists = TestResolver.yes, .placeExists = TestResolver.yes, .regionExists = TestResolver.region },
    };
    var problems = common.Problems.init(a);
    const v = try common.parse(a,
        \\{"version":1,"id":"t","title":"t","date":"2026-12-17",
        \\ "chapters":[{"title":"开篇","start":"a"},{"title":"要闻","start":"r"}],
        \\ "assets":{"i1":{"kind":"image","file":"1.jpg","credit":"x"},"i2":{"kind":"image","file":"2.jpg","credit":"x"},"i3":{"kind":"image","file":"3.jpg","credit":"x"}},
        \\ "scenes":[
        \\  {"id":"a","template":"teasers","data":{"items":[{"text":"一","image":"i3"},{"text":"二"},{"text":"三","image":"i2"}]},"steps":3,
        \\   "lines":[{"voice":"anchor","text":"一"},{"voice":"anchor","text":"二","step":2},{"voice":"anchor","text":"三","step":3}]},
        \\  {"id":"r","template":"anchor","data":{"section":"要闻"},"reserve":true,"lines":[{"voice":"anchor","text":"一"}]},
        \\  {"id":"b","template":"story","data":{"title":"x","image":"i1","images":[{"image":"i1"},{"image":"i2"}]},"steps":3,
        \\   "lines":[{"voice":"anchor","text":"一"},{"voice":"anchor","text":"二","step":2},{"voice":"anchor","text":"三","step":3}]}
        \\ ]}
    );
    const sb = storyboard.load(a, v, opts, &problems) orelse {
        for (problems.slice()) |p| std.debug.print("{s}\n", .{p});
        return error.TestUnexpectedResult;
    };
    var widths: Widths = .empty;
    try widths.put(a, "/r/1.jpg", 640);
    const keep = [_]bool{ true, false, true };
    var no_lines = [_]timeline.LineOut{};
    const tl: timeline.Timeline = .{
        .fps = 25,
        .scenes = @constCast(&[_]timeline.SceneOut{
            .{ .start = 0, .duration = 9, .start_frame = 0, .frames = 225, .step_starts = @constCast(&[_]f64{ 0, 3, 6 }), .lines_start = 0, .lines_end = 3 },
            .{ .start = 9, .duration = 9, .start_frame = 225, .frames = 225, .step_starts = @constCast(&[_]f64{ 0, 3, 6 }), .lines_start = 3, .lines_end = 6 },
        }),
        .lines = &no_lines,
        .total = 18,
        .total_frames = 450,
    };
    const scenes = try scenesFrom(a, sb, tl, &keep, &.{ "cut", "dissolve" }, &widths);
    try testing.expectEqual(@as(usize, 2), scenes.len);
    try testing.expectEqualStrings("开篇", scenes[0].chapter);
    // 被删的 r 开的章算到 b。
    try testing.expectEqualStrings("要闻", scenes[1].chapter);
    try testing.expect(scenes[1].chapter_start);
    try testing.expectEqual(@as(usize, 2), scenes[1].index);
    // 提要：两张缩略图，第三项从第 3 步起出现。
    try testing.expectEqual(@as(usize, 2), scenes[0].images.len);
    try testing.expect(scenes[0].images[0].thumbnail);
    try testing.expectEqual(@as(usize, 2), scenes[0].images[1].first_step);
    // story：第 1、2 步都是 i1（合成一次出现），第 3 步换 i2。
    const im = scenes[1].images;
    try testing.expectEqual(@as(usize, 2), im.len);
    try testing.expectEqual(@as(usize, 1), im[0].last_step);
    try testing.expectEqual(@as(u32, 640), im[0].width);
    try testing.expectEqualStrings("data.images[1].image", im[1].field);
    try testing.expect(visual(scenes[1]));
    try testing.expectEqualStrings("dissolve", scenes[1].transition);
}
