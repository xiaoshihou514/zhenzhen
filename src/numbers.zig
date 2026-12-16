//! 数字换算（需求 G3）。
//!
//! 从中文、日文、韩文与英文混排的文字里找出数字，换算成数值，并记下原文写法的精度，
//! 供出处检查比较“声称的数字”与“原文的数字”是否相符（允许四舍五入）。
//!
//! 能处理的写法：
//! - 阿拉伯数字：千分位逗号（12,846）、小数（3.5）、全角数字（１２３、３．５）；
//! - 汉字数字：零〇一二两三四五六七八九十百千万亿，大写的壹贰叁……拾佰仟，以及组合
//!   （三十五、一千二百、十二万五千、一百零五、二〇二四、三点五）与口语省略（一万二 = 12000）；
//! - 阿拉伯数字与数位混合：1.2万亿、3万5千、3亿5000万、3百万；
//! - 大数位：万、萬、亿、億、兆（中文与日文都按 10^12）、만、억、조（韩文，可带空格：“1조 2000억”），
//!   韩文的천、백、십只跟在阿拉伯数字后面算数位（“3천억”）；
//! - 英文数位：thousand、million、billion、trillion、bn（“3.5 billion”）；
//! - 百分数：%、％、‰、百分之X、千分之X、X个百分点、日文的“割”（三割 = 30%，3割5分 = 35%）；
//! - 约数：前面有“约、近、超过、逾、数”等或后面有“左右、上下、以上”等的记为约数；
//!   “300多”“十几”“1万余”表示“写出的数”到“再加一个末位单位”之间，取中点（350、15、15000），
//!   精度仍是末位单位，所以 300 到 400 之间都算相符。
//!
//! 误判的避开：单个汉字数字后面没有量词或单位时不算数字（“一些”“一致”“统一”“万一”“十分”
//! “千万不要”“一带一路”“三峡”）；带“第”的序数不算数字（“第一次”“第3季度”）；
//! 紧跟在拉丁字母后面的数字不算（“G20”“A320”）。换算不了的直接跳过，不报错。

const std = @import("std");
const utf8 = @import("utf8.zig");

pub const Kind = enum { plain, percent };

pub const Number = struct {
    /// 换算后的数值；百分数存百分之几（3.5% → 3.5，三割 → 30）。
    value: f64,
    kind: Kind,
    /// 原文写法的精度：最后一位有效数字的单位（“1.2万” → 1000，“300” → 100，“15” → 1，“3.5%” → 0.1）。
    precision: f64,
    /// 前面有“约、近、超过、逾、多、余、上下、左右”一类。
    approx: bool,
    /// 在原文里的字节区间（不含前面的“约”与后面的量词）。
    start: usize,
    end: usize,
};

/// 从一段文字里找出全部数字，按出现顺序排列。
pub fn extract(arena: std.mem.Allocator, text: []const u8) ![]Number {
    var out: std.ArrayList(Number) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const c = decodeAt(text, pos) orelse break;
        if (scanAt(text, pos)) |s| {
            if (s.number) |n| try out.append(arena, n);
            if (s.next > pos) {
                pos = s.next;
                continue;
            }
        }
        pos = c.end;
    }
    return out.toOwnedSlice(arena);
}

/// 声称的数字与原文的数字是否相符：允许四舍五入（按两者中较粗的精度的一半判断），种类必须相同。
pub fn agree(claim: Number, source: Number) bool {
    if (claim.kind != source.kind) return false;
    const coarse = @max(effectivePrecision(claim), effectivePrecision(source));
    const scale = @max(@abs(claim.value), @abs(source.value));
    const tolerance = coarse / 2 + scale * 1e-9 + 1e-12;
    return @abs(claim.value - source.value) <= tolerance;
}

/// 判断相符时用的精度：一百以内的整数不带“约”一类字样时按精确数看（“30 帧”不能是 25 帧四舍五入来的），
/// 更大的整数末尾的零才当作取整（“300 人”可以是 286 人）。
fn effectivePrecision(n: Number) f64 {
    if (!n.approx and n.precision > 1 and @abs(n.value) < 100) return 1;
    return n.precision;
}

/// 把一个直接给出的数值（例如图表数据点）当作“声称的数字”。精度按它最短的十进制写法推算：
/// 1.2 → 0.1，12000 → 1000，11846 → 1。
pub fn fromValue(value: f64, kind: Kind) Number {
    return .{ .value = value, .kind = kind, .precision = precisionOf(value), .approx = false, .start = 0, .end = 0 };
}

pub const Scale = struct { factor: f64, kind: Kind };

/// 图表单位里的倍数与种类：“万人” → 10000，“亿美元” → 10^8，“%” → 百分数，“million” → 10^6，
/// “千克”“兆瓦”“米”这类计量单位 → 1。认不出的按 1 与普通数处理。
pub fn unitScale(unit: []const u8) Scale {
    const plain: Scale = .{ .factor = 1, .kind = .plain };
    const t = std.mem.trim(u8, unit, " \t");
    var buf: [256]u8 = undefined;
    if (t.len + 1 > buf.len) return plain;
    buf[0] = '1';
    @memcpy(buf[1 .. 1 + t.len], t);
    const s = scanAt(buf[0 .. 1 + t.len], 0) orelse return plain;
    const n = s.number orelse return plain;
    if (n.value <= 0) return plain;
    return .{ .factor = n.value, .kind = n.kind };
}

