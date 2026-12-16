//! 出处检查（需求 G2、G4、G5）。
//!
//! 全是纯函数：原文由调用方按编号取来传入（G1），这里只做比较。结果分“成立”“不符”
//! “无法判断”三种并附中文原因（G5）。没有原文、换算不了、可能是译文或单位写法不同等情况
//! 一律给“无法判断”，不当作不符。
//!
//! - 原文片段（G2）：去掉空白差异后必须逐字出现在原文里；
//! - 数值（G3）：图表与数字卡的数值要与片段里的某个数字相符，配音与画面文字里的每个数字
//!   都要在原文里找到相符的（数字换算见 numbers.zig）；
//! - 引语：去掉引号与空白差异后逐字出现在原文里；
//! - 相关段落（G4）：按汉字二元组、拉丁词与数字的字面重合度，从原文里找出最相关的几段。

const std = @import("std");
const utf8 = @import("utf8.zig");
const numbers = @import("numbers.zig");

pub const Verdict = enum { holds, mismatch, unknown }; // 成立、不符、无法判断
pub const Result = struct { verdict: Verdict, reason: []const u8 };
pub const Source = struct { id: []const u8, text: []const u8 };
pub const Passage = struct { source: []const u8, start: usize, end: usize, score: f64, text: []const u8 };

/// G2：原文片段去掉空白差异后是否逐字出现在原文里。空片段不算出现。
pub fn snippetIn(arena: std.mem.Allocator, snippet: []const u8, source: []const u8) !bool {
    const a = try squeeze(arena, snippet, false);
    if (a.len == 0) return false;
    const b = try squeeze(arena, source, false);
    return std.mem.indexOf(u8, b, a) != null;
}

/// 图表、数字卡的一个数值：片段必须在原文里（G2），数值必须与片段里的某个数字相符（G3）。
/// 数值的精度按它最短的十进制写法推算（12000 按千位四舍五入，11846 按个位）。
pub fn checkValue(arena: std.mem.Allocator, value: f64, kind: numbers.Kind, snippet: []const u8, source: []const u8) !Result {
    return checkNumber(arena, numbers.fromValue(value, kind), snippet, source);
}

/// 同 checkValue，但数值带着图表的单位（“万人”“亿美元”“%”“million”），先按单位换算再比较。
pub fn checkValueWithUnit(arena: std.mem.Allocator, value: f64, unit: []const u8, snippet: []const u8, source: []const u8) !Result {
    const s = numbers.unitScale(unit);
    var claim = numbers.fromValue(value, s.kind);
    claim.value *= s.factor;
    claim.precision *= s.factor;
    return checkNumber(arena, claim, snippet, source);
}

/// 一句话（配音或画面文字）里的每个数字都要在给出的原文里找到相符的；找不到的给出是哪个数字。
/// 单个汉字写的小数目（“一个”“两国”“三次”）不核对。
pub fn checkSentence(arena: std.mem.Allocator, sentence: []const u8, sources: []const Source) !Result {
    const all = try numbers.extract(arena, sentence);
    var claims: std.ArrayList(numbers.Number) = .empty;
    for (all) |n| {
        if (worthChecking(sentence, n)) try claims.append(arena, n);
    }
    if (claims.items.len == 0) return holds("句中没有需要核对的数字");

    const Found = struct { number: numbers.Number, text: []const u8 };
    var found: std.ArrayList(Found) = .empty;
    var any_text = false;
    for (sources) |s| {
        if (isAllBlank(s.text)) continue;
        any_text = true;
        for (try numbers.extract(arena, s.text)) |n| {
            try found.append(arena, .{ .number = n, .text = s.text[n.start..n.end] });
        }
    }
    if (!any_text) return unknown("没有给出原文，无法核对句中的数字");

    var ok: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    for (claims.items) |c| {
        const t = sentence[c.start..c.end];
        var hit = false;
        for (found.items) |f| {
            if (numbers.agree(c, f.number)) {
                hit = true;
                break;
            }
        }
        try (if (hit) &ok else &missing).append(arena, t);
    }
    if (missing.items.len == 0) {
        return .{ .verdict = .holds, .reason = try std.fmt.allocPrint(arena, "句中的数字都在原文里找到相符的：{s}", .{try joinQuoted(arena, ok.items)}) };
    }
    var listed: std.ArrayList([]const u8) = .empty;
    for (found.items) |f| try listed.append(arena, f.text);
    const tail = if (listed.items.len == 0)
        "原文里没有数字"
    else
        try std.fmt.allocPrint(arena, "原文里的数字：{s}", .{try joinPlain(arena, listed.items, 8)});
    return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "数字{s}在原文里找不到相符的（{s}）", .{ try joinQuoted(arena, missing.items), tail }) };
}

