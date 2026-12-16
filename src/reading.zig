//! 读法处理（需求 S14）与播音稿机械检查 check_speech（需求 K2）。
//!
//! 由显示文字（字幕用，数字写阿拉伯数字）生成配音文字：套读法词典、数字读法、处理读不出来的符号；
//! 同时给出原文与配音文字的逐段对应关系（字幕与逐字时间戳要用）。全部是纯函数，内存都从调用方给的
//! arena 分配，不单独释放。
//!
//! 读法规则（新闻播报口径）：
//!
//! - 词典：每个位置先查词典，长词优先；拉丁字母或数字开头、结尾的词条要求词边界（“AI”不匹配“MAIN”）。
//!   词条的读法包含原文时（如“WTO”读作“世贸组织WTO”），原文里已经写成读法的地方原样保留。
//! - 整数按数值读：1200 一千二百，1005 一千零五，10 十，120000 十二万，100000000 一亿；千分位逗号照读；
//!   开头的“一十”读“十”；首位的 2 在千位、或整段为 2 的万、亿读“两”（2000 两千，2万 两万）。
//! - 小数：整数部分按数值，小数部分逐位（3.14 三点一四）；“12.3万”“1.2万亿”后面的汉字照抄。
//! - 年份：1000～2999 的四位数紧跟“年”时逐位读（2026年 二零二六年），以下按数值读：
//!   前面是“近、约、过去、长达、历时、距今”等表示时长的词；“年”后面是“来、之久、历史、多、余、以上”；
//!   “年前、年后、左右”在 1900～2100 之外。“公元”后面一律按年份。三位以下的数加“年”按数值（200年）。
//! - 日期：2026-12-16、2026/12/16、2026.12.16 读作“二零二六年十二月十六日”；“12月16日”自然读出。
//! - 时间与比分：“时:分”在小时不超过 24、分钟两位且不超过 59 时读时间（10:30 十点三十分，10:00 十点）；
//!   所在句子里有“比分、击败、战胜、比赛”等比赛用语，或者不像时间（3:2、1:50000），读“比”。
//! - 百分数：15% 百分之十五，-2% 负百分之二，100% 百分之百；‰ 千分之。
//! - “两”：整数 2 后面是量词（个、人、名、艘、倍、万……）或单位、币种时读“两”；
//!   “2月、2日、2号、2年级”与“第2”读“二”。
//! - 范围：数字之间的 -、–、—、～、~、至、到 读“至”（“到”照读）；后一个数带 % 时前一个也读百分之；
//!   两个四位数后面是“年”或像赛季（2025-2026赛季）时都按年份读。
//! - 分数：1/3 三分之一。
//! - 单位与币种：℃ 摄氏度、km 公里、kg 公斤等；负温度读“零下”；$100 一百美元，€ 欧元，£ 英镑，
//!   HK$ 港元；¥/￥ 句中有“日元、日本”读日元，有“人民币”读元，否则符号原样保留并在检查里提醒。
//! - 长串数字：超过 8 位、没有单位、不是整万整亿的，以及 0 开头的编号，逐位读；电话“010-12345678”逐位读。
//! - 拉丁字母后的数字（型号、编号）：两位以内按数值（G20 G二十），三位以上逐位（MH370 MH三七零）。
//! - 符号：括号去掉、保留内容、两边加逗号；书名号、引号、间隔号删掉；破折号换逗号；
//!   斜杠、波浪号等不在数字格式里的符号删掉，并在检查里列为问题。

const std = @import("std");
const utf8 = @import("utf8.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const mem = std.mem;

pub const Entry = struct {
    /// 原文写法
    text: []const u8,
    /// 读法（同音字替换，或模型支持时的标注）
    speech: []const u8,
    /// 为真时：出现就在检查里提醒（多音字等需要留意的词）
    check: bool = false,
};

/// 一段对应关系：原文 [text_start, text_end) 读作配音文字 [speech_start, speech_end)（字节区间）。
/// 全部段按顺序首尾相接，覆盖整个原文与整个配音文字；没改动的地方也是段（合并成长段）。
pub const Segment = struct { text_start: usize, text_end: usize, speech_start: usize, speech_end: usize };

pub const Speech = struct { text: []const u8, segments: []const Segment };

pub const Report = struct {
    /// 按 chars_per_second 估计的秒数
    seconds: f64,
    /// 估计用的字数（配音文字的汉字数，拉丁字母按 utf8.spokenLen 的办法）
    chars: f64,
    /// 生成的配音文字
    speech: []const u8,
    /// 必须改的
    problems: []const []const u8,
    /// 提醒
    warnings: []const []const u8,
};

/// 由显示文字生成配音文字。
pub fn toSpeech(arena: Allocator, text: []const u8, lexicon: []const Entry) !Speech {
    const r = try convert(arena, text, lexicon);
    return r.speech;
}

/// 读法处理的完整结果：配音文字、每段是否原样、处理中记下的情况（给检查用）。
pub const Conversion = struct {
    speech: Speech,
    /// 与 speech.segments 一一对应：为真表示这一段原样照抄。
    identity: []const bool,
    notes: []const Note,
    numbers: []const NumberToken,
};

pub const NoteKind = enum {
    /// 括号
    bracket,
    /// 读不出来的符号
    symbol,
    /// 词典里没有的拉丁字母词
    latin,
    /// 词典里标为需要留意的词
    check_word,
    /// 无法判断币种的 ¥
    yen,
    /// 按逐位读的长串数字
    spelled,
    /// 按年份读、但可能是时长
    year_guess,
};

pub const Note = struct { pos: usize, kind: NoteKind, word: []const u8, extra: []const u8 = "" };

/// 一个“数字”，用来数一句里有几个数字：范围、分数、比分各算一个；日期、钟点、序数（第2）、
/// 型号编号里的数字不算。
pub const NumberToken = struct { pos: usize };

/// 读法处理，并给出检查要用的记录。
pub fn convert(arena: Allocator, text: []const u8, lexicon: []const Entry) !Conversion {
    var c: Conv = .{ .a = arena, .t = text, .lexicon = lexicon };
    try c.run();
    // 原文里的“〇”（如“二〇二四年”）也换成“零”：模型的注音认不得“〇”。两者 UTF-8 都是 3 个字节，段落位置不变。
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, c.out.items, i, "〇")) |k| {
        @memcpy(c.out.items[k .. k + 3], "零");
        i = k + 3;
    }
    return .{
        .speech = .{ .text = c.out.items, .segments = c.segs.items },
        .identity = c.ident.items,
        .notes = c.notes.items,
        .numbers = c.nums.items,
    };
}

// ───────────────────────────── 字符小工具 ─────────────────────────────

fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}

fn isAsciiAlpha(cp: u21) bool {
    return cp < 0x80 and std.ascii.isAlphabetic(@intCast(cp));
}

fn isAsciiAlnum(cp: u21) bool {
    return cp < 0x80 and std.ascii.isAlphanumeric(@intCast(cp));
}

fn cpAt(t: []const u8, i: usize) utf8.Iter.Item {
    var it: utf8.Iter = .{ .s = t, .i = i };
    return it.next().?;
}

fn cpBefore(t: []const u8, i: usize) ?utf8.Iter.Item {
    if (i == 0) return null;
    var s = i - 1;
    while (s > 0 and (t[s] & 0xC0) == 0x80 and i - s < 4) s -= 1;
    var it: utf8.Iter = .{ .s = t[0..i], .i = s };
    return it.next();
}

fn digitRun(t: []const u8, i: usize) usize {
    var j = i;
    while (j < t.len and isDigit(t[j])) j += 1;
    return j;
}

fn parseU64(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 18) return null;
    return std.fmt.parseInt(u64, s, 10) catch null;
}

fn startsWithAny(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (mem.startsWith(u8, s, w)) return true;
    return false;
}

fn endsWithAny(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (mem.endsWith(u8, s, w)) return true;
    return false;
}

fn containsAny(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (mem.find(u8, s, w) != null) return true;
    return false;
}

/// 句末：分句用。
fn isTerminator(cp: u21) bool {
    return switch (cp) {
        '。', '！', '？', '；', '!', '?', ';', '\n' => true,
        else => false,
    };
}

/// 停顿：长句检查与“加不加逗号”用。
fn isPause(cp: u21) bool {
    return switch (cp) {
        '，', '。', '；', '：', '！', '？', '、', ',', ';', ':', '!', '?', '.', '…', '\n', '\r' => true,
        else => false,
    };
}

fn isOpenBracket(cp: u21) bool {
    return switch (cp) {
        '（', '(', '【', '[', '〔', '［', '{', '｛', '〖' => true,
        else => false,
    };
}

fn isCloseBracket(cp: u21) bool {
    return switch (cp) {
        '）', ')', '】', ']', '〕', '］', '}', '｝', '〗' => true,
        else => false,
    };
}

fn isClosingMark(cp: u21) bool {
    return isCloseBracket(cp) or switch (cp) {
        '”', '’', '」', '』', '》', '〉', '"', '\'' => true,
        else => false,
    };
}

/// 直接删掉、不算问题的符号：引号、书名号、间隔号。
fn isSilentMark(cp: u21) bool {
    return switch (cp) {
        '“', '”', '‘', '’', '"', '\'', '「', '」', '『', '』', '《', '》', '〈', '〉', '·', '・', '•', '‧' => true,
        else => false,
    };
}