// ───────────────────────── 字符分类 ─────────────────────────

const Item = utf8.Iter.Item;

fn decodeAt(text: []const u8, pos: usize) ?Item {
    var it: utf8.Iter = .{ .s = text, .i = pos };
    return it.next();
}

fn prevItem(text: []const u8, pos: usize) ?Item {
    if (pos == 0) return null;
    var s = pos - 1;
    var n: usize = 0;
    while (s > 0 and n < 3 and (text[s] & 0xC0) == 0x80) : (n += 1) s -= 1;
    return decodeAt(text, s);
}

fn asciiDigit(cp: u21) ?u8 {
    if (cp >= '0' and cp <= '9') return @intCast(cp - '0');
    if (cp >= 0xFF10 and cp <= 0xFF19) return @intCast(cp - 0xFF10);
    return null;
}

fn hanDigit(cp: u21) ?u8 {
    return switch (cp) {
        '零', '〇' => 0,
        '一', '壹' => 1,
        '二', '贰', '貳', '两', '兩' => 2,
        '三', '叁', '參' => 3,
        '四', '肆' => 4,
        '五', '伍' => 5,
        '六', '陆', '陸' => 6,
        '七', '柒' => 7,
        '八', '捌' => 8,
        '九', '玖' => 9,
        else => null,
    };
}

fn isLiang(cp: u21) bool {
    return cp == '两' or cp == '兩';
}

fn smallUnit(cp: u21) ?f64 {
    return switch (cp) {
        '十', '拾', '십' => 10,
        '百', '佰', '백' => 100,
        '千', '仟', '천' => 1000,
        else => null,
    };
}

fn bigUnit(cp: u21) ?f64 {
    return switch (cp) {
        '万', '萬', '만' => 1e4,
        '亿', '億', '억' => 1e8,
        '兆', '조' => 1e12,
        else => null,
    };
}

fn isHangul(cp: u21) bool {
    return cp >= 0xAC00 and cp <= 0xD7A3;
}

/// 汉字数字或汉字数位（不含韩文）。
fn isHanNumeral(cp: u21) bool {
    if (isHangul(cp)) return false;
    return hanDigit(cp) != null or smallUnit(cp) != null or bigUnit(cp) != null;
}

fn isAsciiLetter(cp: u21) bool {
    return cp < 0x80 and std.ascii.isAlphabetic(@intCast(cp));
}

fn startsAt(text: []const u8, pos: usize, word: []const u8) bool {
    return pos <= text.len and std.mem.startsWith(u8, text[pos..], word);
}

/// 在 pos 处匹配词表里的某个词，返回词尾位置。
fn matchAny(text: []const u8, pos: usize, words: []const []const u8) ?usize {
    for (words) |w| {
        if (startsAt(text, pos, w)) return pos + w.len;
    }
    return null;
}

fn skipSpaces(text: []const u8, pos: usize) usize {
    var p = pos;
    while (decodeAt(text, p)) |c| {
        if (!utf8.isSpace(c.cp)) break;
        p = c.end;
    }
    return p;
}

fn pow10(n: usize) f64 {
    return std.math.pow(f64, 10, @floatFromInt(n));
}

// ───────────────────────── 词表 ─────────────────────────

/// 量词与计量单位：单个汉字数字后面跟着这些才算数字。
const measure_words = [_][]const u8{
    // 货币
    "美元",
    "日元",
    "欧元",
    "英镑",
    "港元",
    "港币",
    "韩元",
    "卢布",
    "人民币",
    "元",
    "块",
    "角",
    "円",
    "ドル",
    "원",
    "달러",
    // 时间
    "世纪",
    "年",
    "月",
    "日",
    "天",
    "号",
    "周",
    "星期",
    "小时",
    "分钟",
    "秒",
    "季度",
    "歳",
    "岁",
    "년",
    // 计量
    "公里",
    "千米",
    "米",
    "厘米",
    "毫米",
    "公斤",
    "千克",
    "克",
    "吨",
    "斤",
    "毫升",
    "升",
    "亩",
    "公顷",
    "平方",
    "立方",
    "摄氏度",
    "度",
    "英里",
    "英尺",
    "海里",
    "桶",
    "千瓦",
    "兆瓦",
    "兆赫",
    "瓦",
    "倍",
    // 量词
    "个",
    "個",
    "位",
    "名",
    "人",
    "口",
    "户",
    "家",
    "所",
    "座",
    "栋",
    "间",
    "层",
    "台",
    "部",
    "辆",
    "架",
    "艘",
    "列",
    "只",
    "头",
    "匹",
    "条",
    "件",
    "项",
    "份",
    "张",
    "本",
    "册",
    "篇",
    "首",
    "句",
    "页",
    "期",
    "届",
    "次",
    "回",
    "场",
    "轮",
    "批",
    "种",
    "类",
    "宗",
    "例",
    "单",
    "套",
    "对",
    "双",
    "支",
    "枚",
    "颗",
    "粒",
    "根",
    "片",
    "国",
    "省",
    "市",
    "县",
    "区",
    "州",
    "村",
    "镇",
    "队",
    "组",
    "股",
    "票",
    "席",
    "社",
    "幅",
    "盘",
    "局",
    "集",
    "章",
    "节",
    "课",
    "门",
    "代",
    "명",
    "개",
    "건",
};