/// 引语：去掉引号与空白差异后是否逐字出现在原文里（中文引语）。
/// 引语不是中文、或原文里没有中文时，可能是译文，给“无法判断”。
pub fn checkQuote(arena: std.mem.Allocator, quote: []const u8, sources: []const Source) !Result {
    const q = trimPunct(try squeeze(arena, quote, true));
    if (q.len == 0) return unknown("引语为空，无法核对");
    var any_text = false;
    var any_han = false;
    for (sources) |s| {
        if (isAllBlank(s.text)) continue;
        any_text = true;
        if (hasHan(s.text)) any_han = true;
        const t = try squeeze(arena, s.text, true);
        if (std.mem.indexOf(u8, t, q) != null) {
            return .{ .verdict = .holds, .reason = try std.fmt.allocPrint(arena, "引语逐字出现在原文“{s}”里", .{s.id}) };
        }
    }
    if (!any_text) return unknown("没有给出原文，无法核对引语");
    if (!hasHan(q)) return unknown("引语不是中文，无法逐字核对");
    if (!any_han) return unknown("原文不是中文，引语可能是译文，无法逐字核对");
    const shown = try clip(arena, q, 30);
    const best = try related(arena, q, sources, 1);
    if (best.len == 0) {
        return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "引语“{s}”在原文里找不到逐字相同的话", .{shown}) };
    }
    return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "引语“{s}”在原文里找不到逐字相同的话（最接近的一段在“{s}”：{s}）", .{ shown, best[0].source, try clip(arena, best[0].text, 40) }) };
}

/// 每段原文的最大字数与合并下限：短句与后面的句子合成一段，长段在句末切开。
pub const max_passage_chars = 300;
const min_passage_chars = 60;

/// G4：按字面重合度（汉字二元组、拉丁词与数字）从原文里找出与这句话最相关的 k 段。
/// 原文按句切分，同一段落里的短句合并到约 60 字，每段不超过 300 字。
/// 得分是这句话的特征（按稀有程度加权）在该段里出现的比例，0 到 1；不相关的段不返回。
/// 同分时按原文顺序。
pub fn related(arena: std.mem.Allocator, sentence: []const u8, sources: []const Source, k: usize) ![]Passage {
    const none = try arena.alloc(Passage, 0);
    if (k == 0) return none;

    var query: FeatureSet = .empty;
    try collectFeatures(arena, sentence, &query);
    var keys: std.ArrayList(u64) = .empty;
    var kit = query.keyIterator();
    while (kit.next()) |key| try keys.append(arena, key.*);
    // 迭代顺序与散列有关；排序后结果才稳定。
    std.mem.sort(u64, keys.items, {}, std.sort.asc(u64));

    var qnums: std.ArrayList(numbers.Number) = .empty;
    for (try numbers.extract(arena, sentence)) |n| {
        if (worthChecking(sentence, n)) try qnums.append(arena, n);
    }
    const nf = keys.items.len;
    const m = nf + qnums.items.len;
    if (m == 0) return none;

    var raws: std.ArrayList(Raw) = .empty;
    for (sources, 0..) |s, i| try splitSource(arena, i, s.text, &raws);
    const np = raws.items.len;
    if (np == 0) return none;

    // present[i * m + j]：第 i 段是否含第 j 个特征
    const present = try arena.alloc(bool, np * m);
    @memset(present, false);
    const df = try arena.alloc(usize, m);
    @memset(df, 0);
    for (raws.items, 0..) |r, i| {
        const text = sources[r.src].text[r.start..r.end];
        var set: FeatureSet = .empty;
        try collectFeatures(arena, text, &set);
        for (keys.items, 0..) |key, j| {
            if (set.contains(key)) present[i * m + j] = true;
        }
        if (qnums.items.len > 0) {
            const pnums = try numbers.extract(arena, text);
            for (qnums.items, 0..) |qn, j| {
                for (pnums) |pn| {
                    if (numbers.agree(qn, pn)) {
                        present[i * m + nf + j] = true;
                        break;
                    }
                }
            }
        }
        for (0..m) |j| {
            if (present[i * m + j]) df[j] += 1;
        }
    }

    // 越稀有的特征权重越高；数字是核查的重点，权重加倍。
    const weights = try arena.alloc(f64, m);
    var total: f64 = 0;
    const pf: f64 = @floatFromInt(np);
    for (0..m) |j| {
        const d: f64 = @floatFromInt(df[j]);
        weights[j] = @log(1 + (pf + 1) / (d + 1)) * (if (j >= nf) @as(f64, 2) else 1);
        total += weights[j];
    }

    var out: std.ArrayList(Passage) = .empty;
    for (raws.items, 0..) |r, i| {
        var score: f64 = 0;
        for (0..m) |j| {
            if (present[i * m + j]) score += weights[j];
        }
        if (score <= 0) continue;
        const s = sources[r.src];
        try out.append(arena, .{ .source = s.id, .start = r.start, .end = r.end, .score = score / total, .text = s.text[r.start..r.end] });
    }
    std.mem.sort(Passage, out.items, {}, higherScore);
    return out.items[0..@min(k, out.items.len)];
}

