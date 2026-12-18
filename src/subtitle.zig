//! 字幕（U1～U3）：用显示文字，在标点处断开，每条不超过 18 字、至少 1 秒；
//! 有逐字时间戳时按时间戳定时，没有时在句内按读音的分量分配时间。

const std = @import("std");
const utf8 = @import("utf8.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;

/// 显示文字 [text_start, text_end) 读作配音文字 [speech_start, speech_end)（字节区间）。
pub const Segment = struct { text_start: usize, text_end: usize, speech_start: usize, speech_end: usize };

/// 逐字时间戳：与配音文字里非空白的码位一一对应，相对这一句音频的开头。
pub const CharTime = struct { start: f64, end: f64 };

pub const LineIn = struct {
    text: []const u8,
    speech: []const u8,
    segments: []const Segment = &.{},
    /// 这一句在全片里的起止。
    start: f64,
    end: f64,
    chars: []const CharTime = &.{},
};

pub const Cue = struct { start: f64, end: f64, text: []const u8 };

pub const Options = struct {
    max_chars: f64 = 18,
    min_seconds: f64 = 1.0,
};

fn isBreak(cp: u21) bool {
    return switch (cp) {
        '，', '。', '；', '：', '！', '？', '、', ',', ';', ':', '!', '?', '…', '—' => true,
        else => false,
    };
}

fn isStrippable(cp: u21) bool {
    return switch (cp) {
        '，', '。', '；', '：', '、', ',', '.', ';', ':', ' ', '　', '—', '…' => true,
        else => false,
    };
}

fn isAsciiWord(cp: u21) bool {
    return cp < 0x80 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '.' or cp == '%' or cp == '-' or cp == '\'');
}

/// 把显示文字切成若干块（字节区间），每块不超过 max 字，优先在标点处断开。
pub fn split(arena: Allocator, text: []const u8, max: f64) ![]const [2]usize {
    // 一、按标点切成小句。
    var clauses: std.ArrayList([2]usize) = .empty;
    var it = utf8.iter(text);
    var start: usize = 0;
    while (it.next()) |c| {
        if (isBreak(c.cp)) {
            // 连续的标点（如“？”后的引号）归前一句。
            var end = c.end;
            var peek = utf8.Iter{ .s = text, .i = end };
            while (peek.next()) |d| {
                if (isBreak(d.cp) or d.cp == '”' or d.cp == '」' or d.cp == '』' or d.cp == '）' or d.cp == ')') end = d.end else break;
            }
            it.i = end;
            try clauses.append(arena, .{ start, end });
            start = end;
        }
    }
    if (start < text.len) try clauses.append(arena, .{ start, text.len });

    // 二、小句装箱；超长的小句再切。
    var out: std.ArrayList([2]usize) = .empty;
    var cur: ?[2]usize = null;
    for (clauses.items) |cl| {
        const len = utf8.displayLen(text[cl[0]..cl[1]]);
        if (len > max) {
            if (cur) |c| try out.append(arena, c);
            cur = null;
            try splitLong(arena, text, cl, max, &out);
            continue;
        }
        if (cur) |c| {
            if (utf8.displayLen(text[c[0]..cl[1]]) <= max) {
                cur = .{ c[0], cl[1] };
            } else {
                try out.append(arena, c);
                cur = cl;
            }
        } else cur = cl;
    }
    if (cur) |c| try out.append(arena, c);
    return out.items;
}

/// 断开处的加分：断在虚词前、“的了着过”后，读起来像一个意群；断在拉丁字母词或数字中间不行。
fn breakBonus(before: u21, after: u21) f64 {
    if (isAsciiWord(before) and isAsciiWord(after)) return -100;
    if (isBreak(after) or isStrippable(after)) return -100;
    var bonus: f64 = 0;
    switch (before) {
        '的', '了', '着', '过', '地', '得' => bonus += 2.5,
        else => {},
    }
    switch (after) {
        '和', '与', '及', '或', '但', '而', '并', '且' => bonus += 3,
        '在', '对', '从', '向', '把', '被', '将', '是', '只', '也', '都', '就', '又', '还', '以', '为', '于', '给', '让', '由', '因', '所', '这', '那', '其', '该', '各', '每', '据', '已', '正', '仍', '再', '不', '没' => bonus += 2.5,
        else => {},
    }
    // 介词、副词留在块尾，后半句就没了头（“只|能”“对|中国”）。
    switch (before) {
        '在', '对', '从', '向', '把', '被', '将', '只', '也', '都', '就', '又', '还', '以', '为', '于', '给', '让', '由', '因', '所', '这', '那', '其', '该', '各', '每', '据', '已', '正', '仍', '再', '不', '没', '和', '与', '及', '或', '但', '而', '并', '且' => bonus -= 3,
        else => {},
    }
    // 数字后面紧跟量词时不拆开（“3成”“15日”）。
    if (before < 0x80 and std.ascii.isDigit(@intCast(before)) and after >= 0x80) bonus -= 2;
    return bonus;
}