/// 量词表里“一部分”这类其实不是计数的词。
const measure_exclusions = [_][]const u8{ "部分", "回事", "家人", "代人" };

/// 阿拉伯数字后面的“千”若接这些，是“千克、千米”的千，不当数位（“3千米” = 3 千米）。
const kilo_units = [_][]const u8{ "克", "米", "瓦", "卡", "焦", "帕", "赫", "字节", "伏", "比特" };
/// “兆瓦、兆赫”里的“兆”是“百万”的意思，不当数位。
const mega_units = [_][]const u8{ "瓦", "赫", "字节", "帕", "欧", "比特", "焦", "伏" };

const percent_signs = [_][]const u8{ "%", "％", " %", "パーセント", "퍼센트", " percent", "percent", " per cent" };
const percentage_points = [_][]const u8{ "个百分点", "個百分點", "百分点", "百分點" };
/// “300多”“十几”“1万余”：数值在写出的数与再加一个末位单位之间。
const more_suffixes = [_][]const u8{ "多", "余", "餘", "几", "幾", "여" };
const date_units = [_][]const u8{ "月", "日", "号", "號", "时", "時" };

const approx_prefixes = [_][]const u8{
    "大约",
    "约莫",
    "约为",
    "约有",
    "约合",
    "约",
    "約",
    "将近",
    "將近",
    "接近",
    "近",
    "超过",
    "超過",
    "逾",
    "多达",
    "不到",
    "不足",
    "大概",
    "差不多",
    "数",
    "數",
    "およそ",
    "약",
    "超",
};
const approx_prefixes_en = [_][]const u8{ "about", "around", "nearly", "over", "more than", "approximately", "roughly", "almost", "some" };
const approx_suffixes = [_][]const u8{ "左右", "上下", "以上", "开外", "開外", "出头", "出頭", "前后", "前後", "程度", "ほど", "近く", "이상", "가량", "정도" };

const EnglishScale = struct { word: []const u8, factor: f64 };
const english_scales = [_]EnglishScale{
    .{ .word = "thousand", .factor = 1e3 },
    .{ .word = "million", .factor = 1e6 },
    .{ .word = "billion", .factor = 1e9 },
    .{ .word = "trillion", .factor = 1e12 },
    .{ .word = "bn", .factor = 1e9 },
};

const FracPrefix = struct { word: []const u8, factor: f64 };
const frac_prefixes = [_]FracPrefix{
    .{ .word = "百分之", .factor = 1 },
    .{ .word = "千分之", .factor = 0.1 },
};

// ───────────────────────── 阿拉伯数字 ─────────────────────────

const Arabic = struct { value: f64, precision: f64, end: usize };

/// 读一个阿拉伯数字（含千分位逗号与小数）。整数的精度看末尾的零：“300” → 100。
fn parseArabic(text: []const u8, start: usize) ?Arabic {
    var pos = start;
    var value: f64 = 0;
    var trailing_zeros: usize = 0;
    var ndigits: usize = 0;
    var fullwidth = false;
    while (decodeAt(text, pos)) |c| {
        if (asciiDigit(c.cp)) |d| {
            value = value * 10 + @as(f64, @floatFromInt(d));
            trailing_zeros = if (d == 0) trailing_zeros + 1 else 0;
            ndigits += 1;
            if (c.cp >= 0xFF10) fullwidth = true;
            pos = c.end;
            continue;
        }
        const comma = c.cp == ',' or (c.cp == '，' and fullwidth);
        if (ndigits > 0 and comma and groupOfThree(text, c.end)) {
            pos = c.end;
            continue;
        }
        break;
    }
    if (ndigits == 0) return null;
    var precision: f64 = if (value == 0) 1 else pow10(trailing_zeros);
    if (decodeAt(text, pos)) |c| {
        if (c.cp == '.' or c.cp == '．') {
            var p = c.end;
            var frac: f64 = 0;
            var n: usize = 0;
            while (decodeAt(text, p)) |f| {
                const d = asciiDigit(f.cp) orelse break;
                frac = frac * 10 + @as(f64, @floatFromInt(d));
                n += 1;
                p = f.end;
            }
            if (n > 0) {
                value += frac / pow10(n);
                precision = 1 / pow10(n);
                pos = p;
            }
        }
    }
    return .{ .value = value, .precision = precision, .end = pos };
}

/// 千分位逗号后面必须正好是三位数字。
fn groupOfThree(text: []const u8, pos: usize) bool {
    var p = pos;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const c = decodeAt(text, p) orelse return false;
        if (asciiDigit(c.cp) == null) return false;
        p = c.end;
    }
    if (decodeAt(text, p)) |c| {
        if (asciiDigit(c.cp) != null) return false;
    }
    return true;
}

// ───────────────────────── 数字表达式 ─────────────────────────

const Expr = struct {
    value: f64,
    precision: f64,
    end: usize,
    arabic: bool,
    has_unit: bool,
    /// 汉字数字与汉字数位的个数。
    han_chars: usize,
    /// 含“〇”或“零”。
    has_zero_char: bool,
};

const Last = enum { none, arabic, digit, decimal, small, big };