// ───────────────────────── 内部 ─────────────────────────

fn holds(reason: []const u8) Result {
    return .{ .verdict = .holds, .reason = reason };
}

fn unknown(reason: []const u8) Result {
    return .{ .verdict = .unknown, .reason = reason };
}

fn checkNumber(arena: std.mem.Allocator, claim: numbers.Number, snippet: []const u8, source: []const u8) !Result {
    const shown = try showValue(arena, claim);
    if (isAllBlank(snippet)) return unknown(try std.fmt.allocPrint(arena, "没有给出原文片段，无法核对数字“{s}”", .{shown}));
    if (isAllBlank(source)) return unknown(try std.fmt.allocPrint(arena, "原文为空，无法核对数字“{s}”", .{shown}));
    if (!try snippetIn(arena, snippet, source)) {
        return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "原文片段不在原文里（去掉空白差异后也找不到）：“{s}”", .{try clip(arena, snippet, 40)}) };
    }
    const nums = try numbers.extract(arena, snippet);
    if (nums.len == 0) {
        return unknown(try std.fmt.allocPrint(arena, "原文片段里没有能换算的数字，无法核对数字“{s}”", .{shown}));
    }
    for (nums) |n| {
        if (numbers.agree(claim, n)) {
            return holds(try std.fmt.allocPrint(arena, "数字“{s}”与原文片段里的“{s}”相符", .{ shown, snippet[n.start..n.end] }));
        }
    }
    // 种类不同：普通数与百分数不能混用。
    for (nums) |n| {
        if (n.kind == claim.kind) continue;
        var same = n;
        same.kind = claim.kind;
        if (numbers.agree(claim, same)) {
            return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "数字“{s}”是{s}，原文片段里的“{s}”是{s}，两者不能混用", .{ shown, kindName(claim.kind), snippet[n.start..n.end], kindName(n.kind) }) };
        }
    }
    // 只差 10 的整数次幂：多半是单位写法不同（“1.2”万人与“1.2万人”），交给人看。
    for (nums) |n| {
        if (n.kind != claim.kind or n.value == 0 or claim.value == 0) continue;
        const exponent = @round(std.math.log10(@abs(claim.value / n.value)));
        if (exponent == 0 or @abs(exponent) > 12) continue;
        const factor = std.math.pow(f64, 10, exponent);
        var scaled = n;
        scaled.value *= factor;
        scaled.precision *= factor;
        if (numbers.agree(claim, scaled)) {
            const times = std.math.pow(f64, 10, @abs(exponent));
            return unknown(try std.fmt.allocPrint(arena, "数字“{s}”与原文片段里的“{s}”相差 {d} 倍，可能是单位写法不同，无法判断", .{ shown, snippet[n.start..n.end], times }));
        }
    }
    var listed: std.ArrayList([]const u8) = .empty;
    for (nums) |n| try listed.append(arena, snippet[n.start..n.end]);
    return .{ .verdict = .mismatch, .reason = try std.fmt.allocPrint(arena, "数字“{s}”在原文片段里找不到相符的（片段里的数字：{s}）", .{ shown, try joinPlain(arena, listed.items, 8) }) };
}

fn kindName(kind: numbers.Kind) []const u8 {
    return switch (kind) {
        .plain => "普通数",
        .percent => "百分数",
    };
}