/// 读不出来的符号：删掉，并在检查里列为问题。
fn isUnreadable(cp: u21) bool {
    return switch (cp) {
        '/', '／', '\\', '～', '~', '〜', '|', '｜', '*', '＊', '#', '＃', '@', '＠', '^', '_', '=', '＝', '<', '>', '＜', '＞', '&', '＆', '§', '※', '★', '☆', '●', '○', '■', '□', '▲', '△', '◆', '◇', '→', '←', '↑', '↓', '%', '％', '‰', '°', '℃', '℉', '$', '€', '£', '¥', '￥', '+', '＋' => true,
        else => false,
    };
}

/// 当前位置所在句子（按句末标点切）。
fn sentenceAround(t: []const u8, i: usize) []const u8 {
    var s = i;
    while (cpBefore(t, s)) |p| {
        if (isTerminator(p.cp)) break;
        s = p.start;
    }
    var e = i;
    while (e < t.len) {
        const n = cpAt(t, e);
        if (isTerminator(n.cp)) break;
        e = n.end;
    }
    return t[s..e];
}

// ───────────────────────────── 词表 ─────────────────────────────

/// 把空格分隔的词表在编译期拆成切片。
fn splitWords(comptime s: []const u8) []const []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var list: []const []const u8 = &.{};
        var it = mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |w| list = list ++ [_][]const u8{w};
        return list;
    }
}

/// 2 后面是这些词时读“两”。
const measure_words = splitWords(
    "个 人 名 位 艘 架 辆 倍 次 项 家 所 条 件 种 天 年 周 岁 只 " ++
        "头 匹 台 部 本 张 份 批 起 例 座 栋 层 场 轮 届 枚 颗 篇 句 " ++
        "点 小时 分钟 秒 分 公里 千米 米 吨 斤 公斤 千克 克 万 千 亿 百 成 股 支 " ++
        "队 国 方 党 省 市 县 区 趟 遍 口 户 间 片 块 根 双 对 套 组 " ++
        "发 门 码 角 元 美元 欧元 英镑 日元 港元 亩 公顷 平方 立方 升 毫升 款 封 笔 首 " ++
        "幅 处 道 段 节 盘 局 球 杯 瓶 包 箱 袋 粒 列 班 圈 步 声 下 " ++
        "回 番 宗 桩 员 度 会 院 岸 极 边 侧 端 地 者 摄氏度 架次 人次 辆次",
);

/// 量词表里词的前缀、但 2 要读“二”的写法。
const not_measure_words = [_][]const u8{ "年级", "分之", "等奖", "点儿" };

/// 后面跟这些字时，0 开头的数去掉前导零按数值读（01月、08时）。
const date_units = [_][]const u8{ "月", "日", "号", "时", "点", "分", "秒" };

/// 有币种时一并吞下的倍数字。
const multipliers = [_][]const u8{ "万亿", "千万", "百万", "十万", "万", "亿", "千", "百" };

/// 前面是这些词时，“XXXX年”是时长。
const duration_before = splitWords(
    "近 约 过去 长达 历时 持续 超过 逾 多达 经过 历经 用了 花了 将近 距今 至少 不到 不足 足足 整整 " ++
        "数",
);

/// “XXXX年”后面是这些词时是时长。
const duration_after = [_][]const u8{ "来", "之久", "历史", "的历史", "多", "余", "以上", "以下" };

/// 句子里有这些词时，“3:2”读比分。
const sports_words = splitWords(
    "比分 击败 战胜 战平 打平 逆转 负于 不敌 力克 大胜 险胜 取胜 获胜 胜出 比赛 决赛 联赛 对阵 淘汰 小组赛 " ++
        "进球 主场 客场 表决 投票 比数 击溃 憾负 惜败 完胜 横扫",
);

const Unit = struct { key: []const u8, reading: []const u8, temp: bool = false };

const units = [_]Unit{
    .{ .key = "km/h", .reading = "公里每小时" },
    .{ .key = "m/s", .reading = "米每秒" },
    .{ .key = "km²", .reading = "平方公里" },
    .{ .key = "km2", .reading = "平方公里" },
    .{ .key = "m²", .reading = "平方米" },
    .{ .key = "m2", .reading = "平方米" },
    .{ .key = "m³", .reading = "立方米" },
    .{ .key = "m3", .reading = "立方米" },
    .{ .key = "°C", .reading = "摄氏度", .temp = true },
    .{ .key = "℃", .reading = "摄氏度", .temp = true },
    .{ .key = "°F", .reading = "华氏度", .temp = true },
    .{ .key = "℉", .reading = "华氏度", .temp = true },
    .{ .key = "°", .reading = "度", .temp = true },
    .{ .key = "kWh", .reading = "千瓦时" },
    .{ .key = "kW", .reading = "千瓦" },
    .{ .key = "MW", .reading = "兆瓦" },
    .{ .key = "GW", .reading = "吉瓦" },
    .{ .key = "km", .reading = "公里" },
    .{ .key = "kg", .reading = "公斤" },
    .{ .key = "cm", .reading = "厘米" },
    .{ .key = "mm", .reading = "毫米" },
    .{ .key = "mg", .reading = "毫克" },
    .{ .key = "mL", .reading = "毫升" },
    .{ .key = "ml", .reading = "毫升" },
    .{ .key = "nm", .reading = "纳米" },
    .{ .key = "ha", .reading = "公顷" },
    .{ .key = "Hz", .reading = "赫兹" },
    .{ .key = "GHz", .reading = "吉赫" },
    .{ .key = "MHz", .reading = "兆赫" },
    .{ .key = "mph", .reading = "英里每小时" },
    .{ .key = "m", .reading = "米" },
    .{ .key = "g", .reading = "克" },
    .{ .key = "t", .reading = "吨" },
    .{ .key = "L", .reading = "升" },
    .{ .key = "㎡", .reading = "平方米" },
    .{ .key = "㎞", .reading = "公里" },
    .{ .key = "㎏", .reading = "公斤" },
    .{ .key = "㎜", .reading = "毫米" },
    .{ .key = "㎝", .reading = "厘米" },
};

const Currency = struct { key: []const u8, word: []const u8, yen: bool = false };

const currencies = [_]Currency{
    .{ .key = "US$", .word = "美元" },
    .{ .key = "HK$", .word = "港元" },
    .{ .key = "$", .word = "美元" },
    .{ .key = "€", .word = "欧元" },
    .{ .key = "£", .word = "英镑" },
    .{ .key = "¥", .word = "", .yen = true },
    .{ .key = "￥", .word = "", .yen = true },
};

// ───────────────────────────── 数字读法 ─────────────────────────────

const digit_names = [_][]const u8{ "零", "一", "二", "三", "四", "五", "六", "七", "八", "九" };
// 年份里的零也写“零”：配音文字只给模型读，模型的注音认不得“〇”（会丢掉这个音）。
const year_digit_names = digit_names;
const small_units = [_][]const u8{ "", "十", "百", "千" };

/// 逐位读（年份、编号）。
pub fn readDigits(a: Allocator, w: *ArrayList(u8), digits: []const u8, year: bool) !void {
    const names = if (year) &year_digit_names else &digit_names;
    for (digits) |ch| {
        if (isDigit(ch)) try w.appendSlice(a, names[ch - '0']);
    }
}

/// 按数值读一串数字（不含逗号）。`liang_lead` 为真时，首位的 2 在千位、或整段为 2 的万、亿读“两”。
/// 超过 16 位时逐位读。
pub fn readValue(a: Allocator, w: *ArrayList(u8), digits_in: []const u8, liang_lead: bool) !void {
    var digits = digits_in;
    while (digits.len > 1 and digits[0] == '0') digits = digits[1..];
    if (digits.len > 16) return readDigits(a, w, digits, false);
    if (digits.len == 0 or (digits.len == 1 and digits[0] == '0')) {
        try w.appendSlice(a, "零");
        return;
    }
    const n = digits.len;
    var emitted = false;
    var pending_zero = false;
    var sec_nonzero = false;
    var high_nonzero = false;
    for (digits, 0..) |ch, idx| {
        const d = ch - '0';
        const pos = n - 1 - idx;
        const sp = pos % 4;
        const sec = pos / 4;
        if (d == 0) {
            if (emitted) pending_zero = true;
        } else {
            if (pending_zero) {
                try w.appendSlice(a, "零");
                pending_zero = false;
            }
            if (d == 1 and sp == 1 and !emitted) {
                // 开头的“一十”读“十”。
            } else if (d == 2 and !emitted and liang_lead and (sp == 3 or (sp == 0 and sec > 0))) {
                try w.appendSlice(a, "两");
            } else {
                try w.appendSlice(a, digit_names[d]);
            }
            try w.appendSlice(a, small_units[sp]);
            emitted = true;
            sec_nonzero = true;
        }
        if (sp == 0 and sec > 0) {
            switch (sec) {
                1 => if (sec_nonzero) try w.appendSlice(a, "万"),
                2 => if (sec_nonzero or high_nonzero) try w.appendSlice(a, "亿"),
                else => if (sec_nonzero) {
                    try w.appendSlice(a, "万");
                    high_nonzero = true;
                },
            }
            // 段内有数字时，段尾的零不读（十万一千）；整段为零时留到下一段读一个“零”。
            if (sec_nonzero) pending_zero = false;
            sec_nonzero = false;
        }
    }
}

/// 一个阿拉伯数字：整数部分（去掉千分位逗号）与小数部分。
const Num = struct {
    start: usize,
    end: usize,
    int: []const u8,
    frac: []const u8 = "",
    commas: bool = false,

    fn isTwo(n: Num) bool {
        return n.frac.len == 0 and !n.commas and mem.eql(u8, n.int, "2");
    }
};

fn commaGroupAt(t: []const u8, j: usize) bool {
    if (j + 3 >= t.len or t[j] != ',') return false;
    if (!(isDigit(t[j + 1]) and isDigit(t[j + 2]) and isDigit(t[j + 3]))) return false;
    return j + 4 >= t.len or !isDigit(t[j + 4]);
}