/// 读一个由阿拉伯数字、汉字数字与数位组成的数。unit_start 允许以“百、千”开头（“百分之百”）。
fn parseExpr(text: []const u8, start: usize, unit_start: bool) ?Expr {
    var pos = start;
    var end = start;
    var total: f64 = 0; // 已用大数位（万、亿、兆）结算的部分
    var last_big: f64 = 0;
    var section: f64 = 0; // 当前大数位以下、已用小数位（十、百、千）结算的部分
    var cur: ?f64 = null; // 还没接数位的数字
    var cur_prec: f64 = 1;
    var prec: f64 = 1; // 已结算部分的末位单位
    var last: Last = .none;
    var prev_unit: f64 = 0; // 紧挨在当前汉字数字前的数位
    var digit_run: usize = 0;
    var last_liang = false;
    var arabic = false;
    var has_unit = false;
    var han_chars: usize = 0;
    var has_zero_char = false;

    while (decodeAt(text, pos)) |c| {
        if (asciiDigit(c.cp) != null) {
            // 阿拉伯数字只能出现在开头、大数位之后，或已有阿拉伯数字时的小数位之后（“3千5百”）。
            const ok = last == .none or last == .big or (last == .small and arabic);
            if (!ok or cur != null) break;
            const a = parseArabic(text, pos) orelse break;
            cur = a.value;
            cur_prec = a.precision;
            arabic = true;
            last = .arabic;
            digit_run = 0;
            pos = a.end;
            end = pos;
            continue;
        }
        if (hanDigit(c.cp)) |d| {
            if (last == .arabic or last == .decimal) break;
            const df: f64 = @floatFromInt(d);
            if (cur) |v| {
                // 连续的汉字数字只出现在纯数字串（“二〇二四”）或“零”之后（“一百零五”）。
                if (last != .digit or isLiang(c.cp) or last_liang or (has_unit and v != 0)) break;
                cur = v * 10 + df;
            } else {
                cur = df;
            }
            if (d == 0) has_zero_char = true;
            last_liang = isLiang(c.cp);
            cur_prec = 1;
            digit_run += 1;
            han_chars += 1;
            last = .digit;
            pos = c.end;
            end = pos;
            continue;
        }
        if ((c.cp == '点' or c.cp == '點') and last == .digit) {
            var p = c.end;
            var frac: f64 = 0;
            var n: usize = 0;
            while (decodeAt(text, p)) |f| {
                const d = hanDigit(f.cp) orelse break;
                if (isLiang(f.cp)) break;
                frac = frac * 10 + @as(f64, @floatFromInt(d));
                n += 1;
                p = f.end;
            }
            if (n == 0) break;
            // “两点三十分”是钟点，不是小数。
            if (decodeAt(text, p)) |f| {
                if (smallUnit(f.cp) != null) break;
            }
            cur = cur.? + frac / pow10(n);
            cur_prec = 1 / pow10(n);
            han_chars += 1 + n;
            last = .decimal;
            pos = p;
            end = p;
            continue;
        }
        if (smallUnit(c.cp)) |u| {
            const korean = isHangul(c.cp);
            if (last == .decimal) break;
            if (cur == null) {
                // 不带数字的数位只能开头，且只能是“十”（十二、十万），或调用方允许（百分之百）。
                if (korean or last != .none) break;
                if (!(u == 10 or unit_start)) break;
            }
            if ((c.cp == '千' or c.cp == '천') and last == .arabic and matchAny(text, c.end, &kilo_units) != null) break;
            section += (cur orelse 1) * u;
            prec = cur_prec * u;
            cur = null;
            cur_prec = 1;
            prev_unit = u;
            has_unit = true;
            if (!korean) han_chars += 1;
            last = .small;
            digit_run = 0;
            pos = c.end;
            end = pos;
            continue;
        }
        if (bigUnit(c.cp)) |u| {
            if (last == .none) break;
            if (c.cp == '兆' and matchAny(text, c.end, &mega_units) != null) break;
            const korean = isHangul(c.cp);
            const pending = cur != null or last == .small;
            if (pending) {
                const v = section + (cur orelse 0);
                const p = if (cur != null) cur_prec else prec;
                if (last_big != 0 and u > last_big) {
                    total = (total + v) * u;
                } else {
                    total += v * u;
                }
                prec = p * u;
            } else if (last == .big and u > last_big) {
                // “1.2万亿”：万后面再接亿
                total *= u;
                prec *= u;
            } else break;
            last_big = u;
            section = 0;
            cur = null;
            cur_prec = 1;
            prev_unit = u;
            has_unit = true;
            if (!korean) han_chars += 1;
            last = .big;
            digit_run = 0;
            pos = c.end;
            end = pos;
            // 韩文写法常在大数位后空一格：“1조 2000억”。只在后面确实是“数字 + 更小的大数位”时跨过空格。
            if (korean) {
                const p = skipSpaces(text, pos);
                if (p != pos) {
                    if (parseArabic(text, p)) |a| {
                        if (decodeAt(text, a.end)) |nu| {
                            if (isHangul(nu.cp)) {
                                if (bigUnit(nu.cp)) |nf| {
                                    if (nf < u) pos = p;
                                }
                            }
                        }
                    }
                }
            }
            continue;
        }
        break;
    }
    if (last == .none) return null;

    var tail = cur;
    var tail_prec = cur_prec;
    // 口语省略：“一万二” = 12000，“三百五” = 350（数位后面只跟一个汉字数字）。
    if (last == .digit and digit_run == 1 and prev_unit >= 100) {
        if (cur) |v| {
            tail = v * prev_unit / 10;
            tail_prec = prev_unit / 10;
        }
    }
    return .{
        .value = total + section + (tail orelse 0),
        .precision = if (tail != null) tail_prec else prec,
        .end = end,
        .arabic = arabic,
        .has_unit = has_unit,
        .han_chars = han_chars,
        .has_zero_char = has_zero_char,
    };
}