fn showValue(arena: std.mem.Allocator, n: numbers.Number) ![]const u8 {
    return switch (n.kind) {
        .plain => std.fmt.allocPrint(arena, "{d}", .{n.value}),
        .percent => std.fmt.allocPrint(arena, "{d}%", .{n.value}),
    };
}

/// 单个汉字写的小数目（“一个”“两国”“十年”）太常见，不核对。
fn worthChecking(text: []const u8, n: numbers.Number) bool {
    if (n.kind != .plain) return true;
    const t = text[n.start..n.end];
    var it = utf8.iter(t);
    const c = it.next() orelse return false;
    if (it.next() != null) return true;
    return !utf8.isHan(c.cp);
}

fn isBlank(cp: u21) bool {
    return utf8.isSpace(cp) or cp == 0x0B or cp == 0x0C or cp == 0x85 or cp == 0xFEFF or
        (cp >= 0x2000 and cp <= 0x200D) or cp == 0x2028 or cp == 0x2029 or cp == 0x202F or
        cp == 0x205F or cp == 0x2060;
}

fn isAllBlank(s: []const u8) bool {
    var it = utf8.iter(s);
    while (it.next()) |c| {
        if (!isBlank(c.cp)) return false;
    }
    return true;
}

fn isQuoteMark(cp: u21) bool {
    return switch (cp) {
        '"', '\'', '“', '”', '‘', '’', '「', '」', '『', '』', '〝', '〞', '＂', '＇', '«', '»', '‹', '›', '„' => true,
        else => false,
    };
}

fn isTrimPunct(cp: u21) bool {
    return switch (cp) {
        '，', '。', '！', '？', '；', '：', '、', '…', ',', '.', '!', '?', ';', ':', '—', '-', '·', '．' => true,
        else => false,
    };
}

fn hasHan(s: []const u8) bool {
    var it = utf8.iter(s);
    while (it.next()) |c| {
        if (utf8.isHan(c.cp)) return true;
    }
    return false;
}

/// 去掉空白（drop_quotes 时连引号一起去掉）。
fn squeeze(arena: std.mem.Allocator, s: []const u8, drop_quotes: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, s.len);
    var it = utf8.iter(s);
    while (it.next()) |c| {
        if (isBlank(c.cp)) continue;
        if (drop_quotes and isQuoteMark(c.cp)) continue;
        out.appendSliceAssumeCapacity(s[c.start..c.end]);
    }
    return out.items;
}

/// 去掉首尾的标点（引语末尾的句号、开头的冒号之类）。
fn trimPunct(s: []const u8) []const u8 {
    var start: usize = 0;
    var it = utf8.iter(s);
    while (it.next()) |c| {
        if (!isTrimPunct(c.cp)) break;
        start = c.end;
    }
    var end = s.len;
    while (end > start) {
        var b = end - 1;
        while (b > start and (s[b] & 0xC0) == 0x80) b -= 1;
        var one = utf8.iter(s[b..end]);
        const c = one.next() orelse break;
        if (!isTrimPunct(c.cp)) break;
        end = b;
    }
    return s[start..end];
}

/// 截取前 max 个字，过长时加省略号；空白压成一个空格。
fn clip(arena: std.mem.Allocator, s: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = utf8.iter(std.mem.trim(u8, s, " \t\r\n"));
    var n: usize = 0;
    var blank = false;
    while (it.next()) |c| {
        if (isBlank(c.cp)) {
            blank = true;
            continue;
        }
        if (n == max) {
            try out.appendSlice(arena, "…");
            break;
        }
        if (blank and out.items.len > 0) try out.append(arena, ' ');
        blank = false;
        try out.appendSlice(arena, it.s[c.start..c.end]);
        n += 1;
    }
    return out.items;
}

/// “甲”“乙”
fn joinQuoted(arena: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items) |t| {
        try out.appendSlice(arena, "“");
        try out.appendSlice(arena, t);
        try out.appendSlice(arena, "”");
    }
    return out.items;
}