fn parseNum(a: Allocator, t: []const u8, i: usize) !Num {
    var j = digitRun(t, i);
    var n: Num = .{ .start = i, .end = j, .int = t[i..j] };
    if (j - i <= 3 and commaGroupAt(t, j)) {
        var buf: ArrayList(u8) = .empty;
        try buf.appendSlice(a, t[i..j]);
        while (commaGroupAt(t, j)) {
            try buf.appendSlice(a, t[j + 1 .. j + 4]);
            j += 4;
        }
        n.int = buf.items;
        n.commas = true;
    }
    if (j + 1 < t.len and t[j] == '.' and isDigit(t[j + 1])) {
        const k = digitRun(t, j + 1);
        n.frac = t[j + 1 .. k];
        j = k;
    }
    n.end = j;
    return n;
}

fn readNum(a: Allocator, w: *ArrayList(u8), n: Num, liang: bool) !void {
    if (liang and n.isTwo()) {
        try w.appendSlice(a, "两");
        return;
    }
    try readValue(a, w, n.int, true);
    if (n.frac.len > 0) {
        try w.appendSlice(a, "点");
        try readDigits(a, w, n.frac, false);
    }
}

fn isRound(digits: []const u8) bool {
    var zeros: usize = 0;
    var k = digits.len;
    while (k > 0 and digits[k - 1] == '0') : (k -= 1) zeros += 1;
    return digits.len - zeros <= 4;
}

fn measureAt(t: []const u8, j: usize) bool {
    const rest = t[j..];
    if (startsWithAny(rest, &not_measure_words)) return false;
    return startsWithAny(rest, measure_words);
}

const YearKind = enum { value, year, year_guess };

/// 紧跟“年”的数按年份逐位读，还是按数值读。`start` 是数字（含符号）的起点。
fn yearKind(t: []const u8, start: usize, n: Num) YearKind {
    if (n.int.len != 4 or n.frac.len != 0 or n.commas) return .value;
    const v = parseU64(n.int) orelse return .value;
    if (v < 1000 or v > 2999) return .value;
    if (!mem.startsWith(u8, t[n.end..], "年")) return .value;
    const before = t[0..start];
    if (mem.endsWith(u8, before, "公元") or mem.endsWith(u8, before, "公元前")) return .year;
    if (endsWithAny(before, duration_before)) return .value;
    const after = t[n.end + "年".len ..];
    if (startsWithAny(after, &duration_after)) return .value;
    if (mem.startsWith(u8, after, "前") or mem.startsWith(u8, after, "后") or mem.startsWith(u8, after, "左右")) {
        return if (v >= 1900 and v <= 2100) .year_guess else .value;
    }
    return .year;
}

// ───────────────────────────── 转换 ─────────────────────────────

const Prefix = struct {
    /// 整个数（含符号、币种）的起点
    start: usize,
    neg: bool = false,
    currency: ?[]const u8 = null,
    /// 无法判断币种的 ¥：符号原样保留
    yen_raw: bool = false,
};

const Suffix = enum { none, percent, permille, unit };

const Qty = struct {
    pre: Prefix,
    num: Num,
    /// 有币种时一并吞下的“万”“亿”等
    mult: []const u8 = "",
    suffix: Suffix = .none,
    unit: []const u8 = "",
    temp: bool = false,
    end: usize,
};

const UnitHit = struct { reading: []const u8, temp: bool, end: usize };

fn unitAt(t: []const u8, j: usize) ?UnitHit {
    for ([_]usize{ 0, 1 }) |skip| {
        if (skip == 1 and !(j < t.len and t[j] == ' ')) continue;
        const p = j + skip;
        var best: ?UnitHit = null;
        for (units) |u| {
            if (skip == 1 and !std.ascii.isAlphabetic(u.key[0])) continue;
            if (!mem.startsWith(u8, t[p..], u.key)) continue;
            const e = p + u.key.len;
            if (e < t.len and std.ascii.isAlphabetic(t[e])) continue;
            if (best == null or e > best.?.end) best = .{ .reading = u.reading, .temp = u.temp, .end = e };
        }
        if (best) |b| return b;
    }
    return null;
}

const CurrencyHit = struct { cur: Currency, digits: usize };

fn currencyAt(t: []const u8, i: usize) ?CurrencyHit {
    for (currencies) |cur| {
        if (!mem.startsWith(u8, t[i..], cur.key)) continue;
        // 拉丁字母开头的写法（US$）前面不能紧挨字母。
        if (std.ascii.isAlphabetic(cur.key[0]) and i > 0 and std.ascii.isAlphanumeric(t[i - 1])) continue;
        var d = i + cur.key.len;
        if (d < t.len and t[d] == ' ') d += 1;
        if (d < t.len and isDigit(t[d])) return .{ .cur = cur, .digits = d };
    }
    return null;
}

const LexHit = struct { len: usize, keep: bool, entry: *const Entry };

fn wordAt(t: []const u8, i: usize, w: []const u8) bool {
    if (w.len == 0 or !mem.startsWith(u8, t[i..], w)) return false;
    if (std.ascii.isAlphanumeric(w[0]) and i > 0 and std.ascii.isAlphanumeric(t[i - 1])) return false;
    const e = i + w.len;
    if (std.ascii.isAlphanumeric(w[w.len - 1]) and e < t.len and std.ascii.isAlphanumeric(t[e])) return false;
    return true;
}

const RenderOpts = struct { liang: bool = false, force_percent: bool = false };