/// 没有标点的长句：分成几块，每块不超过上限；在接近均分的位置里挑读起来最顺的断点，
/// 不拆开拉丁字母词与数字。
fn splitLong(arena: Allocator, text: []const u8, range: [2]usize, max: f64, out: *std.ArrayList([2]usize)) !void {
    var items: std.ArrayList(utf8.Iter.Item) = .empty;
    var weights: std.ArrayList(f64) = .empty;
    var it = utf8.Iter{ .s = text, .i = range[0] };
    var total: f64 = 0;
    while (it.i < range[1]) {
        const c = it.next() orelse break;
        const w: f64 = if (c.cp < 0x80) 0.5 else 1.0;
        try items.append(arena, c);
        try weights.append(arena, w);
        total += w;
    }
    const n = items.items.len;
    // 句末的标点会被去掉，不算进均分的长度。
    var tail: f64 = 0;
    var k = n;
    while (k > 0 and (isBreak(items.items[k - 1].cp) or isStrippable(items.items[k - 1].cp))) : (k -= 1) tail += weights.items[k - 1];
    var pieces: usize = @intFromFloat(@ceil(total / max));
    var start: usize = 0;
    var remaining = total;
    while (pieces > 1 and start < n) : (pieces -= 1) {
        const per = (remaining - tail) / @as(f64, @floatFromInt(pieces));
        var best: ?usize = null;
        var best_score: f64 = -std.math.inf(f64);
        var best_acc: f64 = 0;
        var acc: f64 = 0;
        var i = start;
        while (i + 1 < n) : (i += 1) {
            acc += weights.items[i];
            if (acc > max + 1e-9) break;
            const cut = i + 1;
            // 剩下的还要放得进剩下的块。
            if (remaining - acc > max * @as(f64, @floatFromInt(pieces - 1)) + 1e-9) continue;
            // 离均分点每差一个字扣 0.5 分：宁可两块长短不一，也要断在意群处。
            const score = -0.5 * @abs(acc - per) + breakBonus(items.items[cut - 1].cp, items.items[cut].cp);
            if (score > best_score) {
                best = cut;
                best_score = score;
                best_acc = acc;
            }
        }
        const cut = best orelse break;
        try out.append(arena, .{ items.items[start].start, items.items[cut].start });
        remaining -= best_acc;
        start = cut;
    }
    if (start < n) try out.append(arena, .{ items.items[start].start, range[1] });
}

/// 去掉块尾的逗号句号之类（问号、叹号、引号保留）与首尾空白。
pub fn tidy(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b) {
        var it = utf8.Iter{ .s = s, .i = a };
        const c = it.next() orelse break;
        if (c.cp == ' ' or c.cp == '　') a = c.end else break;
    }
    while (b > a) {
        var j = b - 1;
        while (j > a and (s[j] & 0xC0) == 0x80) j -= 1;
        var it = utf8.Iter{ .s = s, .i = j };
        const c = it.next() orelse break;
        if (isStrippable(c.cp)) b = j else break;
    }
    return s[a..b];
}

/// 显示文字的位置 → 配音文字的位置（按段内比例）。
fn toSpeech(segments: []const Segment, text_len: usize, speech_len: usize, x: usize) f64 {
    if (segments.len == 0) {
        if (text_len == 0) return 0;
        return @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(text_len)) * @as(f64, @floatFromInt(speech_len));
    }
    for (segments) |s| {
        if (x >= s.text_start and x <= s.text_end) {
            const tl = s.text_end - s.text_start;
            const sl: f64 = @floatFromInt(s.speech_end - s.speech_start);
            if (tl == 0) return @floatFromInt(s.speech_start);
            return @as(f64, @floatFromInt(s.speech_start)) + @as(f64, @floatFromInt(x - s.text_start)) / @as(f64, @floatFromInt(tl)) * sl;
        }
    }
    return @floatFromInt(speech_len);
}