/// 甲、乙、丙（去重；超过 max 个时写“等 N 个”）
fn joinPlain(arena: std.mem.Allocator, items: []const []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var shown: std.ArrayList([]const u8) = .empty;
    var distinct: usize = 0;
    outer: for (items) |t| {
        for (shown.items) |s| {
            if (std.mem.eql(u8, s, t)) continue :outer;
        }
        distinct += 1;
        if (shown.items.len == max) continue;
        try shown.append(arena, t);
    }
    for (shown.items, 0..) |t, i| {
        if (i > 0) try out.appendSlice(arena, "、");
        try out.appendSlice(arena, t);
    }
    if (distinct > shown.items.len) {
        try out.print(arena, "等 {d} 个", .{distinct});
    }
    return out.items;
}

// ───── 相关段落 ─────

const Raw = struct { src: usize, start: usize, end: usize };

fn isSentenceEnd(cp: u21) bool {
    return switch (cp) {
        '。', '！', '？', '!', '?', '；', ';', '…' => true,
        else => false,
    };
}

fn isClosing(cp: u21) bool {
    return switch (cp) {
        '”', '’', '」', '』', '）', ')', '"', '\'', '】', '》' => true,
        else => false,
    };
}

/// 按句切分原文：换行处必断；句末处若这一段已有 min_passage_chars 字就断；满 max_passage_chars 字硬断。
fn splitSource(arena: std.mem.Allocator, src: usize, text: []const u8, out: *std.ArrayList(Raw)) !void {
    var it = utf8.iter(text);
    var start: ?usize = null;
    var chars: usize = 0;
    var last_end: usize = 0;
    while (it.next()) |c| {
        if (c.cp == '\n' or c.cp == '\r' or c.cp == 0x2029) {
            if (start) |s| try out.append(arena, .{ .src = src, .start = s, .end = last_end });
            start = null;
            chars = 0;
            continue;
        }
        if (isBlank(c.cp)) {
            if (start != null) chars += 1;
            continue;
        }
        if (start == null) start = c.start;
        chars += 1;
        last_end = c.end;
        var sentence_end = isSentenceEnd(c.cp);
        if (c.cp == '.') {
            var peek = it;
            if (peek.next()) |nx| {
                sentence_end = isBlank(nx.cp);
            } else sentence_end = true;
        }
        if (sentence_end) {
            // 句末的引号、括号跟着这一句
            while (true) {
                var peek = it;
                const nx = peek.next() orelse break;
                if (!isClosing(nx.cp) and !isSentenceEnd(nx.cp)) break;
                it = peek;
                chars += 1;
                last_end = nx.end;
            }
        }
        if ((sentence_end and chars >= min_passage_chars) or chars >= max_passage_chars) {
            try out.append(arena, .{ .src = src, .start = start.?, .end = last_end });
            start = null;
            chars = 0;
        }
    }
    if (start) |s| try out.append(arena, .{ .src = src, .start = s, .end = last_end });
}

const FeatureSet = std.AutoHashMapUnmanaged(u64, void);

fn isCjk(cp: u21) bool {
    return utf8.isHan(cp) or (cp >= 0x3040 and cp <= 0x30FF) or (cp >= 0xAC00 and cp <= 0xD7A3);
}

fn bigramKey(a: u21, b: u21) u64 {
    return (@as(u64, 1) << 63) | (@as(u64, a) << 21) | @as(u64, b);
}

fn unigramKey(a: u21) u64 {
    return (@as(u64, 1) << 62) | @as(u64, a);
}

fn wordKey(w: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7a68656e, w) & ~(@as(u64, 3) << 62);
}

/// 特征：相邻两个汉字（或假名、韩文）组成的二元组；孤立的单个汉字；两个字母以上的拉丁词（不分大小写）。
/// 纯数字不算词，数字另按换算后的数值比较。
fn collectFeatures(arena: std.mem.Allocator, text: []const u8, set: *FeatureSet) !void {
    var it = utf8.iter(text);
    var prev: ?u21 = null;
    var run: usize = 0;
    var word: [64]u8 = undefined;
    var wlen: usize = 0;
    var alpha = false;
    while (true) {
        const item = it.next();
        const cp: u21 = if (item) |c| c.cp else 0;
        if (item != null and cp < 0x80 and std.ascii.isAlphanumeric(@intCast(cp))) {
            const b: u8 = @intCast(cp);
            if (wlen < word.len) {
                word[wlen] = std.ascii.toLower(b);
                wlen += 1;
            }
            if (std.ascii.isAlphabetic(b)) alpha = true;
        } else {
            if (wlen >= 2 and alpha) try set.put(arena, wordKey(word[0..wlen]), {});
            wlen = 0;
            alpha = false;
        }
        if (item != null and isCjk(cp)) {
            if (prev) |p| try set.put(arena, bigramKey(p, cp), {});
            prev = cp;
            run += 1;
        } else {
            if (run == 1) try set.put(arena, unigramKey(prev.?), {});
            prev = null;
            run = 0;
        }
        if (item == null) break;
    }
}