// ───────────────────────── 在某处识别一个数字 ─────────────────────────

const Scan = struct { number: ?Number, next: usize };

fn approxBefore(text: []const u8, pos: usize) bool {
    var p = pos;
    while (prevItem(text, p)) |c| {
        if (!utf8.isSpace(c.cp) or c.end != p) break;
        p = c.start;
    }
    const head = text[0..p];
    for (approx_prefixes) |w| {
        if (std.mem.endsWith(u8, head, w)) return true;
    }
    for (approx_prefixes_en) |w| {
        if (head.len < w.len) continue;
        if (!std.ascii.eqlIgnoreCase(head[head.len - w.len ..], w)) continue;
        if (head.len == w.len or !std.ascii.isAlphabetic(head[head.len - w.len - 1])) return true;
    }
    return false;
}

fn approxAfter(text: []const u8, pos: usize) bool {
    return matchAny(text, skipSpaces(text, pos), &approx_suffixes) != null;
}

fn ordinalBefore(text: []const u8, pos: usize) bool {
    return std.mem.endsWith(u8, text[0..pos], "第");
}

fn englishScale(text: []const u8, pos: usize) ?struct { factor: f64, end: usize } {
    var q = pos;
    if (q < text.len and text[q] == ' ') q += 1;
    for (english_scales) |s| {
        if (!std.ascii.startsWithIgnoreCase(text[q..], s.word)) continue;
        const e = q + s.word.len;
        if (e < text.len and std.ascii.isAlphabetic(text[e])) continue;
        return .{ .factor = s.factor, .end = e };
    }
    return null;
}

/// 跳过一串阿拉伯数字（含小数点与逗号）。
fn skipArabicRun(text: []const u8, pos: usize) usize {
    var p = pos;
    while (decodeAt(text, p)) |c| {
        if (asciiDigit(c.cp) == null and c.cp != '.' and c.cp != ',') break;
        p = c.end;
    }
    return p;
}

fn skipHanRun(text: []const u8, pos: usize) usize {
    var p = pos;
    while (decodeAt(text, p)) |c| {
        if (!isHanNumeral(c.cp)) break;
        p = c.end;
    }
    return p;
}

/// 在 pos 处试着识别一个数字。返回 null 表示这里不是数字的开头；
/// number 为 null 表示读到了一串数字字符但不算数字（next 指向它后面）。
fn scanAt(text: []const u8, pos: usize) ?Scan {
    for (frac_prefixes) |fp| {
        if (!startsAt(text, pos, fp.word)) continue;
        const e = parseExpr(text, pos + fp.word.len, true) orelse return null;
        const n: Number = .{
            .value = e.value * fp.factor,
            .kind = .percent,
            .precision = e.precision * fp.factor,
            .approx = approxBefore(text, pos) or approxAfter(text, e.end),
            .start = pos,
            .end = e.end,
        };
        return .{ .number = n, .next = n.end };
    }

    const c = decodeAt(text, pos) orelse return null;
    const is_arabic = asciiDigit(c.cp) != null;
    const is_han = hanDigit(c.cp) != null or c.cp == '十' or c.cp == '拾';
    if (!is_arabic and !is_han) return null;
    if (prevItem(text, pos)) |prev| {
        if (is_arabic and (isAsciiLetter(prev.cp) or prev.cp == '.' or prev.cp == '_'))
            return .{ .number = null, .next = skipArabicRun(text, pos) };
        // 前面是没能读成数字的汉字数字（“千万一”“万一”），整串跳过。
        if (is_han and isHanNumeral(prev.cp))
            return .{ .number = null, .next = skipHanRun(text, pos) };
    }

    const e = parseExpr(text, pos, false) orelse return null;
    var n: Number = .{ .value = e.value, .kind = .plain, .precision = e.precision, .approx = false, .start = pos, .end = e.end };
    var accepted = e.arabic;
    var p = e.end;

    if (e.arabic and !e.has_unit) {
        if (englishScale(text, p)) |s| {
            n.value *= s.factor;
            n.precision *= s.factor;
            p = s.end;
            n.end = p;
        }
    }

    // 百分数与“割”
    if (matchAny(text, p, &percent_signs)) |q| {
        n.kind = .percent;
        p = q;
        n.end = q;
        accepted = true;
    } else if (startsAt(text, p, "‰")) {
        n.kind = .percent;
        n.value *= 0.1;
        n.precision *= 0.1;
        p += "‰".len;
        n.end = p;
        accepted = true;
    } else if (matchAny(text, p, &percentage_points)) |q| {
        n.kind = .percent;
        p = q;
        n.end = q;
        accepted = true;
    } else if (startsAt(text, p, "割")) {
        n.kind = .percent;
        n.value *= 10;
        n.precision *= 10;
        p += "割".len;
        n.end = p;
        accepted = true;
        // “三割五分” = 35%
        if (decodeAt(text, p)) |d| {
            const dv = asciiDigit(d.cp) orelse hanDigit(d.cp);
            if (dv) |v| {
                if (startsAt(text, d.end, "分")) {
                    n.value += @as(f64, @floatFromInt(v));
                    n.precision = 1;
                    p = d.end + "分".len;
                    n.end = p;
                }
            }
        }
    }

    if (n.kind == .plain) {
        // 年份与日期是确数：“2000年”不与“2024年”相符，“20日”不与“23日”相符。
        const integral = n.value == @floor(n.value);
        if ((startsAt(text, p, "年") and integral and n.value >= 1000 and n.value < 3000) or
            matchAny(text, p, &date_units) != null)
        {
            n.precision = 1;
        }
        if (matchAny(text, p, &more_suffixes)) |q| {
            n.value += n.precision / 2;
            n.approx = true;
            p = q;
            n.end = q;
            // “300多万”“十几亿”
            if (decodeAt(text, p)) |u| {
                if (bigUnit(u.cp)) |f| {
                    n.value *= f;
                    n.precision *= f;
                    p = u.end;
                    n.end = p;
                }
            }
        } else if (startsAt(text, p, "来")) {
            // “十来个”：约数，数值不变
            n.approx = true;
            p += "来".len;
        }
    }

    const m = if (matchAny(text, p, &measure_exclusions) == null) matchAny(text, p, &measure_words) else null;
    if (!accepted) {
        if (m != null) {
            accepted = true;
        } else if (e.has_unit and e.han_chars >= 2) {
            accepted = true; // 三十五、一千二百
        } else if (e.has_zero_char and e.han_chars >= 3) {
            accepted = true; // 二〇二四
        }
    }
    if (approxBefore(text, pos) or approxAfter(text, p)) n.approx = true;
    if (m) |q| {
        if (approxAfter(text, q)) n.approx = true;
    }
    if (ordinalBefore(text, pos)) accepted = false;
    return .{ .number = if (accepted) n else null, .next = @max(n.end, e.end) };
}