const Conv = struct {
    a: Allocator,
    t: []const u8,
    lexicon: []const Entry,
    out: ArrayList(u8) = .empty,
    segs: ArrayList(Segment) = .empty,
    ident: ArrayList(bool) = .empty,
    notes: ArrayList(Note) = .empty,
    nums: ArrayList(NumberToken) = .empty,

    /// 原样照抄原文 [start, end)，与前面的原样段合并。
    fn copy(c: *Conv, start: usize, end: usize) !void {
        if (start == end) return;
        const s0 = c.out.items.len;
        try c.out.appendSlice(c.a, c.t[start..end]);
        const n = c.segs.items.len;
        if (n > 0 and c.ident.items[n - 1] and c.segs.items[n - 1].text_end == start) {
            c.segs.items[n - 1].text_end = end;
            c.segs.items[n - 1].speech_end = c.out.items.len;
            return;
        }
        try c.segs.append(c.a, .{ .text_start = start, .text_end = end, .speech_start = s0, .speech_end = c.out.items.len });
        try c.ident.append(c.a, true);
    }

    /// 原文 [start, end) 读作 s。
    fn put(c: *Conv, start: usize, end: usize, s: []const u8) !void {
        if (mem.eql(u8, s, c.t[start..end])) return c.copy(start, end);
        const s0 = c.out.items.len;
        try c.out.appendSlice(c.a, s);
        try c.segs.append(c.a, .{ .text_start = start, .text_end = end, .speech_start = s0, .speech_end = c.out.items.len });
        try c.ident.append(c.a, false);
    }

    fn note(c: *Conv, pos: usize, kind: NoteKind, word: []const u8, extra: []const u8) !void {
        try c.notes.append(c.a, .{ .pos = pos, .kind = kind, .word = word, .extra = extra });
    }

    fn countNum(c: *Conv, pos: usize) !void {
        try c.nums.append(c.a, .{ .pos = pos });
    }

    fn outEndsPause(c: *Conv) bool {
        const last = cpBefore(c.out.items, c.out.items.len) orelse return true;
        return isPause(last.cp) or utf8.isSpace(last.cp);
    }

    fn nextIsPause(c: *Conv, j_in: usize) bool {
        var j = j_in;
        while (j < c.t.len) {
            const n = cpAt(c.t, j);
            if (isClosingMark(n.cp)) {
                j = n.end;
                continue;
            }
            return isPause(n.cp) or utf8.isSpace(n.cp);
        }
        return true;
    }

    fn run(c: *Conv) !void {
        const t = c.t;
        var i: usize = 0;
        while (i < t.len) {
            if (c.lexMatch(i)) |m| {
                if (m.entry.check) try c.note(i, .check_word, m.entry.text, m.entry.speech);
                if (m.keep) try c.copy(i, i + m.len) else try c.put(i, i + m.len, m.entry.speech);
                i += m.len;
                continue;
            }
            if (currencyAt(t, i)) |hit| {
                i = try c.currency(i, hit);
                continue;
            }
            const b = t[i];
            if (isDigit(b)) {
                i = try c.number(i, .{ .start = i });
                continue;
            }
            if (std.ascii.isAlphabetic(b)) {
                i = try c.latin(i);
                continue;
            }
            i = try c.symbol(i);
        }
    }

    fn lexMatch(c: *Conv, i: usize) ?LexHit {
        var best: ?LexHit = null;
        for (c.lexicon) |*e| {
            if (e.text.len == 0) continue;
            // 读法包含原文、原文里已经写成读法的地方：原样保留。
            if (e.speech.len > e.text.len and mem.find(u8, e.speech, e.text) != null and wordAt(c.t, i, e.speech)) {
                if (best == null or e.speech.len > best.?.len) best = .{ .len = e.speech.len, .keep = true, .entry = e };
            }
            if (wordAt(c.t, i, e.text)) {
                if (best == null or e.text.len > best.?.len) best = .{ .len = e.text.len, .keep = false, .entry = e };
            }
        }
        return best;
    }

    fn currency(c: *Conv, i: usize, hit: CurrencyHit) !usize {
        var pre: Prefix = .{ .start = i, .currency = hit.cur.word };
        if (hit.cur.yen) {
            const s = sentenceAround(c.t, i);
            if (containsAny(s, &.{ "日元", "日本", "円" })) {
                pre.currency = "日元";
            } else if (mem.find(u8, s, "人民币") != null) {
                pre.currency = "元";
            } else {
                pre.currency = null;
                pre.yen_raw = true;
                try c.note(i, .yen, hit.cur.key, "");
            }
        }
        return c.number(hit.digits, pre);
    }

    fn latin(c: *Conv, i: usize) !usize {
        const t = c.t;
        var j = i;
        while (j < t.len and std.ascii.isAlphabetic(t[j])) j += 1;
        // 词内撇号：McDonald's
        while (j + 1 < t.len and t[j] == '\'' and std.ascii.isAlphabetic(t[j + 1])) {
            j += 1;
            while (j < t.len and std.ascii.isAlphabetic(t[j])) j += 1;
        }
        // 紧跟在数字后的短字母串是单位（5G、100GB），模型自己读，不算问题。
        const unit_like = i > 0 and isDigit(t[i - 1]) and j - i <= 3;
        if (!unit_like) try c.note(i, .latin, t[i..j], "");
        try c.copy(i, j);
        return j;
    }

    fn symbol(c: *Conv, i: usize) !usize {
        const t = c.t;
        const ch = cpAt(t, i);
        const e = ch.end;
        const cp = ch.cp;
        switch (cp) {
            '-', '−', '－', '–' => {
                const prev = cpBefore(t, i);
                const prev_alnum = prev != null and isAsciiAlnum(prev.?.cp);
                const next_alnum = e < t.len and std.ascii.isAlphanumeric(t[e]);
                if (prev_alnum and next_alnum) {
                    // 数字之间（10:00-12:00）读“至”；字母词里的连字符（Wi-Fi、2019-nCoV）删掉。
                    const both_digits = isDigit(t[prev.?.start]) and isDigit(t[e]);
                    try c.put(i, e, if (both_digits) "至" else "");
                    return e;
                }
                if (e < t.len and isDigit(t[e]) and signAllowed(prev)) {
                    return c.number(e, .{ .start = i, .neg = true });
                }
                return c.dash(i, e);
            },
            '—', '―' => {
                var j = e;
                while (j < t.len) {
                    const n = cpAt(t, j);
                    if (n.cp != '—' and n.cp != '―') break;
                    j = n.end;
                }
                return c.dash(i, j);
            },
            else => {},
        }
        if (isOpenBracket(cp)) {
            try c.note(i, .bracket, t[i..e], "");
            try c.put(i, e, if (c.outEndsPause()) "" else "，");
            return e;
        }
        if (isCloseBracket(cp)) {
            try c.note(i, .bracket, t[i..e], "");
            try c.put(i, e, if (c.nextIsPause(e)) "" else "，");
            return e;
        }
        if (isSilentMark(cp)) {
            try c.put(i, e, "");
            return e;
        }
        if (cp == '+' or cp == '＋') {
            const prev = cpBefore(t, i);
            if (prev != null and prev.?.cp < 0x80 and isDigit(@intCast(prev.?.cp)) and e < t.len and isDigit(t[e])) {
                try c.put(i, e, "加");
                return e;
            }
        }
        if (isUnreadable(cp)) {
            try c.note(i, .symbol, t[i..e], "");
            try c.put(i, e, "");
            return e;
        }
        try c.copy(i, e);
        return e;
    }

    fn dash(c: *Conv, i: usize, j: usize) !usize {
        try c.put(i, j, if (c.outEndsPause() or c.nextIsPause(j)) "" else "，");
        return j;
    }

    fn number(c: *Conv, i: usize, pre: Prefix) !usize {
        const plain = pre.start == i;
        if (plain and codeContext(c.t, i)) return c.code(i);
        if (plain) {
            if (try c.isoDate(i)) |e| return e;
            if (try c.colon(i)) |e| return e;
            if (try c.fraction(i)) |e| return e;
        }
        const q = try c.parseQty(i, pre);
        if (try c.range(q)) |e| return e;
        try c.single(q);
        return q.end;
    }

    /// 拉丁字母后的数字：型号、编号。
    fn code(c: *Conv, i: usize) !usize {
        const t = c.t;
        var j = digitRun(t, i);
        var w: ArrayList(u8) = .empty;
        if (j + 1 < t.len and t[j] == '.' and isDigit(t[j + 1])) {
            const k = digitRun(t, j + 1);
            try readValue(c.a, &w, t[i..j], false);
            try w.appendSlice(c.a, "点");
            try readDigits(c.a, &w, t[j + 1 .. k], false);
            j = k;
        } else if (j - i <= 2) {
            try readValue(c.a, &w, t[i..j], false);
        } else {
            try readDigits(c.a, &w, t[i..j], false);
        }
        try c.put(i, j, w.items);
        return j;
    }

    /// 2026-12-16、2026/12/16、2026.12.16
    fn isoDate(c: *Conv, i: usize) !?usize {
        const t = c.t;
        if (digitRun(t, i) != i + 4 or i + 4 >= t.len) return null;
        const sep = t[i + 4];
        if (sep != '-' and sep != '/' and sep != '.') return null;
        const m_end = digitRun(t, i + 5);
        if (m_end == i + 5 or m_end - (i + 5) > 2 or m_end >= t.len or t[m_end] != sep) return null;
        const d_end = digitRun(t, m_end + 1);
        if (d_end == m_end + 1 or d_end - (m_end + 1) > 2) return null;
        const year = parseU64(t[i .. i + 4]).?;
        const month = parseU64(t[i + 5 .. m_end]).?;
        const day = parseU64(t[m_end + 1 .. d_end]).?;
        if (year < 1000 or month < 1 or month > 12 or day < 1 or day > 31) return null;
        var w: ArrayList(u8) = .empty;
        try readDigits(c.a, &w, t[i .. i + 4], true);
        try w.appendSlice(c.a, "年");
        try readValue(c.a, &w, t[i + 5 .. m_end], false);
        try w.appendSlice(c.a, "月");
        try readValue(c.a, &w, t[m_end + 1 .. d_end], false);
        try w.appendSlice(c.a, "日");
        try c.put(i, d_end, w.items);
        return d_end;
    }

    /// 时间（10:30）或比分、比例（3:2、1:50000）。
    fn colon(c: *Conv, i: usize) !?usize {
        const t = c.t;
        const a_end = digitRun(t, i);
        if (a_end >= t.len) return null;
        const sep: []const u8 = if (t[a_end] == ':') ":" else if (mem.startsWith(u8, t[a_end..], "：")) "：" else return null;
        const b_start = a_end + sep.len;
        const b_end = digitRun(t, b_start);
        if (b_end == b_start) return null;
        const av = parseU64(t[i..a_end]) orelse return null;
        const bv = parseU64(t[b_start..b_end]) orelse return null;
        const sports = containsAny(sentenceAround(t, i), sports_words);
        const is_time = !sports and a_end - i <= 2 and b_end - b_start == 2 and av <= 24 and bv <= 59;
        var w: ArrayList(u8) = .empty;
        var end = b_end;
        if (is_time) {
            if (av == 2) try w.appendSlice(c.a, "两") else try readValue(c.a, &w, t[i..a_end], false);
            try w.appendSlice(c.a, "点");
            var sec: ?[]const u8 = null;
            if (mem.startsWith(u8, t[end..], sep)) {
                const s_start = end + sep.len;
                const s_end = digitRun(t, s_start);
                if (s_end - s_start == 2 and parseU64(t[s_start..s_end]).? <= 59) {
                    sec = t[s_start..s_end];
                    end = s_end;
                }
            }
            if (bv == 0) {
                if (sec != null) try w.appendSlice(c.a, "零");
            } else {
                if (bv < 10) try w.appendSlice(c.a, "零");
                try readValue(c.a, &w, t[b_start..b_end], false);
                try w.appendSlice(c.a, "分");
            }
            if (sec) |s| {
                try readValue(c.a, &w, s, false);
                try w.appendSlice(c.a, "秒");
            }
        } else {
            try readValue(c.a, &w, t[i..a_end], false);
            try w.appendSlice(c.a, "比");
            try readValue(c.a, &w, t[b_start..b_end], false);
        }
        try c.put(i, end, w.items);
        if (!is_time) try c.countNum(i);
        return end;
    }

    /// 分数 1/3。
    fn fraction(c: *Conv, i: usize) !?usize {
        const t = c.t;
        const a_end = digitRun(t, i);
        if (a_end >= t.len) return null;
        const sep: []const u8 = if (t[a_end] == '/') "/" else if (mem.startsWith(u8, t[a_end..], "／")) "／" else return null;
        const b_start = a_end + sep.len;
        const b_end = digitRun(t, b_start);
        if (b_end == b_start) return null;
        // 1/2/3 一类不是分数。
        if (mem.startsWith(u8, t[b_end..], "/") or mem.startsWith(u8, t[b_end..], "／")) return null;
        const den = parseU64(t[b_start..b_end]) orelse return null;
        if (den == 0) return null;
        var w: ArrayList(u8) = .empty;
        try readValue(c.a, &w, t[b_start..b_end], false);
        try w.appendSlice(c.a, "分之");
        try readValue(c.a, &w, t[i..a_end], false);
        try c.put(i, b_end, w.items);
        try c.countNum(i);
        return b_end;
    }

    fn parseQty(c: *Conv, i: usize, pre: Prefix) !Qty {
        const t = c.t;
        const num = try parseNum(c.a, t, i);
        var q: Qty = .{ .pre = pre, .num = num, .end = num.end };
        var j = num.end;
        if (pre.currency != null or pre.yen_raw) {
            for (multipliers) |m| {
                if (mem.startsWith(u8, t[j..], m)) {
                    q.mult = m;
                    j += m.len;
                    break;
                }
            }
            q.end = j;
            return q;
        }
        if (mem.startsWith(u8, t[j..], "%")) {
            q.suffix = .percent;
            j += 1;
        } else if (mem.startsWith(u8, t[j..], "％")) {
            q.suffix = .percent;
            j += "％".len;
        } else if (mem.startsWith(u8, t[j..], "‰")) {
            q.suffix = .permille;
            j += "‰".len;
        } else if (unitAt(t, j)) |u| {
            q.suffix = .unit;
            q.unit = u.reading;
            q.temp = u.temp;
            j = u.end;
        }
        q.end = j;
        return q;
    }

    fn wantLiang(c: *Conv, q: Qty) bool {
        if (!q.num.isTwo()) return false;
        if (q.suffix == .percent or q.suffix == .permille) return false;
        if (mem.endsWith(u8, c.t[0..q.pre.start], "第")) return false;
        if (q.pre.currency != null or q.suffix == .unit or q.mult.len > 0) return true;
        return measureAt(c.t, q.end);
    }

    fn renderQty(c: *Conv, w: *ArrayList(u8), q: Qty, o: RenderOpts) !void {
        const a = c.a;
        if (q.pre.yen_raw) try w.appendSlice(a, mem.trimEnd(u8, c.t[q.pre.start..q.num.start], " "));
        const pct = q.suffix == .percent or o.force_percent;
        if (q.pre.neg) try w.appendSlice(a, if (q.temp) "零下" else "负");
        if (pct) {
            if (mem.eql(u8, q.num.int, "100") and q.num.frac.len == 0) {
                try w.appendSlice(a, "百分之百");
                return;
            }
            try w.appendSlice(a, "百分之");
        } else if (q.suffix == .permille) {
            try w.appendSlice(a, "千分之");
        }
        try readNum(a, w, q.num, o.liang);
        if (pct or q.suffix == .permille) return;
        try w.appendSlice(a, q.mult);
        if (q.suffix == .unit) try w.appendSlice(a, q.unit);
        if (q.pre.currency) |cur| try w.appendSlice(a, cur);
    }

    fn single(c: *Conv, q: Qty) !void {
        const t = c.t;
        const n = q.num;
        const simple = n.frac.len == 0 and !n.commas and q.suffix == .none and
            q.pre.currency == null and !q.pre.neg and !q.pre.yen_raw;
        var w: ArrayList(u8) = .empty;
        // 日期（年份、几月、几日、几号）与序数不算进“一句里的数字”。
        var counted = !mem.endsWith(u8, t[0..q.pre.start], "第") and
            !(simple and startsWithAny(t[q.end..], &.{ "月", "日", "号" }));
        const yk: YearKind = if (simple) yearKind(t, q.pre.start, n) else .value;
        if (yk != .value) {
            if (yk == .year_guess) try c.note(q.pre.start, .year_guess, t[q.pre.start..q.end], "");
            try readDigits(c.a, &w, n.int, true);
            counted = false;
        } else if (simple and n.int.len > 1 and n.int[0] == '0' and !startsWithAny(t[q.end..], &date_units)) {
            try readDigits(c.a, &w, n.int, false);
            try c.note(q.pre.start, .spelled, t[q.pre.start..q.end], "");
        } else if (simple and n.int.len > 8 and !isRound(n.int) and !measureAt(t, q.end)) {
            try readDigits(c.a, &w, n.int, false);
            try c.note(q.pre.start, .spelled, t[q.pre.start..q.end], "");
        } else {
            try c.renderQty(&w, q, .{ .liang = c.wantLiang(q) });
        }
        try c.put(q.pre.start, q.end, w.items);
        if (counted) try c.countNum(q.pre.start);
    }

    /// 范围：70-74岁、3%～5%、2020-2025年；电话 010-12345678。
    fn range(c: *Conv, q1: Qty) !?usize {
        const t = c.t;
        if (q1.end >= t.len) return null;
        const s = cpAt(t, q1.end);
        const sep_word: []const u8 = switch (s.cp) {
            '-', '–', '—', '～', '~', '〜', '－' => "至",
            '至' => "至",
            '到' => "到",
            else => return null,
        };
        const hyphen = s.cp == '-' or s.cp == '–' or s.cp == '－';
        var j = s.end;
        var pre2: Prefix = .{ .start = j };
        if (j < t.len) {
            const n = cpAt(t, j);
            if ((n.cp == '-' or n.cp == '−') and n.end < t.len and isDigit(t[n.end])) {
                pre2.neg = true;
                j = n.end;
            }
        }
        if (j >= t.len or !isDigit(t[j])) return null;
        const n2_end = digitRun(t, j);
        // 后一个数是时间、分数等别的格式时不当范围（交给后面处理）。
        if (n2_end < t.len and (t[n2_end] == ':' or t[n2_end] == '/' or mem.startsWith(u8, t[n2_end..], "：") or mem.startsWith(u8, t[n2_end..], "／"))) return null;

        const simple1 = q1.suffix == .none and q1.pre.currency == null and !q1.pre.neg and !q1.pre.yen_raw and
            q1.num.frac.len == 0 and !q1.num.commas;
        // 电话、编号：逐位读，连字符删掉。
        if (hyphen and !pre2.neg and simple1 and
            ((q1.num.int.len > 1 and q1.num.int[0] == '0') or n2_end - j >= 7))
        {
            var w: ArrayList(u8) = .empty;
            try readDigits(c.a, &w, q1.num.int, false);
            try readDigits(c.a, &w, t[j..n2_end], false);
            var end = n2_end;
            while (end + 1 < t.len and t[end] == '-' and isDigit(t[end + 1])) {
                const e2 = digitRun(t, end + 1);
                try readDigits(c.a, &w, t[end + 1 .. e2], false);
                end = e2;
            }
            try c.put(q1.pre.start, end, w.items);
            try c.note(q1.pre.start, .spelled, t[q1.pre.start..end], "");
            try c.countNum(q1.pre.start);
            return end;
        }

        if (q1.pre.currency != null) pre2.currency = q1.pre.currency;
        const q2 = try c.parseQty(j, pre2);
        var w: ArrayList(u8) = .empty;

        // 年份范围
        if (simple1 and !pre2.neg and q2.suffix == .none and q2.pre.currency == null and yearPair(t, q1, q2)) {
            try readDigits(c.a, &w, q1.num.int, true);
            try w.appendSlice(c.a, sep_word);
            try readDigits(c.a, &w, q2.num.int, true);
            try c.put(q1.pre.start, q2.end, w.items);
            return q2.end;
        }

        var r1 = q1;
        const force1 = q2.suffix == .percent and q1.suffix == .none and q1.pre.currency == null;
        if (q1.pre.currency != null) r1.pre.currency = null; // 币种放到后一个数后面
        if (q1.suffix == .none and q2.temp) r1.temp = true; // -5～3℃ 零下五至三摄氏度
        const liang_after = q2.suffix == .unit or q2.pre.currency != null or q2.mult.len > 0 or measureAt(t, q2.end);
        const liang1 = q1.num.isTwo() and !force1 and q1.suffix != .percent and
            (q1.suffix == .unit or liang_after) and !mem.endsWith(u8, t[0..q1.pre.start], "第");
        try c.renderQty(&w, r1, .{ .liang = liang1, .force_percent = force1 });
        try w.appendSlice(c.a, sep_word);
        try c.renderQty(&w, q2, .{ .liang = c.wantLiang(q2) });
        try c.put(q1.pre.start, q2.end, w.items);
        try c.countNum(q1.pre.start);
        return q2.end;
    }
};