fn higherScore(_: void, a: Passage, b: Passage) bool {
    return a.score > b.score;
}

// ───────────────────────── 测试 ─────────────────────────

const testing = std.testing;

const TestArena = struct {
    state: std.heap.ArenaAllocator,
    fn init() TestArena {
        return .{ .state = std.heap.ArenaAllocator.init(testing.allocator) };
    }
    fn deinit(self: *TestArena) void {
        self.state.deinit();
    }
    fn get(self: *TestArena) std.mem.Allocator {
        return self.state.allocator();
    }
};

const news =
    \\日本经济新闻报道，2023年访日外国游客达到2507万人次，比上年增长约6.4倍。
    \\东京都内的酒店入住率为80.1%，创下新高。观光厅长官表示：“我们将继续推进地方观光。”
    \\
    \\另据统计，旅游消费总额为5.3兆日元，其中住宿费占三成以上。
;

test "snippetIn：空白差异不算" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    try testing.expect(try snippetIn(a, "访日外国游客 达到\n2507万人次", news));
    try testing.expect(try snippetIn(a, "酒店入住率为　80.1%", news));
    try testing.expect(try snippetIn(a, "增长约6.4倍。\n东京都内", news));
    try testing.expect(!try snippetIn(a, "访日外国游客达到2508万人次", news));
    try testing.expect(!try snippetIn(a, "", news));
    try testing.expect(!try snippetIn(a, "  \n ", news));
}

test "checkValue：成立" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    var r = try checkValue(a, 2507e4, .plain, "访日外国游客达到2507万人次", news);
    try testing.expectEqual(Verdict.holds, r.verdict);
    r = try checkValue(a, 80.1, .percent, "酒店入住率为80.1%", news);
    try testing.expectEqual(Verdict.holds, r.verdict);
    try testing.expectEqualStrings("数字“80.1%”与原文片段里的“80.1%”相符", r.reason);
    // 图表上写成 2500 万（按百万位四舍五入）也算相符
    r = try checkValue(a, 2.5e7, .plain, "访日外国游客达到2507万人次", news);
    try testing.expectEqual(Verdict.holds, r.verdict);
}

test "checkValue：四舍五入的界限" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const src = "该市共有约1.2万家企业，其中11,846家为中小企业。";
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 11846, .plain, "约1.2万家企业", src)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 12000, .plain, "11,846家", src)).verdict);
    try testing.expectEqual(Verdict.mismatch, (try checkValue(a, 13000, .plain, "约1.2万家企业", src)).verdict);
    try testing.expectEqual(Verdict.mismatch, (try checkValue(a, 11900, .plain, "11,846家", src)).verdict);
}

test "checkValue：不符的原因写明片段里的数字" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const src = "去年共接待12,846人，同比增长3.5%。";
    const r = try checkValue(a, 14000, .plain, "共接待12,846人，同比增长3.5%", src);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expectEqualStrings("数字“14000”在原文片段里找不到相符的（片段里的数字：12,846、3.5%）", r.reason);
}

test "checkValue：片段不在原文里" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const r = try checkValue(a, 2507e4, .plain, "访日外国游客达到2600万人次", news);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expect(std.mem.startsWith(u8, r.reason, "原文片段不在原文里"));
}

test "checkValue：无法判断的情况" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    try testing.expectEqual(Verdict.unknown, (try checkValue(a, 5, .plain, "创下新高", news)).verdict);
    try testing.expectEqual(Verdict.unknown, (try checkValue(a, 5, .plain, "", news)).verdict);
    try testing.expectEqual(Verdict.unknown, (try checkValue(a, 5, .plain, "创下新高", "  ")).verdict);
    // 只差一个“万”：多半是单位写法不同
    const r = try checkValue(a, 2507, .plain, "访日外国游客达到2507万人次", news);
    try testing.expectEqual(Verdict.unknown, r.verdict);
    try testing.expect(std.mem.indexOf(u8, r.reason, "相差 10000 倍") != null);
}