fn precisionOf(value: f64) f64 {
    if (!std.math.isFinite(value) or value == 0) return 1;
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{@abs(value)}) catch return 1;
    if (std.mem.indexOfScalar(u8, s, 'e') != null) return 1;
    if (std.mem.indexOfScalar(u8, s, '.')) |dot| return 1 / pow10(s.len - dot - 1);
    var zeros: usize = 0;
    var i = s.len;
    while (i > 1 and s[i - 1] == '0') : (i -= 1) zeros += 1;
    return pow10(zeros);
}

// ───────────────────────── 测试 ─────────────────────────

const testing = std.testing;

fn near(a: f64, b: f64) bool {
    return @abs(a - b) <= 1e-9 * @max(@abs(a), @abs(b)) + 1e-12;
}

fn expectNear(expected: f64, actual: f64) !void {
    if (!near(expected, actual)) {
        std.debug.print("期望 {d}，实际 {d}\n", .{ expected, actual });
        return error.TestExpectedEqual;
    }
}

/// 文字里应当正好有一个数字，并且数值、种类、精度如期。
fn expectOne(text: []const u8, value: f64, kind: Kind, precision: f64) !Number {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), text);
    if (ns.len != 1) {
        std.debug.print("“{s}”里找到 {d} 个数字\n", .{ text, ns.len });
        for (ns) |n| std.debug.print("  {s} = {d}\n", .{ text[n.start..n.end], n.value });
        return error.TestUnexpectedResult;
    }
    try expectNear(value, ns[0].value);
    try testing.expectEqual(kind, ns[0].kind);
    try expectNear(precision, ns[0].precision);
    return ns[0];
}

fn expectNone(text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), text);
    if (ns.len != 0) {
        std.debug.print("“{s}”里不该有数字，却找到：\n", .{text});
        for (ns) |n| std.debug.print("  {s} = {d}\n", .{ text[n.start..n.end], n.value });
        return error.TestUnexpectedResult;
    }
}

fn first(arena: std.mem.Allocator, text: []const u8) !Number {
    const ns = try extract(arena, text);
    if (ns.len == 0) return error.TestUnexpectedResult;
    return ns[0];
}

fn agreeText(claim: []const u8, source: []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return agree(try first(arena, claim), try first(arena, source));
}

test "阿拉伯数字：整数、千分位、小数" {
    _ = try expectOne("15", 15, .plain, 1);
    _ = try expectOne("共300人", 300, .plain, 100);
    _ = try expectOne("12,846家", 12846, .plain, 1);
    _ = try expectOne("1,000,000", 1e6, .plain, 1e6);
    _ = try expectOne("增长3.5", 3.5, .plain, 0.1);
    _ = try expectOne("3.50", 3.5, .plain, 0.01);
    _ = try expectOne("0", 0, .plain, 1);
    _ = try expectOne("0.07", 0.07, .plain, 0.01);
}

test "阿拉伯数字：全角" {
    _ = try expectOne("１２３人", 123, .plain, 1);
    _ = try expectOne("３．５％", 3.5, .percent, 0.1);
    _ = try expectOne("１２，８４６", 12846, .plain, 1);
}