fn codeContext(t: []const u8, i: usize) bool {
    if (i > 0 and std.ascii.isAlphabetic(t[i - 1])) return true;
    return i > 1 and t[i - 1] == '-' and std.ascii.isAlphabetic(t[i - 2]);
}

fn signAllowed(prev: ?utf8.Iter.Item) bool {
    const p = prev orelse return true;
    if (isAsciiAlnum(p.cp)) return false;
    return switch (p.cp) {
        '%', '％', '℃', '.', ')', '）' => false,
        else => true,
    };
}

fn yearPair(t: []const u8, q1: Qty, q2: Qty) bool {
    if (q1.num.int.len != 4 or q2.num.int.len != 4 or q2.num.frac.len != 0 or q2.num.commas) return false;
    const v1 = parseU64(q1.num.int) orelse return false;
    const v2 = parseU64(q2.num.int) orelse return false;
    if (v1 < 1000 or v1 > 2999 or v2 < 1000 or v2 > 2999) return false;
    if (mem.startsWith(u8, t[q2.end..], "年")) return yearKind(t, q2.pre.start, q2.num) != .value;
    return v1 >= 1900 and v2 <= 2100 and v2 > v1 and v2 - v1 <= 50 and !measureAt(t, q2.end);
}

// ───────────────────────────── 检查 ─────────────────────────────

pub const SentenceRange = struct { start: usize, end: usize };

