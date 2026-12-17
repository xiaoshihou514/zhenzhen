//! 主持卡的“跟读”（第二版 B4）：一张主持卡估计超过 video.follow_after 秒（默认 15 秒）时，自动按句分步，
//! 每步显示当前这句的要点（取自这句的显示文字，太长时在分句处截短）。画面数据里多一个 follow 数组，
//! 模板按步显示。估计时长用各角色的语速（speech.chars_per_second），与 validate 的估计相同。

const std = @import("std");
const json = std.json;
const config = @import("config.zig");
const storyboard = @import("storyboard.zig");
const utf8 = @import("utf8.zig");
const Allocator = std.mem.Allocator;

/// 跟读时每步最多显示的字数（64pt 以上的大字，文字区约四行）。
pub const max_chars = 44;

/// 一句的要点：去掉读法标注；超过 max 字时截到最后一个分句标点（，、；：），没有就截到句号前的 max 字。
pub fn point(arena: Allocator, text: []const u8, max: usize) ![]const u8 {
    const plain = std.mem.trim(u8, utf8.stripMarks(arena, text), " \t\r\n");
    var cps: std.ArrayList([]const u8) = .empty;
    var it = (try std.unicode.Utf8View.init(plain)).iterator();
    while (it.nextCodepointSlice()) |c| try cps.append(arena, c);
    // 去掉句末的句号（画面上的要点不带句号）。
    while (cps.items.len > 0) {
        const last = cps.items[cps.items.len - 1];
        if (std.mem.eql(u8, last, "。") or std.mem.eql(u8, last, "；") or std.mem.eql(u8, last, "，")) {
            cps.items.len -= 1;
        } else break;
    }
    if (cps.items.len > max) {
        var cut: usize = max;
        if (!isBreak(cps.items[max])) {
            var k: usize = max;
            while (k > max / 2) : (k -= 1) {
                if (isBreak(cps.items[k - 1])) {
                    cut = k - 1;
                    break;
                }
            }
        }
        cps.items.len = cut;
    }
    return std.mem.concat(arena, u8, cps.items);
}

fn isBreak(c: []const u8) bool {
    for ([_][]const u8{ "，", "、", "；", "：", "。", "！", "？" }) |p| {
        if (std.mem.eql(u8, c, p)) return true;
    }
    return false;
}

/// 估计一个画面的配音时长（秒）。
pub fn estimate(cfg: *const config.Config, s: storyboard.Scene) f64 {
    var t: f64 = 0;
    for (s.lines, 0..) |l, i| {
        const n: f64 = @floatFromInt(utf8.nonSpaceCount(l.text));
        t += n / @max(0.5, cfg.rateFor(l.voice)) + cfg.speech.line_overhead;
        if (i + 1 < s.lines.len) t += l.pause orelse (cfg.pauses.sentence_min + cfg.pauses.sentence_max) / 2;
    }
    return t;
}

/// 把估计超时的主持卡改成跟读。返回改了几张。
pub fn apply(arena: Allocator, cfg: *const config.Config, scenes: []storyboard.Scene) !usize {
    var n: usize = 0;
    for (scenes) |*s| {
        if (!std.mem.eql(u8, s.template.name, "anchor")) continue;
        if (s.lines.len < 2 or s.lines.len > 20) continue;
        if (estimate(cfg, s.*) <= cfg.video.follow_after) continue;
        var arr = json.Array.init(arena);
        for (s.lines) |l| try arr.append(.{ .string = try point(arena, l.text, max_chars) });
        var obj: json.ObjectMap = .empty;
        if (s.data == .object) {
            var it = s.data.object.iterator();
            while (it.next()) |e| try obj.put(arena, e.key_ptr.*, e.value_ptr.*);
        }
        try obj.put(arena, "follow", .{ .array = arr });
        s.data = .{ .object = obj };
        const lines = try arena.dupe(storyboard.Line, s.lines);
        for (lines, 0..) |*l, i| l.step = @intCast(i + 1);
        s.lines = lines;
        s.steps = @intCast(lines.len);
        n += 1;
    }
    return n;
}

test "跟读的要点：去标注、去句号、在分句处截短" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("乌兹别克斯坦首次设定用气限额", try point(a, "乌兹别克斯坦首次设定用气限额。", 44));
    const long = "解体后各国追求能源自主，上游冬季放水发电，下游冬季被淹、夏季缺水，互济机制随之瓦解，至今没有恢复。";
    const p = try point(a, long, 20);
    try std.testing.expectEqualStrings("解体后各国追求能源自主，上游冬季放水发电", p);
}