test "逗号不是千分位时分开算" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), "1,2,3 和 2019,2020");
    try testing.expectEqual(@as(usize, 5), ns.len);
    try expectNear(2019, ns[3].value);
    try expectNear(2020, ns[4].value);
}

test "阿拉伯数字与数位混合" {
    _ = try expectOne("1.2万", 12000, .plain, 1000);
    _ = try expectOne("1.2万亿元", 1.2e12, .plain, 1e11);
    _ = try expectOne("3万5千", 35000, .plain, 1000);
    _ = try expectOne("3亿5000万", 3.5e8, .plain, 1e7);
    _ = try expectOne("3百万", 3e6, .plain, 1e6);
    _ = try expectOne("5千万", 5e7, .plain, 1e7);
    _ = try expectOne("1.5千", 1500, .plain, 100);
    _ = try expectOne("12.3亿美元", 1.23e9, .plain, 1e7);
}

test "汉字数字：组合" {
    _ = try expectOne("三十五", 35, .plain, 1);
    _ = try expectOne("一千二百", 1200, .plain, 100);
    _ = try expectOne("十二万五千", 125000, .plain, 1000);
    _ = try expectOne("一百零五", 105, .plain, 1);
    _ = try expectOne("一千零五十", 1050, .plain, 10);
    _ = try expectOne("十二亿三千四百万", 1.234e9, .plain, 1e6);
    _ = try expectOne("两万", 20000, .plain, 10000);
    _ = try expectOne("十一", 11, .plain, 1);
    _ = try expectOne("二十", 20, .plain, 10);
    _ = try expectOne("壹佰贰拾", 120, .plain, 10);
}

test "汉字数字：数字串、小数与口语省略" {
    _ = try expectOne("二〇二四年", 2024, .plain, 1);
    _ = try expectOne("一九九八年", 1998, .plain, 1);
    _ = try expectOne("三点五万", 35000, .plain, 1000);
    _ = try expectOne("零点五", 0.5, .plain, 0.1);
    _ = try expectOne("一万二", 12000, .plain, 1000);
    _ = try expectOne("三百五", 350, .plain, 10);
    _ = try expectOne("两亿三", 2.3e8, .plain, 1e7);
}

test "汉字数字：单个数字要跟量词" {
    _ = try expectOne("一个人", 1, .plain, 1);
    _ = try expectOne("两国", 2, .plain, 1);
    _ = try expectOne("十年", 10, .plain, 10);
    _ = try expectOne("三次", 3, .plain, 1);
}

test "汉字数字的误判要避开" {
    try expectNone("一些");
    try expectNone("双方意见一致");
    try expectNone("国家统一");
    try expectNone("万一出事");
    try expectNone("十分重要");
    try expectNone("千万不要");
    try expectNone("一带一路");
    try expectNone("三峡工程");
    try expectNone("一部分人");
    try expectNone("三三两两");
    try expectNone("一定");
}

test "钟点里的“点”不当小数点" {
    _ = try expectOne("两点三十分", 30, .plain, 10);
}

test "序数不算数字" {
    try expectNone("第一次");
    try expectNone("第3季度");
    try expectNone("第十二届");
}

test "紧跟拉丁字母的数字不算" {
    try expectNone("G20峰会");
    try expectNone("A320客机");
}

test "日文写法" {
    _ = try expectOne("3億円", 3e8, .plain, 1e8);
    _ = try expectOne("1兆2000億円", 1.2e12, .plain, 1e11);
    _ = try expectOne("三割", 30, .percent, 10);
    _ = try expectOne("3割5分", 35, .percent, 1);
    const n = try expectOne("約300人", 300, .plain, 100);
    try testing.expect(n.approx);
}

test "兆按 10^12，兆瓦里的兆不是数位" {
    _ = try expectOne("2兆元", 2e12, .plain, 1e12);
    _ = try expectOne("300兆瓦", 300, .plain, 100);
    _ = try expectOne("3千米", 3, .plain, 1);
    _ = try expectOne("三千米", 3000, .plain, 1000);
}

test "韩文写法" {
    _ = try expectOne("1조 2000억", 1.2e12, .plain, 1e11);
    _ = try expectOne("1조2000억원", 1.2e12, .plain, 1e11);
    _ = try expectOne("3천억 원", 3e11, .plain, 1e11);
    _ = try expectOne("500만 명", 5e6, .plain, 1e6);
    const n = try expectOne("약 300명", 300, .plain, 100);
    try testing.expect(n.approx);
}

test "韩文：大数位后空格接的不是数位时不并入" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), "1조 2000명");
    try testing.expectEqual(@as(usize, 2), ns.len);
    try expectNear(1e12, ns[0].value);
    try expectNear(2000, ns[1].value);
}

test "英文数位" {
    _ = try expectOne("3.5 billion", 3.5e9, .plain, 1e8);
    _ = try expectOne("12 million people", 1.2e7, .plain, 1e6);
    _ = try expectOne("2 thousand", 2000, .plain, 1000);
    _ = try expectOne("1.2 Trillion", 1.2e12, .plain, 1e11);
    _ = try expectOne("4.5bn", 4.5e9, .plain, 1e8);
    const n = try expectOne("about 300 people", 300, .plain, 100);
    try testing.expect(n.approx);
}