/// 按句末标点（。！？；与换行）分句；句末标点后面的引号、括号归前一句；只有空白的部分并入前一句。
pub fn splitSentences(a: Allocator, t: []const u8) ![]const SentenceRange {
    var list: ArrayList(SentenceRange) = .empty;
    var start: usize = 0;
    var has_content = false;
    var i: usize = 0;
    while (i < t.len) {
        const ch = cpAt(t, i);
        i = ch.end;
        if (isTerminator(ch.cp)) {
            while (i < t.len) {
                const n = cpAt(t, i);
                if (isTerminator(n.cp) or isClosingMark(n.cp) or utf8.isSpace(n.cp)) i = n.end else break;
            }
            if (has_content) {
                try list.append(a, .{ .start = start, .end = i });
                start = i;
                has_content = false;
            } else if (list.items.len > 0) {
                list.items[list.items.len - 1].end = i;
                start = i;
            }
        } else if (!utf8.isSpace(ch.cp)) {
            has_content = true;
        }
    }
    if (start < t.len) {
        if (has_content) {
            try list.append(a, .{ .start = start, .end = t.len });
        } else if (list.items.len > 0) {
            list.items[list.items.len - 1].end = t.len;
        }
    }
    return list.items;
}

fn sentenceIndex(sents: []const SentenceRange, pos: usize) usize {
    for (sents, 0..) |s, k| {
        if (pos < s.end) return k + 1;
    }
    return if (sents.len == 0) 1 else sents.len;
}

/// 原文位置在配音文字里的对应位置。
fn speechOffset(conv: Conversion, p: usize) usize {
    for (conv.speech.segments, conv.identity) |s, id| {
        if (p < s.text_end) {
            if (p <= s.text_start) return s.speech_start;
            return if (id) s.speech_start + (p - s.text_start) else s.speech_end;
        }
    }
    return conv.speech.text.len;
}

const PrintWord = struct {
    w: []const u8,
    not_before: []const []const u8 = &.{},
    not_after: []const []const u8 = &.{},
    /// 非空时：前面必须是句首、停顿、括号，或这些字之一
    need_before: ?[]const []const u8 = null,
};

const figure_not_after = [_][]const u8{ "书", "片", "标", "纸", "案", "谋", "腾", "层", "像", "们" };
const table_not_after = [_][]const u8{ "示", "态", "现", "达", "演", "彰", "明", "扬", "率", "面", "决", "白", "层", "皮", "露", "述", "情", "露" };

const print_words = [_]PrintWord{
    .{ .w = "上图", .not_after = &figure_not_after },
    .{ .w = "下图", .not_after = &figure_not_after },
    .{ .w = "左图", .not_after = &figure_not_after },
    .{ .w = "右图", .not_after = &figure_not_after },
    .{ .w = "如图" },
    .{ .w = "见图", .not_after = &figure_not_after },
    .{
        .w = "如下",
        .not_before = &.{ "例", "比", "譬", "假", "有", "犹", "宛", "正" },
        .not_after = &.{ "降", "跌", "滑", "调", "周", "月", "午", "旬", "雨", "雪", "半", "班", "游", "属", "级", "列", "达", "令", "发", "放", "车", "去", "来", "山", "水", "场", "台" },
    },
    .{ .w = "见表", .not_before = &.{"意"}, .not_after = &table_not_after },
    .{ .w = "上表", .not_after = &table_not_after },
    .{ .w = "下表", .not_after = &table_not_after },
    .{ .w = "如表" },
    .{ .w = "附表" },
    .{ .w = "附图" },
    .{ .w = "上述" },
    .{ .w = "下述" },
    .{ .w = "上文" },
    .{ .w = "下文" },
    .{ .w = "前文" },
    .{ .w = "后文" },
    .{ .w = "详见" },
    .{ .w = "注：", .need_before = &.{} },
    .{ .w = "注:", .need_before = &.{} },
};

fn printWordAt(t: []const u8, pos: usize, pw: PrintWord) bool {
    const before = t[0..pos];
    const after = t[pos + pw.w.len ..];
    if (endsWithAny(before, pw.not_before)) return false;
    if (startsWithAny(after, pw.not_after)) return false;
    if (pw.need_before) |nb| {
        const p = cpBefore(t, pos) orelse return true;
        if (isPause(p.cp) or utf8.isSpace(p.cp) or isOpenBracket(p.cp) or isClosingMark(p.cp)) return true;
        return endsWithAny(before, nb);
    }
    return true;
}

const Item = struct { sent: usize, msg: []const u8 };

fn itemLess(_: void, x: Item, y: Item) bool {
    return x.sent < y.sent;
}

fn preview(s: []const u8, max_cps: usize) []const u8 {
    var it = utf8.iter(s);
    var k: usize = 0;
    while (it.next()) |ch| {
        k += 1;
        if (k > max_cps) return s[0..ch.start];
    }
    return s;
}

/// 播音稿的机械检查：问题（必须改）与提醒，写明第几句。
pub fn checkSpeech(arena: Allocator, text: []const u8, lexicon: []const Entry, chars_per_second: f64) !Report {
    const a = arena;
    const conv = try convert(a, text, lexicon);
    const speech = conv.speech.text;
    const sents = try splitSentences(a, text);
    var problems: ArrayList(Item) = .empty;
    var warnings: ArrayList(Item) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    const chars = utf8.spokenLen(speech);
    var seconds: f64 = 0;
    if (chars_per_second > 0) {
        seconds = chars / chars_per_second;
    } else {
        try problems.append(a, .{ .sent = 0, .msg = "语速设置无效：每秒字数必须大于零" });
    }
    if (sents.len == 0) {
        try problems.append(a, .{ .sent = 0, .msg = "没有文字" });
    }

    // 读法处理中记下的情况
    for (conv.notes) |n| {
        const k = sentenceIndex(sents, n.pos);
        const key = try std.fmt.allocPrint(a, "{d}|{s}|{s}", .{ k, @tagName(n.kind), if (n.kind == .bracket) "" else n.word });
        const gop = try seen.getOrPut(a, key);
        if (gop.found_existing) continue;
        switch (n.kind) {
            .bracket => try problems.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：有括号，配音读不出来，请把括号里的内容改写进句子", .{k}) }),
            .symbol => try problems.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：符号“{s}”读不出来，请改用文字说法", .{ k, n.word }) }),
            .latin => try problems.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：拉丁字母词“{s}”没有登记读法，请改用中文说法，或在读法词典里登记", .{ k, n.word }) }),
            .check_word => try warnings.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}”需要留意读法，配音读作“{s}”，请核对", .{ k, n.word, n.extra }) }),
            .yen => try warnings.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}”无法判断是日元还是人民币，没有换成文字，请写明币种", .{ k, n.word }) }),
            .spelled => try warnings.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}”按逐位读，如果是数量请改写", .{ k, n.word }) }),
            .year_guess => try warnings.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}年”按年份逐位读，如果指年数请改写", .{ k, n.word }) }),
        }
    }

    // 一句里的数字个数
    {
        const counts = try a.alloc(usize, sents.len);
        @memset(counts, 0);
        for (conv.numbers) |nt| {
            const k = sentenceIndex(sents, nt.pos);
            if (k >= 1 and k <= sents.len) counts[k - 1] += 1;
        }
        for (counts, 0..) |cnt, idx| {
            if (cnt > 2) try problems.append(a, .{ .sent = idx + 1, .msg = try std.fmt.allocPrint(a, "第{d}句：有{d}个数字，一句最多两个，请拆句或约数", .{ idx + 1, cnt }) });
        }
    }

    // 不停顿的长句（按配音文字计）
    for (sents, 0..) |s, idx| {
        const sp = speech[speechOffset(conv, s.start)..speechOffset(conv, s.end)];
        var it = utf8.iter(sp);
        var clause_start: usize = 0;
        var reported = false;
        while (true) {
            const ch = it.next();
            const at_end = ch == null;
            if (at_end or isPause(ch.?.cp)) {
                const clause = sp[clause_start..if (at_end) sp.len else ch.?.start];
                const len = utf8.spokenLen(clause);
                if (len > 40 and !reported) {
                    reported = true;
                    const trimmed = mem.trim(u8, clause, " \t");
                    try problems.append(a, .{ .sent = idx + 1, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}……”一段约{d}字没有停顿，超过40字，请拆短", .{ idx + 1, preview(trimmed, 12), @as(u64, @intFromFloat(@round(len))) }) });
                }
                if (at_end) break;
                clause_start = ch.?.end;
            }
        }
    }

    // 印刷用语
    for (print_words) |pw| {
        var from: usize = 0;
        while (mem.findPos(u8, text, from, pw.w)) |pos| {
            from = pos + pw.w.len;
            if (!printWordAt(text, pos, pw)) continue;
            const k = sentenceIndex(sents, pos);
            const key = try std.fmt.allocPrint(a, "{d}|print|{s}", .{ k, pw.w });
            const gop = try seen.getOrPut(a, key);
            if (gop.found_existing) continue;
            const shown = mem.trimEnd(u8, mem.trimEnd(u8, pw.w, ":"), "：");
            try problems.append(a, .{ .sent = k, .msg = try std.fmt.allocPrint(a, "第{d}句：“{s}”是印刷用语，听众看不到图表和上下文，请改写", .{ k, shown }) });
        }
    }

    mem.sort(Item, problems.items, {}, itemLess);
    mem.sort(Item, warnings.items, {}, itemLess);
    return .{
        .seconds = seconds,
        .chars = chars,
        .speech = speech,
        .problems = try msgs(a, problems.items),
        .warnings = try msgs(a, warnings.items),
    };
}

fn msgs(a: Allocator, items: []const Item) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |it, *o| o.* = it.msg;
    return out;
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

/// 检查各段首尾相接、覆盖原文与配音文字，原样段的内容一致。
fn expectTiling(text: []const u8, conv: Conversion) !void {
    var tp: usize = 0;
    var sp: usize = 0;
    for (conv.speech.segments, conv.identity) |s, id| {
        try testing.expectEqual(tp, s.text_start);
        try testing.expectEqual(sp, s.speech_start);
        try testing.expect(s.text_end > s.text_start);
        if (id) try testing.expectEqualStrings(text[s.text_start..s.text_end], conv.speech.text[s.speech_start..s.speech_end]);
        tp = s.text_end;
        sp = s.speech_end;
    }
    try testing.expectEqual(text.len, tp);
    try testing.expectEqual(conv.speech.text.len, sp);
}