test "checkValue：百分数与普通数不混" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const r = try checkValue(a, 80.1, .plain, "酒店入住率为80.1%", news);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expect(std.mem.indexOf(u8, r.reason, "百分数") != null);
    try testing.expectEqual(Verdict.mismatch, (try checkValue(a, 6.4, .percent, "增长约6.4倍", news)).verdict);
}

test "checkValueWithUnit：按单位换算" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    try testing.expectEqual(Verdict.holds, (try checkValueWithUnit(a, 2507, "万人次", "访日外国游客达到2507万人次", news)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkValueWithUnit(a, 5.3, "兆日元", "旅游消费总额为5.3兆日元", news)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkValueWithUnit(a, 80.1, "%", "酒店入住率为80.1%", news)).verdict);
    try testing.expectEqual(Verdict.mismatch, (try checkValueWithUnit(a, 5.5, "兆日元", "旅游消费总额为5.3兆日元", news)).verdict);
}

test "checkValue：韩日写法" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const ko = "올해 예산은 1조 2000억 원으로 늘었다.";
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 1.2e12, .plain, "1조 2000억 원", ko)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 1.2e12, .plain, "1조  2000억  원", ko)).verdict);
    const ja = "内閣支持率は三割を下回り、28%となった。";
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 30, .percent, "三割を下回り", ja)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkValue(a, 28, .percent, "28%となった", ja)).verdict);
}

test "checkSentence：数字都找得到" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{.{ .id = "nikkei", .text = news }};
    const r = try checkSentence(a, "去年访日游客约2500万人次，酒店入住率超过八成，达80.1%。", &sources);
    try testing.expectEqual(Verdict.holds, r.verdict);
    try testing.expectEqualStrings("句中的数字都在原文里找到相符的：“2500万”“80.1%”", r.reason);
}

test "checkSentence：找不到的数字写明" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{.{ .id = "a", .text = "去年共接待11,846人，同比增长3.5%。" }};
    const r = try checkSentence(a, "去年接待游客1.3万人，增长3.5%。", &sources);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expectEqualStrings("数字“1.3万”在原文里找不到相符的（原文里的数字：11,846、3.5%）", r.reason);
    const ok = try checkSentence(a, "去年接待游客约1.3万人。", &[_]Source{.{ .id = "b", .text = "共接待12,846人" }});
    try testing.expectEqual(Verdict.holds, ok.verdict);
}

test "checkSentence：多份原文、没有数字、没有原文" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{
        .{ .id = "a", .text = "东京的人口约1400万。" },
        .{ .id = "b", .text = "大阪的人口约270万。" },
    };
    try testing.expectEqual(Verdict.holds, (try checkSentence(a, "东京1400万人，大阪270万人。", &sources)).verdict);
    // 单个汉字写的小数目不核对
    try testing.expectEqual(Verdict.holds, (try checkSentence(a, "这两座城市各有一个机场。", &sources)).verdict);
    try testing.expectEqualStrings("句中没有需要核对的数字", (try checkSentence(a, "这两座城市各有一个机场。", &sources)).reason);
    try testing.expectEqual(Verdict.unknown, (try checkSentence(a, "东京1400万人。", &[_]Source{})).verdict);
    try testing.expectEqual(Verdict.unknown, (try checkSentence(a, "东京1400万人。", &[_]Source{.{ .id = "c", .text = " \n" }})).verdict);
    const r = try checkSentence(a, "东京1500万人，大阪280万人。", &sources);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expect(std.mem.startsWith(u8, r.reason, "数字“1500万”“280万”在原文里找不到相符的"));
}

test "checkSentence：百分数与普通数不混，序数不核对" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{.{ .id = "a", .text = "失业率为3.5，较上月持平。" }};
    try testing.expectEqual(Verdict.mismatch, (try checkSentence(a, "失业率为3.5%。", &sources)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkSentence(a, "这是第3次会谈。", &sources)).verdict);
}

test "checkQuote：引号与空白差异不算" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{ .{ .id = "x", .text = "无关的文字。" }, .{ .id = "nikkei", .text = news } };
    var r = try checkQuote(a, "“我们将继续推进地方观光。”", &sources);
    try testing.expectEqual(Verdict.holds, r.verdict);
    try testing.expectEqualStrings("引语逐字出现在原文“nikkei”里", r.reason);
    r = try checkQuote(a, "「我们将继续 推进地方观光」", &sources);
    try testing.expectEqual(Verdict.holds, r.verdict);
}