/// 读音分量：汉字 1，拉丁字母 0.4，停顿标点 0.5～0.8，其余 0。
/// 拼音标注 `[行](hang2)` 的记号（方括号、圆括号与拼音字母）不算：speechTime 按 utf8.markMask 跳过它们，
/// 整个标注只算方括号里的字。
fn weight(cp: u21) f64 {
    if (utf8.isHan(cp)) return 1.0;
    if (cp < 0x80 and std.ascii.isAlphanumeric(@intCast(cp))) return 0.4;
    return switch (cp) {
        '，', '、', ',', '：', ':' => 0.5,
        '。', '；', '！', '？', '.', ';', '!', '?' => 0.8,
        else => 0,
    };
}

/// 配音文字字节位置 → 相对本句开头的时间。
/// `marks` 是配音文字的标注记号掩码（utf8.markMask）：没有逐字时间戳时按读音分量分配，记号不占时间；
/// 有逐字时间戳时给 null。
fn speechTime(line: LineIn, pos: f64, is_end: bool, marks: ?[]const bool) f64 {
    const dur = line.end - line.start;
    const p: usize = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(line.speech.len)), @round(pos))));
    if (line.chars.len > 0) {
        // 数 p 之前有几个非空白码位。
        var it = utf8.iter(line.speech[0..p]);
        var n: usize = 0;
        while (it.next()) |c| {
            if (!utf8.isSpace(c.cp)) n += 1;
        }
        if (is_end) {
            if (n == 0) return line.chars[0].start;
            return line.chars[@min(n, line.chars.len) - 1].end;
        }
        if (n >= line.chars.len) return line.chars[line.chars.len - 1].end;
        return line.chars[n].start;
    }
    var total: f64 = 0;
    var before: f64 = 0;
    var it = utf8.iter(line.speech);
    while (it.next()) |c| {
        if (marks) |m| if (m[c.start]) continue;
        const w = weight(c.cp);
        if (c.end <= p) before += w;
        total += w;
    }
    if (total == 0) return 0;
    return before / total * dur;
}

/// 生成一句的字幕条。
pub fn cuesForLine(arena: Allocator, line: LineIn, opts: Options) ![]Cue {
    const chunks = try split(arena, line.text, opts.max_chars);
    // 没有逐字时间戳时按读音分量分配：先标出拼音标注的记号，它们不占时间。
    const marks: ?[]const bool = if (line.chars.len == 0) try utf8.markMask(arena, line.speech) else null;
    var cues: std.ArrayList(Cue) = .empty;
    for (chunks) |ch| {
        const shown = tidy(line.text[ch[0]..ch[1]]);
        if (shown.len == 0) continue;
        const a = speechTime(line, toSpeech(line.segments, line.text.len, line.speech.len, ch[0]), false, marks);
        const b = speechTime(line, toSpeech(line.segments, line.text.len, line.speech.len, ch[1]), true, marks);
        try cues.append(arena, .{ .start = line.start + a, .end = line.start + @max(a, b), .text = shown });
    }
    if (cues.items.len > 0) {
        // 有逐字时间戳时第一条从开口算起（模型输出的开头常有 0.3 秒左右的静音）；没有时从这一句的开头算起。
        if (line.chars.len == 0) cues.items[0].start = line.start;
        cues.items[cues.items.len - 1].end = line.end;
        // 相邻的条首尾相接。
        for (cues.items[0 .. cues.items.len - 1], 1..) |*c, i| c.end = cues.items[i].start;
    }
    return cues.items;
}