test "百分数的各种写法" {
    _ = try expectOne("3.5%", 3.5, .percent, 0.1);
    _ = try expectOne("3.5％", 3.5, .percent, 0.1);
    _ = try expectOne("百分之三点五", 3.5, .percent, 0.1);
    _ = try expectOne("百分之3.5", 3.5, .percent, 0.1);
    _ = try expectOne("百分之百", 100, .percent, 100);
    _ = try expectOne("百分之二十", 20, .percent, 10);
    _ = try expectOne("下降2个百分点", 2, .percent, 1);
    _ = try expectOne("千分之五", 0.5, .percent, 0.1);
    _ = try expectOne("5‰", 0.5, .percent, 0.1);
    _ = try expectOne("12 percent", 12, .percent, 1);
}

test "约数" {
    var n = try expectOne("约1.2万", 12000, .plain, 1000);
    try testing.expect(n.approx);
    n = try expectOne("近300", 300, .plain, 100);
    try testing.expect(n.approx);
    n = try expectOne("超过1万", 10000, .plain, 10000);
    try testing.expect(n.approx);
    n = try expectOne("100人左右", 100, .plain, 100);
    try testing.expect(n.approx);
    n = try expectOne("300多人", 350, .plain, 100);
    try testing.expect(n.approx);
    n = try expectOne("十几个", 15, .plain, 10);
    try testing.expect(n.approx);
    n = try expectOne("300多万", 3.5e6, .plain, 1e6);
    try testing.expect(n.approx);
    n = try expectOne("1.2万", 12000, .plain, 1000);
    try testing.expect(!n.approx);
}

test "字节区间" {
    const text = "收入约1.2万元，增长3.5%。";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), text);
    try testing.expectEqual(@as(usize, 2), ns.len);
    try testing.expectEqualStrings("1.2万", text[ns[0].start..ns[0].end]);
    try testing.expectEqualStrings("3.5%", text[ns[1].start..ns[1].end]);
}

test "年份与日期是确数" {
    _ = try expectOne("2000年", 2000, .plain, 1);
    _ = try expectOne("20日", 20, .plain, 1);
    _ = try expectOne("10月", 10, .plain, 1);
    _ = try expectOne("300年", 300, .plain, 100);
    try testing.expect(!try agreeText("2000年", "2024年"));
    try testing.expect(try agreeText("2024年", "二〇二四年"));
}

test "相符：四舍五入" {
    try testing.expect(try agreeText("约1.2万", "11,846"));
    try testing.expect(!try agreeText("1.3万", "11,846"));
    try testing.expect(try agreeText("12,000", "11,846"));
    try testing.expect(try agreeText("300", "286"));
    try testing.expect(!try agreeText("30帧", "25帧"));
    try testing.expect(!try agreeText("25帧", "30帧"));
    try testing.expect(try agreeText("约30人", "25人"));
    try testing.expect(!try agreeText("15", "16"));
    try testing.expect(try agreeText("3.5%", "3.54%"));
    try testing.expect(!try agreeText("3.5%", "3.6%"));
    try testing.expect(try agreeText("1.2万亿", "1.2 trillion"));
    try testing.expect(try agreeText("1조 2000억", "1.2万亿"));
    try testing.expect(try agreeText("3.5 billion", "35亿"));
    try testing.expect(try agreeText("300多人", "326人"));
    try testing.expect(!try agreeText("300多人", "286人"));
    try testing.expect(try agreeText("三割", "30%"));
    try testing.expect(try agreeText("百分之三点五", "3.5%"));
}

test "相符：百分数与普通数不混" {
    try testing.expect(!try agreeText("3.5%", "3.5"));
    try testing.expect(!try agreeText("30", "三割"));
    try testing.expect(try agreeText("2个百分点", "2%"));
}

test "fromValue 的精度" {
    try expectNear(0.1, fromValue(1.2, .plain).precision);
    try expectNear(1000, fromValue(12000, .plain).precision);
    try expectNear(1, fromValue(11846, .plain).precision);
    try expectNear(1, fromValue(0, .plain).precision);
    try expectNear(0.01, fromValue(-3.25, .percent).precision);
}

test "unitScale" {
    try expectNear(1e4, unitScale("万人").factor);
    try expectNear(1e8, unitScale("亿美元").factor);
    try expectNear(1e12, unitScale("万亿元").factor);
    try expectNear(1e6, unitScale("million").factor);
    try testing.expectEqual(Kind.percent, unitScale("%").kind);
    try expectNear(1, unitScale("%").factor);
    try expectNear(1, unitScale("千克").factor);
    try expectNear(1, unitScale("兆瓦").factor);
    try expectNear(1, unitScale("米").factor);
    try expectNear(1, unitScale("").factor);
}

test "混排长句" {
    const text = "2023年日本GDP约为4.2兆美元，比上年下降百分之一点二，人口约1.24億人。";
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), text);
    try testing.expectEqual(@as(usize, 4), ns.len);
    try expectNear(2023, ns[0].value);
    try expectNear(4.2e12, ns[1].value);
    try testing.expectEqual(Kind.percent, ns[2].kind);
    try expectNear(1.2, ns[2].value);
    try expectNear(1.24e8, ns[3].value);
    try testing.expect(ns[3].approx);
}