fn expectLex(input: []const u8, lexicon: []const Entry, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const conv = try convert(arena.allocator(), input, lexicon);
    try testing.expectEqualStrings(want, conv.speech.text);
    try expectTiling(input, conv);
}

fn expectSpeech(input: []const u8, want: []const u8) !void {
    return expectLex(input, &.{}, want);
}

fn expectValue(digits: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var w: ArrayList(u8) = .empty;
    try readValue(arena.allocator(), &w, digits, true);
    try testing.expectEqualStrings(want, w.items);
}

test "按数值读：零的读法与段" {
    try expectValue("0", "零");
    try expectValue("7", "七");
    try expectValue("10", "十");
    try expectValue("15", "十五");
    try expectValue("20", "二十");
    try expectValue("110", "一百一十");
    try expectValue("200", "二百");
    try expectValue("1005", "一千零五");
    try expectValue("1200", "一千二百");
    try expectValue("1050", "一千零五十");
    try expectValue("2000", "两千");
    try expectValue("2200", "两千二百");
    try expectValue("10000", "一万");
    try expectValue("22000", "两万二千");
    try expectValue("100010", "十万零一十");
    try expectValue("101000", "十万一千");
    try expectValue("100100", "十万零一百");
    try expectValue("120000", "十二万");
    try expectValue("1000000", "一百万");
    try expectValue("10200000", "一千零二十万");
    try expectValue("10200003", "一千零二十万零三");
    try expectValue("100000000", "一亿");
    try expectValue("100000005", "一亿零五");
    try expectValue("200000000", "两亿");
    try expectValue("1000000000000", "一万亿");
    try expectValue("1000012340000", "一万亿零一千二百三十四万");
    try expectValue("1234567890123", "一万二千三百四十五亿六千七百八十九万零一百二十三");
    try expectValue("007", "七");
}

test "整数、千分位、小数" {
    try expectSpeech("1200", "一千二百");
    try expectSpeech("1005", "一千零五");
    try expectSpeech("10", "十");
    try expectSpeech("15日", "十五日");
    try expectSpeech("120000", "十二万");
    try expectSpeech("100000000", "一亿");
    try expectSpeech("1,200,000人", "一百二十万人");
    try expectSpeech("1,234.56", "一千二百三十四点五六");
    try expectSpeech("12.3万", "十二点三万");
    try expectSpeech("1.2万亿元", "一点二万亿元");
    try expectSpeech("3.14", "三点一四");
    try expectSpeech("0.5", "零点五");
    try expectSpeech("10.05", "十点零五");
    try expectSpeech("2000多年", "两千多年");
    try expectSpeech("增长了12345678倍", "增长了一千二百三十四万五千六百七十八倍");
}

test "年份" {
    try expectSpeech("2026年", "二零二六年");
    try expectSpeech("2000年悉尼奥运会", "二零零零年悉尼奥运会");
    try expectSpeech("1990年代", "一九九零年代");
    try expectSpeech("2000年以来", "二零零零年以来");
    try expectSpeech("公元1000年", "公元一零零零年");
    try expectSpeech("1000年来", "一千年来");
    try expectSpeech("200年", "二百年");
    try expectSpeech("近2000年", "近两千年");
    try expectSpeech("过去1500年", "过去一千五百年");
    try expectSpeech("有5000年历史", "有五千年历史");
    try expectSpeech("1000年之久", "一千年之久");
    try expectSpeech("1500年前", "一千五百年前");
    try expectSpeech("力争2030年前实现碳达峰", "力争二零三零年前实现碳达峰");
    try expectSpeech("2年", "两年");
    try expectSpeech("12年", "十二年");
}

test "日期与时间" {
    try expectSpeech("2026-12-16", "二零二六年十二月十六日");
    try expectSpeech("2026/01/05", "二零二六年一月五日");
    try expectSpeech("2026.12.16", "二零二六年十二月十六日");
    try expectSpeech("12月16日", "十二月十六日");
    try expectSpeech("2026年12月16日", "二零二六年十二月十六日");
    try expectSpeech("01月05日", "一月五日");
    try expectSpeech("10:30", "十点三十分");
    try expectSpeech("10：30", "十点三十分");
    try expectSpeech("10:05", "十点零五分");
    try expectSpeech("9:00", "九点");
    try expectSpeech("2:30", "两点三十分");
    try expectSpeech("08:30", "八点三十分");
    try expectSpeech("10:30:15", "十点三十分十五秒");
    try expectSpeech("当地时间10:00-12:00", "当地时间十点至十二点");
}

test "比分与比例" {
    try expectSpeech("比分3:2", "比分三比二");
    try expectSpeech("以3:2击败对手", "以三比二击败对手");
    try expectSpeech("主队以21:19获胜", "主队以二十一比十九获胜");
    try expectSpeech("比赛最终以2:0结束", "比赛最终以二比零结束");
    try expectSpeech("决赛10:12落败", "决赛十比十二落败");
    try expectSpeech("3:2", "三比二");
    try expectSpeech("比例尺1:50000", "比例尺一比五万");
}

test "百分数" {
    try expectSpeech("15%", "百分之十五");
    try expectSpeech("15％", "百分之十五");
    try expectSpeech("3.5%", "百分之三点五");
    try expectSpeech("-2%", "负百分之二");
    try expectSpeech("下降-2%", "下降负百分之二");
    try expectSpeech("100%", "百分之百");
    try expectSpeech("0.5%", "百分之零点五");
    try expectSpeech("3.5个百分点", "三点五个百分点");
    try expectSpeech("5‰", "千分之五");
    try expectSpeech("-3.5", "负三点五");
}

test "两与二" {
    try expectSpeech("2个", "两个");
    try expectSpeech("2人", "两人");
    try expectSpeech("2名", "两名");
    try expectSpeech("2艘", "两艘");
    try expectSpeech("2倍", "两倍");
    try expectSpeech("2万", "两万");
    try expectSpeech("2亿", "两亿");
    try expectSpeech("2千", "两千");
    try expectSpeech("2小时", "两小时");
    try expectSpeech("2月", "二月");
    try expectSpeech("2日", "二日");
    try expectSpeech("2号", "二号");
    try expectSpeech("第2", "第二");
    try expectSpeech("第2个", "第二个");
    try expectSpeech("2年级", "二年级");
    try expectSpeech("12个", "十二个");
    try expectSpeech("2.5倍", "二点五倍");
    try expectSpeech("2", "二");
    try expectSpeech("2%", "百分之二");
    try expectSpeech("2km", "两公里");
}

test "范围" {
    try expectSpeech("70至74岁", "七十至七十四岁");
    try expectSpeech("70-74岁", "七十至七十四岁");
    try expectSpeech("70～74岁", "七十至七十四岁");
    try expectSpeech("70~74岁", "七十至七十四岁");
    try expectSpeech("70—74岁", "七十至七十四岁");
    try expectSpeech("2-3人", "两至三人");
    try expectSpeech("2至3月", "二至三月");
    try expectSpeech("1到10", "一到十");
    try expectSpeech("3%-5%", "百分之三至百分之五");
    try expectSpeech("3-5%", "百分之三至百分之五");
    try expectSpeech("2020-2025年", "二零二零至二零二五年");
    try expectSpeech("2020至2025年", "二零二零至二零二五年");
    try expectSpeech("2025-2026赛季", "二零二五至二零二六赛季");
    try expectSpeech("10-20km", "十至二十公里");
    try expectSpeech("-5～3℃", "零下五至三摄氏度");
    try expectSpeech("-5～-1℃", "零下五至零下一摄氏度");
    try expectSpeech("$10-20", "十至二十美元");
}

test "分数" {
    try expectSpeech("1/3", "三分之一");
    try expectSpeech("2/3", "三分之二");
    try expectSpeech("超过1/2的人", "超过二分之一的人");
}

test "单位与币种" {
    try expectSpeech("25℃", "二十五摄氏度");
    try expectSpeech("25°C", "二十五摄氏度");
    try expectSpeech("-5℃", "零下五摄氏度");
    try expectSpeech("气温-5℃", "气温零下五摄氏度");
    try expectSpeech("5km", "五公里");
    try expectSpeech("100 km", "一百公里");
    try expectSpeech("2kg", "两公斤");
    try expectSpeech("120km/h", "一百二十公里每小时");
    try expectSpeech("100m2", "一百平方米");
    try expectSpeech("30万kW", "三十万kW");
    try expectSpeech("$100", "一百美元");
    try expectSpeech("US$100", "一百美元");
    try expectSpeech("$1.5亿", "一点五亿美元");
    try expectSpeech("$100万", "一百万美元");
    try expectSpeech("$2", "两美元");
    try expectSpeech("€20", "二十欧元");
    try expectSpeech("£5", "五英镑");
    try expectSpeech("HK$10", "十港元");
    try expectSpeech("售价¥100", "售价¥一百");
    try expectSpeech("日本售价¥100", "日本售价一百日元");
    try expectSpeech("人民币价格￥100", "人民币价格一百元");
}

test "长串数字与编号" {
    try expectSpeech("13812345678", "一三八一二三四五六七八");
    try expectSpeech("电话010-12345678", "电话零一零一二三四五六七八");
    try expectSpeech("12345678", "一千二百三十四万五千六百七十八");
    try expectSpeech("1200000000", "十二亿");
    try expectSpeech("编号007", "编号零零七");
}