/// 整片的字幕：逐句生成，再保证每条至少 min_seconds（合并或延长）。
pub fn build(arena: Allocator, lines: []const LineIn, opts: Options) ![]Cue {
    var all: std.ArrayList(Cue) = .empty;
    var line_of: std.ArrayList(usize) = .empty;
    for (lines, 0..) |l, li| {
        const cs = try cuesForLine(arena, l, opts);
        for (cs) |c| {
            try all.append(arena, c);
            try line_of.append(arena, li);
        }
    }
    // 太短的条：先试着与同一句的相邻条合并，合并后仍不超过字数上限才合并。
    var i: usize = 0;
    while (i < all.items.len) {
        const c = all.items[i];
        if (c.end - c.start >= opts.min_seconds) {
            i += 1;
            continue;
        }
        const same_next = i + 1 < all.items.len and line_of.items[i + 1] == line_of.items[i];
        const same_prev = i > 0 and line_of.items[i - 1] == line_of.items[i];
        if (same_next) {
            const n = all.items[i + 1];
            const joined = try std.mem.concat(arena, u8, &.{ c.text, "，", n.text });
            if (utf8.displayLen(joined) <= opts.max_chars) {
                all.items[i] = .{ .start = c.start, .end = n.end, .text = joined };
                _ = all.orderedRemove(i + 1);
                _ = line_of.orderedRemove(i + 1);
                continue;
            }
        }
        if (same_prev) {
            const p = all.items[i - 1];
            const joined = try std.mem.concat(arena, u8, &.{ p.text, "，", c.text });
            if (utf8.displayLen(joined) <= opts.max_chars) {
                all.items[i - 1] = .{ .start = p.start, .end = c.end, .text = joined };
                _ = all.orderedRemove(i);
                _ = line_of.orderedRemove(i);
                continue;
            }
        }
        // 合并不了：往后延长到 min_seconds，但不压到下一条的开头。
        const limit = if (i + 1 < all.items.len) all.items[i + 1].start else c.start + opts.min_seconds;
        all.items[i].end = @max(c.end, @min(c.start + opts.min_seconds, limit));
        // 仍不够时，把下一条的开头往后推一点（下一条够长才推）。
        if (all.items[i].end - c.start < opts.min_seconds and i + 1 < all.items.len) {
            const need = c.start + opts.min_seconds - all.items[i].end;
            const n = all.items[i + 1];
            if (n.end - n.start - need >= opts.min_seconds) {
                all.items[i].end += need;
                all.items[i + 1].start += need;
            }
        }
        i += 1;
    }
    return all.items;
}

fn srtTime(w: *std.Io.Writer, t: f64) !void {
    const ms_total: u64 = @intFromFloat(@max(0, @round(t * 1000)));
    const h = ms_total / 3_600_000;
    const m = (ms_total / 60_000) % 60;
    const s = (ms_total / 1000) % 60;
    const ms = ms_total % 1000;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2},{d:0>3}", .{ h, m, s, ms });
}

pub fn writeSrt(w: *std.Io.Writer, cues: []const Cue) !void {
    for (cues, 1..) |c, i| {
        try w.print("{d}\n", .{i});
        try srtTime(w, c.start);
        try w.writeAll(" --> ");
        try srtTime(w, c.end);
        try w.print("\n{s}\n\n", .{c.text});
    }
}

// ───────────────────────────── 测试 ─────────────────────────────

test "在标点处断开，每条不超过 18 字" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "日本政府15日公布医疗费分担方案，70至74岁老人的自付比例将从两成提高到三成，预计明年4月起实施。";
    const chunks = try split(arena, text, 18);
    for (chunks) |c| try std.testing.expect(utf8.displayLen(text[c[0]..c[1]]) <= 18);
    try std.testing.expectEqualStrings("日本政府15日公布医疗费分担方案", tidy(text[chunks[0][0]..chunks[0][1]]));
    try std.testing.expectEqual(@as(usize, 4), chunks.len);
}

test "没有标点的长句均分，不拆开英文词" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "国际货币基金组织IMF下调今年全球经济增长预期至百分之三点二并警告风险上升";
    const chunks = try split(arena, text, 18);
    try std.testing.expect(chunks.len == 2);
    for (chunks) |c| {
        const s = text[c[0]..c[1]];
        try std.testing.expect(utf8.displayLen(s) <= 18);
        try std.testing.expect(!std.mem.endsWith(u8, s, "I") and !std.mem.endsWith(u8, s, "IM"));
    }
}

test "长句在意群处断开" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "画面与配音里的事实只能来自当期报纸和读过的原文", "画面与配音里的事实只能来自当期报纸和读过的原文。" }) |text| {
        const chunks = try split(arena, text, 18);
        try std.testing.expectEqual(@as(usize, 2), chunks.len);
        try std.testing.expectEqualStrings("画面与配音里的事实", text[chunks[0][0]..chunks[0][1]]);
    }
}

test "有时间戳时第一条从开口算起" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "各位观众好。";
    var chars: [6]CharTime = undefined;
    for (&chars, 0..) |*c, i| c.* = .{ .start = 0.3 + @as(f64, @floatFromInt(i)) * 0.2, .end = 0.5 + @as(f64, @floatFromInt(i)) * 0.2 };
    const line: LineIn = .{ .text = text, .speech = text, .start = 10, .end = 11.6, .chars = &chars };
    const cues = try cuesForLine(arena, line, .{});
    try std.testing.expectEqual(@as(usize, 1), cues.len);
    try std.testing.expectApproxEqAbs(@as(f64, 10.3), cues[0].start, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 11.6), cues[0].end, 1e-9);
}