test "checkQuote：不符与无法判断" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{.{ .id = "nikkei", .text = news }};
    const r = try checkQuote(a, "“我们将大力推进地方观光。”", &sources);
    try testing.expectEqual(Verdict.mismatch, r.verdict);
    try testing.expect(std.mem.indexOf(u8, r.reason, "最接近的一段在“nikkei”") != null);
    try testing.expectEqual(Verdict.unknown, (try checkQuote(a, "\"We will keep going.\"", &sources)).verdict);
    const en = [_]Source{.{ .id = "bbc", .text = "The minister said: \"We will keep going.\"" }};
    try testing.expectEqual(Verdict.unknown, (try checkQuote(a, "“我们会坚持下去。”", &en)).verdict);
    try testing.expectEqual(Verdict.holds, (try checkQuote(a, "We will  keep going.", &en)).verdict);
    try testing.expectEqual(Verdict.unknown, (try checkQuote(a, "“”", &sources)).verdict);
    try testing.expectEqual(Verdict.unknown, (try checkQuote(a, "我们会坚持", &[_]Source{})).verdict);
}

test "related：按重合度排序" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{
        .{ .id = "a", .text = "今天天气晴朗，适合出门散步。公园里有很多人在放风筝，孩子们玩得很开心。" },
        .{ .id = "b", .text = news },
    };
    const ps = try related(a, "访日外国游客增长到2500万人次", &sources, 3);
    try testing.expect(ps.len >= 1);
    try testing.expectEqualStrings("b", ps[0].source);
    try testing.expect(std.mem.indexOf(u8, ps[0].text, "2507万人次") != null);
    try testing.expectEqualStrings(ps[0].text, news[ps[0].start..ps[0].end]);
    for (ps[1..]) |p| try testing.expect(p.score <= ps[0].score);
    for (ps) |p| try testing.expect(!std.mem.eql(u8, p.source, "a"));

    const ps2 = try related(a, "东京酒店的入住率", &sources, 1);
    try testing.expectEqual(@as(usize, 1), ps2.len);
    try testing.expect(std.mem.indexOf(u8, ps2[0].text, "入住率") != null);
}

test "related：数字按换算后的数值算重合" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{
        .{ .id = "a", .text = "消费总额增长明显。" },
        .{ .id = "b", .text = "总额为53,000亿日元。" },
    };
    const ps = try related(a, "总额5.3兆日元", &sources, 2);
    try testing.expectEqual(@as(usize, 2), ps.len);
    try testing.expectEqualStrings("b", ps[0].source);
    try testing.expect(ps[0].score > ps[1].score);
}

test "related：切分与上限" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    var long: std.ArrayList(u8) = .empty;
    for (0..200) |_| try long.appendSlice(a, "经济增长");
    const sources = [_]Source{.{ .id = "long", .text = long.items }};
    const ps = try related(a, "经济增长", &sources, 10);
    try testing.expect(ps.len >= 3);
    for (ps) |p| try testing.expect(utf8.count(p.text) <= max_passage_chars);
    // k 为 0、句子没有特征、原文为空
    try testing.expectEqual(@as(usize, 0), (try related(a, "经济增长", &sources, 0)).len);
    try testing.expectEqual(@as(usize, 0), (try related(a, "，。", &sources, 3)).len);
    try testing.expectEqual(@as(usize, 0), (try related(a, "经济增长", &[_]Source{}, 3)).len);
}

test "related：同分按原文顺序" {
    var ta = TestArena.init();
    defer ta.deinit();
    const a = ta.get();
    const sources = [_]Source{
        .{ .id = "first", .text = "物价上涨。" },
        .{ .id = "second", .text = "物价上涨。" },
    };
    const ps = try related(a, "物价上涨", &sources, 2);
    try testing.expectEqual(@as(usize, 2), ps.len);
    try testing.expectEqualStrings("first", ps[0].source);
    try testing.expectEqualStrings("second", ps[1].source);
}

test "trimPunct 与 clip" {
    try testing.expectEqualStrings("我们会努力", trimPunct("：我们会努力。"));
    try testing.expectEqualStrings("", trimPunct("。。"));
    var ta = TestArena.init();
    defer ta.deinit();
    try testing.expectEqualStrings("一二三…", try clip(ta.get(), "一二三四五", 3));
    try testing.expectEqualStrings("a b", try clip(ta.get(), " a \n b ", 10));
}