test "拉丁字母与数字" {
    try expectSpeech("5G网络", "五G网络");
    try expectSpeech("COVID-19", "COVID十九");
    try expectSpeech("MH370", "MH三七零");
    try expectSpeech("G20峰会", "G二十峰会");
    try expectSpeech("PM2.5", "PM二点五");
    try expectSpeech("iPhone 15", "iPhone 十五");
    try expectSpeech("F-35战机", "F三十五战机");
    try expectSpeech("Wi-Fi", "WiFi");
}

test "符号" {
    try expectSpeech("世界卫生组织（世卫）表示", "世界卫生组织，世卫，表示");
    try expectSpeech("世界卫生组织（世卫）。", "世界卫生组织，世卫。");
    try expectSpeech("（新华社）今天", "新华社，今天");
    try expectSpeech("《人民日报》报道", "人民日报报道");
    try expectSpeech("他说“好”。", "他说好。");
    try expectSpeech("让·保罗", "让保罗");
    try expectSpeech("他说——我们", "他说，我们");
    try expectSpeech("中/美", "中美");
    try expectSpeech("好～", "好");
    try expectSpeech("1+1", "一加一");
}

test "读法词典" {
    const lex = [_]Entry{
        .{ .text = "GDP", .speech = "国内生产总值" },
        .{ .text = "AI", .speech = "人工智能" },
        .{ .text = "WTO", .speech = "世贸组织WTO" },
        .{ .text = "银行", .speech = "银杭" },
        .{ .text = "银行行长", .speech = "银杭杭长" },
        .{ .text = "5G", .speech = "五鸡" },
    };
    try expectLex("GDP增长5%", &lex, "国内生产总值增长百分之五");
    try expectLex("AI与MAIN", &lex, "人工智能与MAIN");
    try expectLex("WTO成立", &lex, "世贸组织WTO成立");
    try expectLex("世贸组织WTO成立", &lex, "世贸组织WTO成立");
    try expectLex("银行行长说", &lex, "银杭杭长说");
    try expectLex("去银行", &lex, "去银杭");
    try expectLex("5G网络", &lex, "五鸡网络");
}

test "对应关系" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = "去年增长15%。（新华社）";
    const sp = try toSpeech(arena.allocator(), text, &.{});
    try testing.expectEqualStrings("去年增长百分之十五。新华社", sp.text);
    // 段：“去年增长” “15%” “。” “（” “新华社” “）”
    try testing.expectEqual(@as(usize, 6), sp.segments.len);
    const s = sp.segments[1];
    try testing.expectEqualStrings("15%", text[s.text_start..s.text_end]);
    try testing.expectEqualStrings("百分之十五", sp.text[s.speech_start..s.speech_end]);
    const close = sp.segments[5];
    try testing.expectEqual(close.speech_start, close.speech_end);
    const empty = try toSpeech(arena.allocator(), "", &.{});
    try testing.expectEqual(@as(usize, 0), empty.segments.len);
}

fn checkOf(a: Allocator, text: []const u8, lex: []const Entry) !Report {
    return checkSpeech(a, text, lex, 4.0);
}

fn expectHas(list: []const []const u8, needle: []const u8) !void {
    for (list) |m| if (mem.find(u8, m, needle) != null) return;
    std.debug.print("没有找到“{s}”，实际：\n", .{needle});
    for (list) |m| std.debug.print("  {s}\n", .{m});
    return error.TestExpectedEqual;
}

test "检查：干净的稿子" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try checkOf(arena.allocator(), "国家统计局15日发布数据，前11个月全国规模以上工业增加值同比增长5.8%。", &.{});
    try testing.expectEqual(@as(usize, 0), r.problems.len);
    try testing.expectEqual(@as(usize, 0), r.warnings.len);
    try testing.expect(r.seconds > 0);
}

test "检查：秒数估计" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try checkOf(arena.allocator(), "你好世界", &.{});
    try testing.expectEqual(@as(f64, 4), r.chars);
    try testing.expectEqual(@as(f64, 1), r.seconds);
    const r2 = try checkOf(arena.allocator(), "增长15%", &.{});
    try testing.expectEqualStrings("增长百分之十五", r2.speech);
    try testing.expectEqual(@as(f64, 7), r2.chars);
    const r3 = try checkSpeech(arena.allocator(), "你好", &.{}, 0);
    try expectHas(r3.problems, "语速");
    const r4 = try checkOf(arena.allocator(), "  ", &.{});
    try expectHas(r4.problems, "没有文字");
}

test "检查：符号" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkOf(a, "第一句。世界卫生组织（世卫）表示，中/美关系好～", &.{});
    try expectHas(r.problems, "第2句：有括号");
    try expectHas(r.problems, "第2句：符号“/”");
    try expectHas(r.problems, "第2句：符号“～”");
    // 数字格式里的斜杠、波浪号能读出来，不算问题。
    const r2 = try checkOf(a, "约1/3的人在70～74岁之间。", &.{});
    try testing.expectEqual(@as(usize, 0), r2.problems.len);
    // 引号、书名号不算问题。
    const r3 = try checkOf(a, "《人民日报》发表“评论”。", &.{});
    try testing.expectEqual(@as(usize, 0), r3.problems.len);
}

test "〇读作零" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const conv = try convert(arena.allocator(), "二〇二四年与2026年", &.{});
    try testing.expectEqualStrings("二零二四年与二零二六年", conv.speech.text);
}

test "检查：拉丁字母词" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkOf(a, "GDP增长，NATO表示。", &.{});
    try expectHas(r.problems, "第1句：拉丁字母词“GDP”");
    try expectHas(r.problems, "拉丁字母词“NATO”");
    const lex = [_]Entry{ .{ .text = "GDP", .speech = "国内生产总值" }, .{ .text = "NATO", .speech = "北约" } };
    const r2 = try checkOf(a, "GDP增长，NATO表示。", &lex);
    try testing.expectEqual(@as(usize, 0), r2.problems.len);
    const r3 = try checkOf(a, "全长5km，用上5G网络。", &.{});
    try testing.expectEqual(@as(usize, 0), r3.problems.len);
}

test "检查：长句" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "这是一段非常非常长的没有任何停顿的句子它一直说下去一直说下去一直说下去一直说下去一直说下去。";
    const r = try checkOf(a, long, &.{});
    try expectHas(r.problems, "第1句：“这是一段非常非常长的没有……”");
    try expectHas(r.problems, "超过40字");
    const ok = "这是一段不算太长的句子，中间有停顿，所以没问题，一直说下去一直说下去。";
    const r2 = try checkOf(a, ok, &.{});
    try testing.expectEqual(@as(usize, 0), r2.problems.len);
}

test "检查：一句里的数字" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkOf(a, "去年进口12万吨，出口8万吨，增长15%。", &.{});
    try expectHas(r.problems, "第1句：有3个数字");
    // 日期与“第2”不算。
    const r2 = try checkOf(a, "2026年12月16日，第2季度增长15%。", &.{});
    try testing.expectEqual(@as(usize, 0), r2.problems.len);
    // 分句后各算各的。
    const r3 = try checkOf(a, "进口12万吨，出口8万吨。增长15%。", &.{});
    try testing.expectEqual(@as(usize, 0), r3.problems.len);
}

test "检查：印刷用语" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try checkOf(a, "如图所示，价格上涨。上述措施见表。注：数据来自统计局。", &.{});
    try expectHas(r.problems, "第1句：“如图”");
    try expectHas(r.problems, "第2句：“上述”");
    try expectHas(r.problems, "第2句：“见表”");
    try expectHas(r.problems, "第3句：“注”");
    const r2 = try checkOf(a, "例如下降的物价，他马上表示意见表明立场。比如下周。", &.{});
    try testing.expectEqual(@as(usize, 0), r2.problems.len);
    const r3 = try checkOf(a, "具体安排如下：", &.{});
    try expectHas(r3.problems, "“如下”");
}

test "检查：提醒" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lex = [_]Entry{.{ .text = "行长", .speech = "杭长", .check = true }};
    const r = try checkOf(a, "今天天气好。银行行长说，售价¥100。", &lex);
    try expectHas(r.warnings, "第2句：“行长”需要留意读法，配音读作“杭长”");
    try expectHas(r.warnings, "第2句：“¥”无法判断");
    try testing.expectEqual(@as(usize, 0), r.problems.len);
    const r2 = try checkOf(a, "电话13812345678。", &.{});
    try expectHas(r2.warnings, "按逐位读");
}

test "边角输入不出错，对应关系完整" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{
        "",                     "3.",     "1,2,3",     "1,000,00", "2026-", "2026-13-40",
        "10:",                  "10:7",   "99:99",     "1/",       "1/0",   "-",
        "--5",                  "5-",
        "5～",
        "$",                    "$ ",     "US$",
        "¥",
        "100%%",
        "℃",
        "（",
        "）",
        "（（））",
        "——",
        "a-",                   "-a",     "A1-",
        "2026年",
        "12345678901234567890", "0",      "00",        "0.0",      ".5",    "5.5.5",
        "\xff\xfe坏字节\xc3",
        "1:2:3",                "1/2/3",  "2020-2025",
        "2020-2125年",
        "第",
        "2026年12月",
        "1e5",                  "3 km/h",
        "＋",
        "1+",
        "共计100 GB",
        "x²",
    };
    for (cases) |s| {
        const conv = try convert(a, s, &.{});
        try expectTiling(s, conv);
        _ = try checkSpeech(a, s, &.{}, 4.3);
    }
    try expectSpeech("2026-13-40", "两千零二十六至十三至四十");
}

test "分句" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try splitSentences(arena.allocator(), "他说：“好。”然后走了！\n\n最后");
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expectEqual(@as(usize, 0), s[0].start);
}