test "按时间戳定时" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 配音文字与显示文字相同，每字 0.25 秒。
    const text = "第一句话很短，第二句话也很短。";
    var chars: [13]CharTime = undefined;
    for (&chars, 0..) |*c, i| c.* = .{ .start = @as(f64, @floatFromInt(i)) * 0.25, .end = @as(f64, @floatFromInt(i + 1)) * 0.25 };
    const line: LineIn = .{ .text = text, .speech = text, .start = 10, .end = 13.5, .chars = &chars };
    const cues = try cuesForLine(arena, line, .{ .max_chars = 8 });
    try std.testing.expectEqual(@as(usize, 2), cues.len);
    try std.testing.expectEqualStrings("第一句话很短", cues[0].text);
    try std.testing.expectApproxEqAbs(@as(f64, 10 + 7 * 0.25), cues[1].start, 1e-9);
}

test "没有时间戳时按读音分量分配，配音文字更长时按段映射" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "共有1200人，全部获救。";
    const speech = "共有一千二百人，全部获救。";
    // “共有”不变，“1200”读作“一千二百”，其余不变。
    const segs = [_]Segment{
        .{ .text_start = 0, .text_end = 6, .speech_start = 0, .speech_end = 6 },
        .{ .text_start = 6, .text_end = 10, .speech_start = 6, .speech_end = 18 },
        .{ .text_start = 10, .text_end = text.len, .speech_start = 18, .speech_end = speech.len },
    };
    const line: LineIn = .{ .text = text, .speech = speech, .segments = &segs, .start = 0, .end = 4.0 };
    const cues = try cuesForLine(arena, line, .{ .max_chars = 6 });
    try std.testing.expectEqual(@as(usize, 2), cues.len);
    // 前半：共有一千二百人，= 7 字 + 逗号 0.5；后半 4 字 + 句号 0.8；共 12.3。
    try std.testing.expectApproxEqAbs(@as(f64, 7.5 / 12.3 * 4.0), cues[1].start, 1e-6);
}

/// 测试用：显示文字 plain 与配音文字 marked（去掉拼音标注就是 plain）逐字对应的段，每个字一段，
/// 标注的记号归它标的那个字。
fn perCharSegments(arena: Allocator, plain: []const u8, marked: []const u8) ![]Segment {
    const mask = try utf8.markMask(arena, marked);
    var out: std.ArrayList(Segment) = .empty;
    var s: usize = 0;
    var t: usize = 0;
    while (t < plain.len) {
        const start = s;
        while (mask[s]) s += 1;
        var it = utf8.Iter{ .s = marked, .i = s };
        s = it.next().?.end;
        while (s < marked.len and mask[s]) s += 1;
        it = .{ .s = plain, .i = t };
        const te = it.next().?.end;
        try out.append(arena, .{ .text_start = t, .text_end = te, .speech_start = start, .speech_end = s });
        t = te;
    }
    return out.items;
}

test "拼音标注只算方括号里的字：带标注与不带标注，字幕条的起止一致" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "这家银行的行长表示，需要重新调整利率。";
    const marked = "这家银[行](hang2)的[行](hang2)长表示，需要[重](chong2)新[调](tiao2)整利率。";
    const plain_line: LineIn = .{ .text = text, .speech = text, .start = 10, .end = 20 };
    const marked_line: LineIn = .{ .text = text, .speech = marked, .segments = try perCharSegments(arena, text, marked), .start = 10, .end = 20 };
    const a = try cuesForLine(arena, plain_line, .{});
    const b = try cuesForLine(arena, marked_line, .{});
    // 两个小句合起来超过 18 字，分两条；分界处按分量算：前半 9 字加逗号 0.5，后半 8 字加句号 0.8，共 18.3。
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| {
        try std.testing.expectEqualStrings(x.text, y.text);
        try std.testing.expectApproxEqAbs(x.start, y.start, 1e-9);
        try std.testing.expectApproxEqAbs(x.end, y.end, 1e-9);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 10 + 9.5 / 18.3 * 10), b[1].start, 1e-9);
}

test "太短的条合并，SRT 格式" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = [_]LineIn{.{ .text = "好的，我们开始。", .speech = "好的，我们开始。", .start = 0, .end = 1.6 }};
    const cues = try build(arena, &lines, .{});
    try std.testing.expectEqual(@as(usize, 1), cues.len);
    try std.testing.expectEqualStrings("好的，我们开始", cues[0].text);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeSrt(&w, cues);
    try std.testing.expectEqualStrings("1\n00:00:00,000 --> 00:00:01,600\n好的，我们开始\n\n", w.buffered());
}
