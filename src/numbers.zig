//! 数字换算（需求 G3、O1、O2）。
//!
//! 从中文、日文、韩文、英文与俄文等混排的文字里找出数字，换算成数值，记下原文写法的精度与计量单位，
//! 供出处检查比较“声称的数字”与“原文的数字”是否相符（允许四舍五入，单位先换算到基本单位）。
//!
//! 能处理的写法：
//! - 阿拉伯数字：千分位逗号（12,846）、小数（3.5）、全角数字（１２３、３．５）；按原文的写法（O2，见 Style）
//!   读俄文等的小数逗号与千位空格（35,6；1 200），德文、法文等的千位点（1.200,5）；各种写法都认不换行空格
//!   与窄空格分的千位（1 200）；
//! - 汉字数字：零〇一二两三四五六七八九十百千万亿，大写的壹贰叁……拾佰仟，以及组合
//!   （三十五、一千二百、十二万五千、一百零五、二〇二四、三点五）与口语省略（一万二 = 12000）；
//! - 阿拉伯数字与数位混合：1.2万亿、3万5千、3亿5000万、3百万；
//! - 大数位：万、萬、亿、億、兆（中文与日文都按 10^12）、만、억、조（韩文，可带空格：“1조 2000억”），
//!   韩文的천、백、십只跟在阿拉伯数字后面算数位（“3천억”）；
//! - 英文数位：thousand、million、billion、trillion 与缩写 bn、bln、mn、mln、tn、trn，货币符号后的 m、b、k
//!   （“$4m”）；拼写出来的数后面跟数位或 percent 时也算（“ten billion”“twenty-five million”）；
//! - 俄文数位：тыс.、млн、млрд、трлн 与全拼（тысяч、миллионов、миллиардов……）；德文 Mio.、Mrd.、Milliarden；
//! - 百分数：%、％、‰、百分之X、千分之X、X个百分点、日文的“割”（三割 = 30%，3割5分 = 35%）、percent、процент；
//! - 计量单位（O1）：功率、电量、体积、质量、长度、面积的中、英、俄写法（见 unit_defs），记下量纲与换算到
//!   基本单位（瓦、瓦时、立方米、千克、米、平方米）的倍数；货币记下币种，比较时只换数级、不换币种；
//! - 外文的月份（O2）：英文、俄文的月名紧挨着日或年时算作月份数（“December 9”“June 2024”“9 декабря”
//!   “в октябре 2026” → 12、6、12、10），与中文的“12月”比较；
//! - 范围（O2）：“10—11 млрд м³”“105–123 percent”“between 105 and 123 percent”“3000至3500公里”里，
//!   前一端没写的数级、单位与百分号按后一端补上，两端各自比较；
//! - 约数：前面有“约、近、超过、略超、逾、不到”等或后面有“左右、上下、以上”等的记为约数（规则见 agree）；
//!   “300多”“十几”“1万余”表示“写出的数”到“再加一个末位单位”之间，取中点（350、15、15000），
//!   精度仍是末位单位，所以 300 到 400 之间都算相符。
//!
//! 误判的避开：单个汉字数字后面没有量词或单位时不算数字（“一些”“一致”“统一”“万一”“十分”
//! “千万不要”“一带一路”“三峡”）；带“第”的序数不算数字（“第一次”“第3季度”）；
//! 紧跟在拉丁或西里尔字母后面的数字不算（“G20”“A320”）。换算不了的直接跳过，不报错。

const std = @import("std");
const utf8 = @import("utf8.zig");

pub const Kind = enum { plain, percent };

/// 计量单位的量纲（O1）。none 表示没有单位或认不出（人、家、个这类量词也算 none）。
pub const Dim = enum { none, power, energy, volume, mass, length, area, currency };

pub const Number = struct {
    /// 换算后的数值（含数级，不含单位）；百分数存百分之几（3.5% → 3.5，三割 → 30）。
    /// “360万千瓦”是 3600000（单位千瓦另记在 dim、factor 里）。
    value: f64,
    kind: Kind,
    /// 原文写法的精度：最后一位有效数字的单位（“1.2万” → 1000，“300” → 100，“15” → 1，“3.5%” → 0.1）。
    precision: f64,
    /// 前面有“约、近、超过、逾、略超、不到”一类，或后面有“多、余、上下、左右、以上”一类。
    approx: bool,
    /// 在原文里的字节区间（不含前面的“约”与后面的量词、计量单位；含百分号与英文数位）。
    start: usize,
    end: usize,
    /// 数字本身（数字、数级、“多”“余”）的结尾；百分数时是百分号之前。
    num_end: usize = 0,
    /// 连同计量单位在内的结尾（没有计量单位时等于 end）。
    unit_end: usize = 0,
    /// 计量单位的量纲与换算到基本单位的倍数（“千瓦” → 功率、1000；“bcm” → 体积、10^9）。货币的倍数为 1。
    dim: Dim = .none,
    factor: f64 = 1,
    /// 币种代码（USD、EUR、CNY……），只在 dim 为 currency 时有。
    currency: []const u8 = "",
    /// 末尾数级的倍数（“11亿” → 10^8，“11 млрд” → 10^9，“1.2万亿” → 10^12；没有时为 1）：范围前一端补数级用。
    scale: f64 = 1,

    /// 换算到基本单位的值（没有单位时就是 value）。
    pub fn base(n: Number) f64 {
        return n.value * n.factor;
    }
};

/// 数字的写法（O2）：小数点与千位分隔符因语言而异。
pub const Style = enum {
    /// 小数点“.”，千位逗号“,”：中文、日文、韩文、英文。
    point,
    /// 小数逗号“,”（点也当小数点），千位用空格：俄文等西里尔文字。
    comma,
    /// 小数逗号“,”，千位用点或空格：德文、法文、西班牙文、意大利文等。
    comma_dot,
};

/// 从一段文字里找出全部数字，按出现顺序排列。写法按文字本身判断（见 detectStyle）。
pub fn extract(arena: std.mem.Allocator, text: []const u8) ![]Number {
    return extractStyled(arena, text, detectStyle(text) orelse .point);
}

/// 同 extract，但写法由调用方给出（例如短片段按整篇原文的语言读）。
pub fn extractStyled(arena: std.mem.Allocator, text: []const u8, style: Style) ![]Number {
    var out: std.ArrayList(Number) = .empty;
    var pos: usize = 0;
    while (pos < text.len) {
        const c = decodeAt(text, pos) orelse break;
        if (scanAt(text, pos, style)) |s| {
            if (s.number) |n| try out.append(arena, n);
            if (s.next > pos) {
                pos = s.next;
                continue;
            }
        }
        pos = c.end;
    }
    inheritRanges(text, out.items);
    return out.toOwnedSlice(arena);
}

/// 按文字本身判断写法：西里尔字母最多时按俄文（小数逗号）；拉丁字母最多时看常用虚词更像英文
/// 还是德、法、西、意等文（小数逗号、千位点）；汉字、假名、韩文最多时按中文（小数点）。
/// 没有字母时返回 null。只看前 20000 字节。
pub fn detectStyle(text: []const u8) ?Style {
    const head = text[0..@min(text.len, 20000)];
    var cyr: usize = 0;
    var lat: usize = 0;
    var cjk: usize = 0;
    var it = utf8.iter(head);
    while (it.next()) |c| {
        if (isCyrillic(c.cp)) {
            cyr += 1;
        } else if (isLatinLetter(c.cp)) {
            lat += 1;
        } else if (isCjkChar(c.cp)) {
            cjk += 1;
        }
    }
    if (cyr == 0 and lat == 0 and cjk == 0) return null;
    if (cyr > lat and cyr > cjk) return .comma;
    if (lat > cjk and lat >= cyr) {
        return if (wordScore(head, &european_words) > wordScore(head, &english_words)) .comma_dot else .point;
    }
    return .point;
}

/// 声称的数字与原文的数字是否相符：
/// - 种类（普通数、百分数）必须相同；
/// - 两边都有计量单位时量纲必须相同（功率不能对电量），货币还要币种相同（美元不能对欧元），
///   先换算到基本单位再比较（“360万千瓦”对“3,600 MW”）；只有一边有单位时按写出的数比较；
/// - 允许四舍五入：按两者中较粗的精度的一半判断（精度也换算到基本单位）。一百以内的整数不带修饰词时
///   按精确数看；带“约、近、超过、略超、逾、不到、上下、左右、多、余”一类修饰词（approx）时按写出的末位取整，
///   不分方向（“近50%”是 45% 到 55%，“略超100亿”是 50 亿到 150 亿之间按百亿取整）。
pub fn agree(claim: Number, source: Number) bool {
    if (claim.kind != source.kind) return false;
    if (!sameUnit(claim, source)) return false;
    const both = claim.dim != .none and source.dim != .none;
    const cf: f64 = if (both) claim.factor else 1;
    const sf: f64 = if (both) source.factor else 1;
    const coarse = @max(effectivePrecision(claim) * cf, effectivePrecision(source) * sf);
    const a = claim.value * cf;
    const b = source.value * sf;
    const scale = @max(@abs(a), @abs(b));
    const tolerance = coarse / 2 + scale * 1e-9 + 1e-12;
    return @abs(a - b) <= tolerance;
}

/// 两个数的单位能不能比较：两边都有计量单位时量纲要相同，货币还要币种相同；有一边没有单位时可以比较。
pub fn sameUnit(a: Number, b: Number) bool {
    if (a.dim == .none or b.dim == .none) return true;
    if (a.dim != b.dim) return false;
    if (a.dim == .currency and a.currency.len > 0 and b.currency.len > 0 and !std.mem.eql(u8, a.currency, b.currency)) return false;
    return true;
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

pub const Scale = struct {
    /// 数级（“万人” → 10^4，“亿立方米” → 10^8）。
    factor: f64,
    kind: Kind,
    /// 计量单位（“亿立方米”的立方米）：量纲、换算到基本单位的倍数、币种。
    dim: Dim = .none,
    unit_factor: f64 = 1,
    currency: []const u8 = "",
};

/// 图表单位里的数级、种类与计量单位：“万人” → 10000，“亿美元” → 10^8、美元，“%” → 百分数，
/// “million” → 10^6，“千克” → 1、质量，“兆瓦” → 1、功率（10^6 瓦），“亿立方米” → 10^8、体积。
/// 认不出的按 1 与普通数处理。
pub fn unitScale(unit: []const u8) Scale {
    const plain: Scale = .{ .factor = 1, .kind = .plain };
    const t = std.mem.trim(u8, unit, " \t");
    var buf: [256]u8 = undefined;
    if (t.len + 1 > buf.len) return plain;
    buf[0] = '1';
    @memcpy(buf[1 .. 1 + t.len], t);
    const s = scanAt(buf[0 .. 1 + t.len], 0, .point) orelse return plain;
    const n = s.number orelse return plain;
    if (n.value <= 0) return plain;
    // 币种代码来自词表（不指向 buf），可以带出去。
    return .{ .factor = n.value, .kind = n.kind, .dim = n.dim, .unit_factor = n.factor, .currency = n.currency };
}

/// 量纲的中文名。
pub fn dimName(dim: Dim) []const u8 {
    return switch (dim) {
        .none => "无单位的数",
        .power => "功率",
        .energy => "电量",
        .volume => "体积",
        .mass => "质量",
        .length => "长度",
        .area => "面积",
        .currency => "金额",
    };
}

pub const DisplayUnit = struct { name: []const u8, factor: f64 };

/// 各量纲在中文稿里常用的单位（给建议时把原文的数换算成它）：千瓦、千瓦时、立方米、吨、公里、平方公里。
pub fn displayUnit(dim: Dim) DisplayUnit {
    return switch (dim) {
        .power => .{ .name = "千瓦", .factor = 1e3 },
        .energy => .{ .name = "千瓦时", .factor = 1e3 },
        .volume => .{ .name = "立方米", .factor = 1 },
        .mass => .{ .name = "吨", .factor = 1e3 },
        .length => .{ .name = "公里", .factor = 1e3 },
        .area => .{ .name = "平方公里", .factor = 1e6 },
        .none, .currency => .{ .name = "", .factor = 1 },
    };
}

/// 币种代码的中文名（认不出的原样返回代码）。
pub fn currencyName(code: []const u8) []const u8 {
    for (currency_names) |c| {
        if (std.mem.eql(u8, c.code, code)) return c.name;
    }
    return code;
}

// ───────────────────────── 数字卡的拆分（B1） ─────────────────────────

/// 数字卡上的值拆成四段，按顺序拼起来等于原文：
/// - prefix：数字前面的文字，通常是修饰词（“约”“近”“略超”“超过”“逾”），可以为空；
/// - number：数字连同数级与范围（“360万”“1.2万亿”“3000至3500”“40亿至50亿”）；
/// - unit：单位（“千瓦”“公里”“%”“美元”“人”“年度”；“亿立方米”的数级“亿”归 number）。数字与单位之间的空格
///   归 unit（“3,600 MW”的 unit 是“ MW”）；
/// - suffix：其余的文字（“以上”“左右”）。
/// 范围两端都带单位时（“105%至123%”“18个月至两年”），unit 取后一端的单位，前一端的单位留在 number 里
/// （number 是“105%至123”，unit 是“%”）：四段都是原文的切片，不改写文字。
/// 带单位的年份照样拆（“2027年度”的 number 是“2027”，unit 是“年度”）。不含数字时返回 null。
pub const Split = struct { prefix: []const u8, number: []const u8, unit: []const u8, suffix: []const u8 };

pub fn splitDisplay(text: []const u8) ?Split {
    const a = firstNumber(text, 0) orelse return null;
    var last = a;
    const ua = displayUnitEnd(text, a);
    if (rangeConnector(text, ua)) |q| {
        if (scanAt(text, q, .point)) |s| {
            if (s.number) |b| {
                if (b.start == q) last = b;
            }
        }
    }
    const ue = displayUnitEnd(text, last);
    return .{
        .prefix = text[0..a.start],
        .number = text[a.start..last.num_end],
        .unit = text[last.num_end..ue],
        .suffix = text[ue..],
    };
}

fn firstNumber(text: []const u8, from: usize) ?Number {
    var pos = from;
    while (pos < text.len) {
        const c = decodeAt(text, pos) orelse break;
        if (scanAt(text, pos, .point)) |s| {
            if (s.number) |n| return n;
            if (s.next > pos) {
                pos = s.next;
                continue;
            }
        }
        pos = c.end;
    }
    return null;
}

/// 显示用的单位结尾：百分号、计量单位、量词（“人”“个月”“年度”），取最长的。
fn displayUnitEnd(text: []const u8, n: Number) usize {
    if (n.kind == .percent) return n.end;
    var best = @max(n.end, n.unit_end);
    const p = skipBlank(text, n.end);
    var longest: usize = 0;
    for (display_words) |w| {
        if (w.len > longest and startsAt(text, p, w)) longest = w.len;
    }
    if (matchAny(text, p, &measure_exclusions) == null) {
        for (measure_words) |w| {
            if (w.len > longest and startsAt(text, p, w)) longest = w.len;
        }
    }
    if (longest > 0) best = @max(best, p + longest);
    return best;
}

/// 显示时当作单位的复合词（量词表之外）。
const display_words = [_][]const u8{ "人次", "年度", "个月", "個月", "架次", "辆次", "人口", "万户" };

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

fn isCyrillic(cp: u21) bool {
    return cp >= 0x0400 and cp <= 0x04FF;
}

/// 拉丁字母（含带变音符号的）。
fn isLatinLetter(cp: u21) bool {
    return isAsciiLetter(cp) or (cp >= 0xC0 and cp <= 0x24F and cp != 0xD7 and cp != 0xF7);
}

/// 拉丁或西里尔字母。
fn isLetter(cp: u21) bool {
    return isLatinLetter(cp) or isCyrillic(cp);
}

fn isCjkChar(cp: u21) bool {
    return utf8.isHan(cp) or (cp >= 0x3040 and cp <= 0x30FF) or isHangul(cp);
}

/// 空白，含不换行空格、窄不换行空格、窄空格与数字空格。
fn isBlankSpace(cp: u21) bool {
    return utf8.isSpace(cp) or cp == 0x202F or cp == 0x2009 or cp == 0x2007;
}

/// 只当千位分隔符用的空格：不换行空格、窄不换行空格、窄空格、数字空格。
fn isThinSpace(cp: u21) bool {
    return cp == 0xA0 or cp == 0x202F or cp == 0x2009 or cp == 0x2007;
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

/// 在 pos 处匹配 word（ci 时拉丁字母不分大小写），返回词尾；不查后面的边界。
fn wordAt(text: []const u8, pos: usize, w: []const u8, ci: bool) ?usize {
    if (pos > text.len or text.len - pos < w.len) return null;
    const s = text[pos .. pos + w.len];
    const same = if (ci) std.ascii.eqlIgnoreCase(s, w) else std.mem.eql(u8, s, w);
    return if (same) pos + w.len else null;
}

/// 词尾的边界：以字母、数字或上标结尾的词，后面不能紧跟字母或数字
/// （“MW”不能是“MWe”的开头，俄文的“м”不能是“мая”的开头）。以汉字或符号结尾的词不查。
fn boundaryAfter(text: []const u8, word_end: usize) bool {
    const last = prevItem(text, word_end) orelse return true;
    if (!(isLetter(last.cp) or asciiDigit(last.cp) != null or last.cp == '²' or last.cp == '³')) return true;
    const next = decodeAt(text, word_end) orelse return true;
    return !(isLetter(next.cp) or asciiDigit(next.cp) != null);
}

fn skipSpaces(text: []const u8, pos: usize) usize {
    var p = pos;
    while (decodeAt(text, p)) |c| {
        if (!utf8.isSpace(c.cp)) break;
        p = c.end;
    }
    return p;
}

fn skipBlank(text: []const u8, pos: usize) usize {
    var p = pos;
    while (decodeAt(text, p)) |c| {
        if (!isBlankSpace(c.cp)) break;
        p = c.end;
    }
    return p;
}

/// 跳过至多一个空白。
fn skipOneBlank(text: []const u8, pos: usize) usize {
    const c = decodeAt(text, pos) orelse return pos;
    return if (isBlankSpace(c.cp)) c.end else pos;
}

fn pow10(n: usize) f64 {
    return std.math.pow(f64, 10, @floatFromInt(n));
}

fn wordScore(text: []const u8, words: []const []const u8) usize {
    var n: usize = 0;
    for (words) |w| n += std.mem.count(u8, text, w);
    return n;
}

const english_words = [_][]const u8{ " the ", " and ", " of ", " to ", " in ", " is ", " was ", " for ", " that ", " with ", " has ", " by " };
const european_words = [_][]const u8{
    " der ", " die ", " das ", " und ", " nicht ", " mit ", " von ", " ist ",  " ein ",   " eine ", " im ",
    " le ",  " la ",  " les ", " et ",  " des ",   " est ", " une ", " dans ", " du ",    " el ",   " los ",
    " las ", " y ",   " del ", " que ", " por ",   " il ",  " di ",  " che ",  " della ", " una ",  " de ",
    " em ",
    " não ",
    " het ", " een ",
};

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

const percent_signs = [_][]const u8{ "%", "％", " %", " %", "パーセント", "퍼센트", " percent", "percent", " per cent", " процент", "-процент" };
const percentage_points = [_][]const u8{ "个百分点", "個百分點", "百分点", "百分點" };
/// “300多”“十几”“1万余”：数值在写出的数与再加一个末位单位之间。
const more_suffixes = [_][]const u8{ "多", "余", "餘", "几", "幾", "여" };
const date_units = [_][]const u8{ "月", "日", "号", "號", "时", "時" };

/// 数字前面的修饰词（中文、日文、韩文，直接接在数字前面）。
const approx_prefixes = [_][]const u8{
    "大约",
    "约莫",
    "约为",
    "约有",
    "约合",
    "约达",
    "约",
    "約",
    "将近",
    "將近",
    "接近",
    "近",
    "略超",
    "略高于",
    "略低于",
    "略多于",
    "略少于",
    "高于",
    "低于",
    "多于",
    "少于",
    "超出",
    "超过",
    "超過",
    "逾",
    "多达",
    "或达",
    "至少",
    "最多",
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
/// 数字前面的修饰词（英文、俄文、德文、法文，前面要是词的边界；英文不分大小写）。
const approx_words = [_][]const u8{
    "about",    "around",   "nearly",    "over",       "more than", "approximately", "roughly",
    "almost",   "some",     "just over", "just under", "less than", "fewer than",    "under",
    "up to",    "at least", "close to",  "upwards of", "estimated",
    "около",
    "Около",
    "почти",
    "Почти",
    "примерно",
    "Примерно",
    "приблизительно",
    "порядка",
    "Порядка",
    "более",
    "Более",
    "свыше",
    "Свыше",
    "менее",
    "Менее",
    "больше",
    "меньше",
    "rund",     "etwa",
    "über",
    "mehr als", "environ",
    "près de",
    "plus de",  "moins de",
};
const approx_suffixes = [_][]const u8{ "左右", "上下", "以上", "以下", "以内", "不到", "有余", "开外", "開外", "出头", "出頭", "前后", "前後", "程度", "ほど", "近く", "이상", "가량", "정도" };

const ScaleWord = struct {
    word: []const u8,
    factor: f64,
    /// 后面可以接字母（俄文的变格：миллиардов）。
    stem: bool = false,
    /// 只跟在货币符号后面、紧挨着数字时才算（“$4m”的 m）。
    money_only: bool = false,
    /// 区分大小写。
    cased: bool = false,
};

/// 数字后面的数级词（英文、俄文、德文、法文）。中文、日文、韩文的数位在 parseExpr 里读。
const scale_words = [_]ScaleWord{
    .{ .word = "thousand", .factor = 1e3 },
    .{ .word = "million", .factor = 1e6 },
    .{ .word = "billion", .factor = 1e9 },
    .{ .word = "trillion", .factor = 1e12 },
    .{ .word = "bn", .factor = 1e9 },
    .{ .word = "bln", .factor = 1e9 },
    .{ .word = "mn", .factor = 1e6 },
    .{ .word = "mln", .factor = 1e6 },
    .{ .word = "tn", .factor = 1e12 },
    .{ .word = "trn", .factor = 1e12 },
    .{ .word = "m", .factor = 1e6, .money_only = true, .cased = true },
    .{ .word = "b", .factor = 1e9, .money_only = true, .cased = true },
    .{ .word = "k", .factor = 1e3, .money_only = true, .cased = true },
    .{ .word = "Mio.", .factor = 1e6, .cased = true },
    .{ .word = "Mio", .factor = 1e6, .cased = true },
    .{ .word = "Mrd.", .factor = 1e9, .cased = true },
    .{ .word = "Mrd", .factor = 1e9, .cased = true },
    .{ .word = "Millionen", .factor = 1e6 },
    .{ .word = "Milliarden", .factor = 1e9 },
    .{ .word = "Milliarde", .factor = 1e9 },
    .{ .word = "milliards", .factor = 1e9 },
    .{ .word = "milliard", .factor = 1e9 },
    .{ .word = "Billionen", .factor = 1e12 },
    .{ .word = "тыс.", .factor = 1e3 },
    .{ .word = "тыс", .factor = 1e3 },
    .{ .word = "тысяч", .factor = 1e3, .stem = true },
    .{ .word = "млн.", .factor = 1e6 },
    .{ .word = "млн", .factor = 1e6 },
    .{ .word = "миллион", .factor = 1e6, .stem = true },
    .{ .word = "млрд.", .factor = 1e9 },
    .{ .word = "млрд", .factor = 1e9 },
    .{ .word = "миллиард", .factor = 1e9, .stem = true },
    .{ .word = "трлн.", .factor = 1e12 },
    .{ .word = "трлн", .factor = 1e12 },
    .{ .word = "триллион", .factor = 1e12, .stem = true },
};

const WordNumber = struct { word: []const u8, value: f64 };
/// 拼写出来的英文数（后面要跟数位或 percent 才算）。
const ones_words = [_]WordNumber{
    .{ .word = "one", .value = 1 },       .{ .word = "two", .value = 2 },        .{ .word = "three", .value = 3 },
    .{ .word = "four", .value = 4 },      .{ .word = "five", .value = 5 },       .{ .word = "six", .value = 6 },
    .{ .word = "seven", .value = 7 },     .{ .word = "eight", .value = 8 },      .{ .word = "nine", .value = 9 },
    .{ .word = "ten", .value = 10 },      .{ .word = "eleven", .value = 11 },    .{ .word = "twelve", .value = 12 },
    .{ .word = "thirteen", .value = 13 }, .{ .word = "fourteen", .value = 14 },  .{ .word = "fifteen", .value = 15 },
    .{ .word = "sixteen", .value = 16 },  .{ .word = "seventeen", .value = 17 }, .{ .word = "eighteen", .value = 18 },
    .{ .word = "nineteen", .value = 19 },
};
const tens_words = [_]WordNumber{
    .{ .word = "twenty", .value = 20 }, .{ .word = "thirty", .value = 30 }, .{ .word = "forty", .value = 40 },
    .{ .word = "fifty", .value = 50 },  .{ .word = "sixty", .value = 60 },  .{ .word = "seventy", .value = 70 },
    .{ .word = "eighty", .value = 80 }, .{ .word = "ninety", .value = 90 },
};

const MonthName = struct { word: []const u8, month: f64, stem: bool = false };
/// 外文的月名（区分大小写；俄文按词干，后面接变格的字母）。只在紧挨着日或年的数字时才算（见 monthAt）。
const month_names = [_]MonthName{
    .{ .word = "January", .month = 1 },  .{ .word = "February", .month = 2 },  .{ .word = "March", .month = 3 },
    .{ .word = "April", .month = 4 },    .{ .word = "May", .month = 5 },       .{ .word = "June", .month = 6 },
    .{ .word = "July", .month = 7 },     .{ .word = "August", .month = 8 },    .{ .word = "September", .month = 9 },
    .{ .word = "October", .month = 10 }, .{ .word = "November", .month = 11 }, .{ .word = "December", .month = 12 },
    .{ .word = "Jan.", .month = 1 },     .{ .word = "Feb.", .month = 2 },      .{ .word = "Mar.", .month = 3 },
    .{ .word = "Apr.", .month = 4 },     .{ .word = "Jun.", .month = 6 },      .{ .word = "Jul.", .month = 7 },
    .{ .word = "Aug.", .month = 8 },     .{ .word = "Sept.", .month = 9 },     .{ .word = "Sep.", .month = 9 },
    .{ .word = "Oct.", .month = 10 },    .{ .word = "Nov.", .month = 11 },     .{ .word = "Dec.", .month = 12 },
    .{ .word = "январ", .month = 1, .stem = true },
    .{ .word = "феврал", .month = 2, .stem = true },
    .{ .word = "март", .month = 3, .stem = true },
    .{ .word = "апрел", .month = 4, .stem = true },
    .{ .word = "мая", .month = 5 },
    .{ .word = "май", .month = 5 },
    .{ .word = "мае", .month = 5 },
    .{ .word = "июн", .month = 6, .stem = true },
    .{ .word = "июл", .month = 7, .stem = true },
    .{ .word = "август", .month = 8, .stem = true },
    .{ .word = "сентябр", .month = 9, .stem = true },
    .{ .word = "октябр", .month = 10, .stem = true },
    .{ .word = "ноябр", .month = 11, .stem = true },
    .{ .word = "декабр", .month = 12, .stem = true },
    .{ .word = "Январ", .month = 1, .stem = true },
    .{ .word = "Феврал", .month = 2, .stem = true },
    .{ .word = "Март", .month = 3, .stem = true },
    .{ .word = "Апрел", .month = 4, .stem = true },
    .{ .word = "Май", .month = 5 },
    .{ .word = "Июн", .month = 6, .stem = true },
    .{ .word = "Июл", .month = 7, .stem = true },
    .{ .word = "Август", .month = 8, .stem = true },
    .{ .word = "Сентябр", .month = 9, .stem = true },
    .{ .word = "Октябр", .month = 10, .stem = true },
    .{ .word = "Ноябр", .month = 11, .stem = true },
    .{ .word = "Декабр", .month = 12, .stem = true },
};

const FracPrefix = struct { word: []const u8, factor: f64 };
const frac_prefixes = [_]FracPrefix{
    .{ .word = "百分之", .factor = 1 },
    .{ .word = "千分之", .factor = 0.1 },
};

/// 范围的连接词：“10—11”“105 and 123”“3000至3500”“от 10 до 11”。
const range_connectors = [_][]const u8{ "至", "到", "~", "～", "〜", "-", "‐", "‑", "–", "—", "−", "－", "to", "and", "or", "или", "и", "до", "bis", "à" };

// ───────────────────────── 计量单位（O1） ─────────────────────────

const UnitDef = struct {
    word: []const u8,
    dim: Dim,
    /// 换算到基本单位（瓦、瓦时、立方米、千克、米、平方米）的倍数；货币为 1。
    factor: f64,
    currency: []const u8 = "",
    /// 拉丁字母不分大小写（英文单词）；符号与缩写（MW、kWh、USD）区分大小写。
    ci: bool = false,
    /// 词干：后面可以接字母（俄文的变格“мегаватт-часов”“тонн”）。
    stem: bool = false,
    /// 只在数字带“万、亿”或英文、俄文数级时才算（“8045万度”的度是千瓦时，“45度”不是）。
    big_only: bool = false,
};

fn unitSym(w: []const u8, dim: Dim, factor: f64) UnitDef {
    return .{ .word = w, .dim = dim, .factor = factor };
}
fn unitWord(w: []const u8, dim: Dim, factor: f64) UnitDef {
    return .{ .word = w, .dim = dim, .factor = factor, .ci = true };
}
fn unitStem(w: []const u8, dim: Dim, factor: f64) UnitDef {
    return .{ .word = w, .dim = dim, .factor = factor, .stem = true };
}
fn unitBig(w: []const u8, dim: Dim, factor: f64) UnitDef {
    return .{ .word = w, .dim = dim, .factor = factor, .big_only = true };
}
fn moneySym(w: []const u8, code: []const u8) UnitDef {
    return .{ .word = w, .dim = .currency, .factor = 1, .currency = code };
}
fn moneyWord(w: []const u8, code: []const u8) UnitDef {
    return .{ .word = w, .dim = .currency, .factor = 1, .currency = code, .ci = true };
}
fn moneyStem(w: []const u8, code: []const u8) UnitDef {
    return .{ .word = w, .dim = .currency, .factor = 1, .currency = code, .stem = true };
}

const barrel = 0.158987294928;

/// 计量单位表（O1）。数级（万、亿、million、млрд）不在这里：它们算进数值。功率单位后面接
/// “时、小时、h、·h、-hours、ч、·ч、-час”时是电量（千瓦时、kWh、кВт·ч、megawatt-hours），见 hourAfter。
const unit_defs = [_]UnitDef{
    // 功率（瓦）
    unitSym("瓦", .power, 1),
    unitSym("千瓦", .power, 1e3),
    unitSym("兆瓦", .power, 1e6),
    unitSym("吉瓦", .power, 1e9),
    unitSym("太瓦", .power, 1e12),
    unitSym("W", .power, 1),
    unitSym("kW", .power, 1e3),
    unitSym("KW", .power, 1e3),
    unitSym("MW", .power, 1e6),
    unitSym("MWe", .power, 1e6),
    unitSym("GW", .power, 1e9),
    unitSym("GWe", .power, 1e9),
    unitSym("TW", .power, 1e12),
    unitWord("watts", .power, 1),
    unitWord("watt", .power, 1),
    unitWord("kilowatts", .power, 1e3),
    unitWord("kilowatt", .power, 1e3),
    unitWord("megawatts", .power, 1e6),
    unitWord("megawatt", .power, 1e6),
    unitWord("gigawatts", .power, 1e9),
    unitWord("gigawatt", .power, 1e9),
    unitWord("terawatts", .power, 1e12),
    unitWord("terawatt", .power, 1e12),
    unitSym("Вт", .power, 1),
    unitSym("кВт", .power, 1e3),
    unitSym("МВт", .power, 1e6),
    unitSym("ГВт", .power, 1e9),
    unitSym("ТВт", .power, 1e12),
    unitStem("ватт", .power, 1),
    unitStem("киловатт", .power, 1e3),
    unitStem("мегаватт", .power, 1e6),
    unitStem("гигаватт", .power, 1e9),
    unitStem("тераватт", .power, 1e12),
    // 电量（瓦时）：功率单位加“时”以外的写法
    unitSym("度电", .energy, 1e3),
    unitBig("度", .energy, 1e3),
    // 体积（立方米）
    unitSym("立方米", .volume, 1),
    unitSym("立方公尺", .volume, 1),
    unitSym("立方千米", .volume, 1e9),
    unitSym("立方公里", .volume, 1e9),
    unitSym("立方厘米", .volume, 1e-6),
    unitSym("毫升", .volume, 1e-6),
    unitBig("方", .volume, 1),
    unitSym("桶", .volume, barrel),
    unitSym("m³", .volume, 1),
    unitSym("m3", .volume, 1),
    unitSym("km³", .volume, 1e9),
    unitSym("km3", .volume, 1e9),
    unitWord("bcm", .volume, 1e9),
    unitWord("tcm", .volume, 1e12),
    unitWord("cubic meters", .volume, 1),
    unitWord("cubic metres", .volume, 1),
    unitWord("cubic meter", .volume, 1),
    unitWord("cubic metre", .volume, 1),
    unitWord("cu m", .volume, 1),
    unitWord("cu. m", .volume, 1),
    unitWord("cubic kilometers", .volume, 1e9),
    unitWord("cubic kilometres", .volume, 1e9),
    unitWord("liters", .volume, 1e-3),
    unitWord("litres", .volume, 1e-3),
    unitWord("liter", .volume, 1e-3),
    unitWord("litre", .volume, 1e-3),
    unitWord("barrels", .volume, barrel),
    unitWord("barrel", .volume, barrel),
    unitWord("bbl", .volume, barrel),
    unitSym("м³", .volume, 1),
    unitSym("м3", .volume, 1),
    unitSym("км³", .volume, 1e9),
    unitSym("км3", .volume, 1e9),
    unitSym("куб. м", .volume, 1),
    unitSym("куб.м", .volume, 1),
    unitSym("куб м", .volume, 1),
    unitStem("куб. метр", .volume, 1),
    unitStem("кубометр", .volume, 1),
    unitStem("кубических метр", .volume, 1),
    unitSym("куб. км", .volume, 1e9),
    unitSym("куб.км", .volume, 1e9),
    unitStem("кубических километр", .volume, 1e9),
    unitStem("литр", .volume, 1e-3),
    unitStem("баррел", .volume, barrel),
    // 质量（千克）
    unitSym("吨", .mass, 1e3),
    unitSym("公吨", .mass, 1e3),
    unitSym("千克", .mass, 1),
    unitSym("公斤", .mass, 1),
    unitSym("克", .mass, 1e-3),
    unitSym("斤", .mass, 0.5),
    unitSym("t", .mass, 1e3),
    unitSym("kt", .mass, 1e6),
    unitSym("Mt", .mass, 1e9),
    unitSym("kg", .mass, 1),
    unitWord("tonnes", .mass, 1e3),
    unitWord("tonne", .mass, 1e3),
    unitWord("tons", .mass, 1e3),
    unitWord("ton", .mass, 1e3),
    unitWord("metric tons", .mass, 1e3),
    unitWord("kilograms", .mass, 1),
    unitWord("kilogram", .mass, 1),
    unitSym("т", .mass, 1e3),
    unitStem("тонн", .mass, 1e3),
    unitSym("кг", .mass, 1),
    unitStem("килограмм", .mass, 1),
    // 长度（米）
    unitSym("米", .length, 1),
    unitSym("公里", .length, 1e3),
    unitSym("千米", .length, 1e3),
    unitSym("厘米", .length, 0.01),
    unitSym("毫米", .length, 0.001),
    unitSym("英里", .length, 1609.344),
    unitSym("海里", .length, 1852),
    unitSym("英尺", .length, 0.3048),
    unitSym("km", .length, 1e3),
    unitSym("cm", .length, 0.01),
    unitSym("mm", .length, 0.001),
    unitWord("kilometers", .length, 1e3),
    unitWord("kilometres", .length, 1e3),
    unitWord("kilometer", .length, 1e3),
    unitWord("kilometre", .length, 1e3),
    unitWord("meters", .length, 1),
    unitWord("metres", .length, 1),
    unitWord("meter", .length, 1),
    unitWord("metre", .length, 1),
    unitWord("miles", .length, 1609.344),
    unitWord("mile", .length, 1609.344),
    unitSym("км", .length, 1e3),
    unitSym("м", .length, 1),
    unitStem("километр", .length, 1e3),
    unitStem("метр", .length, 1),
    // 面积（平方米）
    unitSym("平方公里", .area, 1e6),
    unitSym("平方千米", .area, 1e6),
    unitSym("平方米", .area, 1),
    unitSym("公顷", .area, 1e4),
    unitSym("亩", .area, 10000.0 / 15.0),
    unitSym("km²", .area, 1e6),
    unitSym("km2", .area, 1e6),
    unitWord("sq km", .area, 1e6),
    unitWord("sq. km", .area, 1e6),
    unitWord("square kilometers", .area, 1e6),
    unitWord("square kilometres", .area, 1e6),
    unitSym("m²", .area, 1),
    unitSym("m2", .area, 1),
    unitWord("square meters", .area, 1),
    unitWord("square metres", .area, 1),
    unitWord("hectares", .area, 1e4),
    unitWord("hectare", .area, 1e4),
    unitSym("ha", .area, 1e4),
    unitWord("acres", .area, 4046.8564224),
    unitSym("км²", .area, 1e6),
    unitSym("км2", .area, 1e6),
    unitSym("кв. км", .area, 1e6),
    unitSym("кв.км", .area, 1e6),
    unitSym("кв км", .area, 1e6),
    unitStem("квадратных километр", .area, 1e6),
    unitSym("м²", .area, 1),
    unitSym("м2", .area, 1),
    unitSym("кв. м", .area, 1),
    unitSym("кв.м", .area, 1),
    unitSym("га", .area, 1e4),
    unitStem("гектар", .area, 1e4),
    // 货币（只记币种，不换算）
    moneySym("美元", "USD"),
    moneySym("美金", "USD"),
    moneySym("欧元", "EUR"),
    moneySym("日元", "JPY"),
    moneySym("日圆", "JPY"),
    moneySym("円", "JPY"),
    moneySym("英镑", "GBP"),
    moneySym("港元", "HKD"),
    moneySym("港币", "HKD"),
    moneySym("韩元", "KRW"),
    moneySym("원", "KRW"),
    moneySym("卢布", "RUB"),
    moneySym("人民币", "CNY"),
    moneySym("元", "CNY"),
    moneySym("坚戈", "KZT"),
    moneySym("索姆", "KGS"),
    moneySym("苏姆", "UZS"),
    moneySym("索莫尼", "TJS"),
    moneySym("马纳特", "TMT"),
    moneySym("卢比", "INR"),
    moneySym("瑞士法郎", "CHF"),
    moneySym("澳元", "AUD"),
    moneySym("加元", "CAD"),
    moneySym("新台币", "TWD"),
    moneySym("ドル", "USD"),
    moneySym("달러", "USD"),
    moneySym("ユーロ", "EUR"),
    moneySym("$", "USD"),
    moneySym("€", "EUR"),
    moneySym("£", "GBP"),
    moneySym("₽", "RUB"),
    moneySym("₸", "KZT"),
    moneySym("USD", "USD"),
    moneySym("EUR", "EUR"),
    moneySym("JPY", "JPY"),
    moneySym("CNY", "CNY"),
    moneySym("RMB", "CNY"),
    moneySym("GBP", "GBP"),
    moneySym("RUB", "RUB"),
    moneySym("KZT", "KZT"),
    moneySym("KGS", "KGS"),
    moneySym("UZS", "UZS"),
    moneySym("TJS", "TJS"),
    moneySym("TMT", "TMT"),
    moneySym("HKD", "HKD"),
    moneySym("CHF", "CHF"),
    moneySym("INR", "INR"),
    moneySym("KRW", "KRW"),
    moneyWord("US dollars", "USD"),
    moneyWord("U.S. dollars", "USD"),
    moneyWord("dollars", "USD"),
    moneyWord("dollar", "USD"),
    moneyWord("euros", "EUR"),
    moneyWord("euro", "EUR"),
    moneyWord("yen", "JPY"),
    moneyWord("yuan", "CNY"),
    moneyWord("renminbi", "CNY"),
    moneyWord("sterling", "GBP"),
    moneyWord("rubles", "RUB"),
    moneyWord("roubles", "RUB"),
    moneyWord("ruble", "RUB"),
    moneyWord("rouble", "RUB"),
    moneyWord("tenge", "KZT"),
    moneyWord("soums", "UZS"),
    moneyWord("somoni", "TJS"),
    moneyWord("manat", "TMT"),
    moneyStem("доллар", "USD"),
    moneySym("долл.", "USD"),
    moneySym("евро", "EUR"),
    moneyStem("рубл", "RUB"),
    moneySym("руб.", "RUB"),
    moneySym("тенге", "KZT"),
    moneySym("сомони", "TJS"),
    moneySym("сомов", "KGS"),
    moneySym("сома", "KGS"),
    moneySym("сом", "KGS"),
    moneySym("сумов", "UZS"),
    moneySym("сума", "UZS"),
    moneySym("сум", "UZS"),
    moneyStem("юан", "CNY"),
    moneyStem("иен", "JPY"),
    moneyStem("манат", "TMT"),
};

const CurrencyName = struct { code: []const u8, name: []const u8 };
const currency_names = [_]CurrencyName{
    .{ .code = "USD", .name = "美元" },
    .{ .code = "EUR", .name = "欧元" },
    .{ .code = "JPY", .name = "日元" },
    .{ .code = "CNY", .name = "人民币" },
    .{ .code = "GBP", .name = "英镑" },
    .{ .code = "HKD", .name = "港元" },
    .{ .code = "KRW", .name = "韩元" },
    .{ .code = "RUB", .name = "卢布" },
    .{ .code = "KZT", .name = "坚戈" },
    .{ .code = "KGS", .name = "索姆" },
    .{ .code = "UZS", .name = "苏姆" },
    .{ .code = "TJS", .name = "索莫尼" },
    .{ .code = "TMT", .name = "马纳特" },
    .{ .code = "INR", .name = "卢比" },
    .{ .code = "CHF", .name = "瑞士法郎" },
    .{ .code = "AUD", .name = "澳元" },
    .{ .code = "CAD", .name = "加元" },
    .{ .code = "TWD", .name = "新台币" },
    .{ .code = "SGD", .name = "新加坡元" },
};

/// 数字前面的货币符号与代码（“$4 bn”“US$ 3”“€5”“USD 77.9”）。长的写在前面。
const money_prefixes = [_]struct { word: []const u8, code: []const u8 }{
    .{ .word = "US$", .code = "USD" },
    .{ .word = "HK$", .code = "HKD" },
    .{ .word = "NT$", .code = "TWD" },
    .{ .word = "C$", .code = "CAD" },
    .{ .word = "A$", .code = "AUD" },
    .{ .word = "S$", .code = "SGD" },
    .{ .word = "$", .code = "USD" },
    .{ .word = "€", .code = "EUR" },
    .{ .word = "£", .code = "GBP" },
    .{ .word = "₽", .code = "RUB" },
    .{ .word = "₸", .code = "KZT" },
    .{ .word = "₹", .code = "INR" },
    .{ .word = "USD", .code = "USD" },
    .{ .word = "EUR", .code = "EUR" },
    .{ .word = "GBP", .code = "GBP" },
    .{ .word = "JPY", .code = "JPY" },
    .{ .word = "CNY", .code = "CNY" },
    .{ .word = "RMB", .code = "CNY" },
    .{ .word = "RUB", .code = "RUB" },
    .{ .word = "KZT", .code = "KZT" },
    .{ .word = "UZS", .code = "UZS" },
    .{ .word = "KGS", .code = "KGS" },
    .{ .word = "TJS", .code = "TJS" },
    .{ .word = "HKD", .code = "HKD" },
    .{ .word = "CHF", .code = "CHF" },
    .{ .word = "KRW", .code = "KRW" },
};

const hour_latin = [_][]const u8{ "h", "·h", "⋅h", "∙h", "-h", "-hours", "-hour", " hours", " hour", "hours", "hour" };
const hour_cyrillic = [_][]const u8{ "·ч", "⋅ч", "∙ч", ".ч", "-ч", "*ч", "ч" };
const hour_cyrillic_stems = [_][]const u8{ "-час", " час" };
const hour_han = [_][]const u8{ "小时", "时", "時" };

const UnitHit = struct { dim: Dim, factor: f64, currency: []const u8, end: usize };

/// 功率单位后面的“时”：返回电量单位的结尾与要不要查词尾边界。
fn hourAfter(text: []const u8, e: usize) ?struct { end: usize, boundary: bool } {
    const last = prevItem(text, e) orelse return null;
    if (isCyrillic(last.cp)) {
        for (hour_cyrillic_stems) |h| {
            if (startsAt(text, e, h)) return .{ .end = e + h.len, .boundary = false };
        }
        var best: usize = 0;
        for (hour_cyrillic) |h| {
            if (h.len > best and startsAt(text, e, h)) best = h.len;
        }
        if (best > 0) return .{ .end = e + best, .boundary = true };
        return null;
    }
    if (isAsciiLetter(last.cp)) {
        var best: usize = 0;
        for (hour_latin) |h| {
            if (h.len > best and wordAt(text, e, h, true) != null) best = h.len;
        }
        if (best > 0) return .{ .end = e + best, .boundary = true };
        return null;
    }
    if (matchAny(text, e, &hour_han)) |q| return .{ .end = q, .boundary = false };
    return null;
}

/// 数字后面的计量单位（取最长的写法）。数字与单位之间可以有空格（“3,600 MW”），英文单词前可以有连字符
/// （“1,200-megawatt”）。big：数字带了数级（“万、亿”或 million、млрд），“度”“方”这类只在这时才算。
fn matchUnit(text: []const u8, pos: usize, big: bool) ?UnitHit {
    var p = skipBlank(text, pos);
    var hyphen = false;
    if (p == pos and p < text.len and text[p] == '-') {
        p += 1;
        hyphen = true;
    }
    var best: ?UnitHit = null;
    for (unit_defs) |u| {
        if (u.big_only and !big) continue;
        if (hyphen and !std.ascii.isAlphabetic(u.word[0])) continue;
        const e = wordAt(text, p, u.word, u.ci) orelse continue;
        var hit: UnitHit = .{ .dim = u.dim, .factor = u.factor, .currency = u.currency, .end = e };
        var ok = u.stem or boundaryAfter(text, e);
        if (u.dim == .power) {
            if (hourAfter(text, e)) |h| {
                if (!h.boundary or boundaryAfter(text, h.end)) {
                    hit.dim = .energy;
                    hit.end = h.end;
                    ok = true;
                }
            }
        }
        if (!ok) continue;
        if (best == null or hit.end > best.?.end) best = hit;
    }
    return best;
}

const Money = struct { code: []const u8, start: usize };

/// 数字前面的货币符号或代码（中间可以有一个空格）。
fn currencyBefore(text: []const u8, pos: usize) ?Money {
    var head = text[0..pos];
    if (prevItem(text, pos)) |c| {
        if (isBlankSpace(c.cp) and c.end == pos) head = text[0..c.start];
    }
    for (money_prefixes) |m| {
        if (!std.mem.endsWith(u8, head, m.word)) continue;
        const s = head.len - m.word.len;
        // 字母开头的写法（USD、C$）前面不能紧跟字母
        if (std.ascii.isAlphabetic(m.word[0]) and s > 0 and std.ascii.isAlphabetic(text[s - 1])) continue;
        return .{ .code = m.code, .start = s };
    }
    return null;
}

/// 数字后面的数级词（至多隔一个空格；“$4m”的 m 只在货币符号后、紧挨着数字时算）。
const ScaleHit = struct { factor: f64, end: usize };

fn scaleWord(text: []const u8, pos: usize, has_money: bool) ?ScaleHit {
    const q = skipOneBlank(text, pos);
    var best: ?ScaleHit = null;
    for (scale_words) |s| {
        if (s.money_only and (!has_money or q != pos)) continue;
        const e = wordAt(text, q, s.word, !s.cased) orelse continue;
        if (!s.stem and !boundaryAfter(text, e)) continue;
        if (best == null or e > best.?.end) best = .{ .factor = s.factor, .end = e };
    }
    return best;
}

/// 拼写出来的英文数（one…nineteen、twenty…ninety，以及 twenty-five 这样的组合）。
fn wordNumber(text: []const u8, pos: usize) ?struct { value: f64, end: usize } {
    for (tens_words) |t| {
        const e = wordAt(text, pos, t.word, true) orelse continue;
        if (e < text.len and text[e] == '-') {
            for (ones_words[0..9]) |o| {
                const e2 = wordAt(text, e + 1, o.word, true) orelse continue;
                if (boundaryAfter(text, e2)) return .{ .value = t.value + o.value, .end = e2 };
            }
        }
        if (boundaryAfter(text, e)) return .{ .value = t.value, .end = e };
    }
    for (ones_words) |o| {
        const e = wordAt(text, pos, o.word, true) orelse continue;
        if (boundaryAfter(text, e)) return .{ .value = o.value, .end = e };
    }
    return null;
}

/// pos 处是不是范围的连接词；是时返回连接词（及其后空白）之后的位置。
/// 字母写的连接词（and、to、до）前后都要有空白。
fn rangeConnector(text: []const u8, pos: usize) ?usize {
    const p = skipBlank(text, pos);
    for (range_connectors) |w| {
        const e = wordAt(text, p, w, true) orelse continue;
        const head = decodeAt(text, p).?;
        if (isLetter(head.cp)) {
            if (p == pos) continue;
            const nx = decodeAt(text, e) orelse continue;
            if (!isBlankSpace(nx.cp)) continue;
        }
        return skipBlank(text, e);
    }
    return null;
}

/// 范围（O2）：后一端写了数级、单位或百分号而前一端没写时，前一端照后一端补上
/// （“10—11 млрд м³”的 10 是 100 亿立方米，“105–123 percent”的 105 是百分数）。
/// 数级只在前一端不大于后一端（不计数级）时补，免得把“1200 to 1.5 million”的 1200 当成 12 亿。
fn inheritRanges(text: []const u8, ns: []Number) void {
    var i = ns.len;
    while (i > 1) {
        i -= 1;
        const b = ns[i];
        const a = &ns[i - 1];
        if (a.kind != .plain or a.unit_end != a.end) continue;
        const q = rangeConnector(text, a.end) orelse continue;
        if (q != b.start) continue;
        if (b.kind == .percent) {
            a.kind = .percent;
            continue;
        }
        if (a.scale == 1 and b.scale > 1 and a.value <= b.value / b.scale * (1 + 1e-9)) {
            a.value *= b.scale;
            a.precision *= b.scale;
            a.scale = b.scale;
        }
        if (a.dim == .none and b.dim != .none) {
            a.dim = b.dim;
            a.factor = b.factor;
            a.currency = b.currency;
        }
    }
}

// ───────────────────────── 阿拉伯数字 ─────────────────────────

const Arabic = struct { value: f64, precision: f64, end: usize };

fn isGroupSep(cp: u21, style: Style, fullwidth: bool) bool {
    if (isThinSpace(cp)) return true;
    return switch (style) {
        .point => cp == ',' or (cp == '，' and fullwidth),
        .comma => cp == ' ',
        .comma_dot => cp == '.' or cp == ' ',
    };
}

fn isDecimalMark(cp: u21, style: Style) bool {
    return switch (style) {
        .point => cp == '.' or cp == '．',
        .comma, .comma_dot => cp == ',' or cp == '.',
    };
}

/// 读一个阿拉伯数字（含千位分隔符与小数，按写法 style）。整数的精度看末尾的零：“300” → 100。
/// 用空格或点分千位时，第一组不超过三位（“2024 500”不是一个数），一个数里只用一种分隔符。
fn parseArabic(text: []const u8, start: usize, style: Style) ?Arabic {
    var pos = start;
    var value: f64 = 0;
    var trailing_zeros: usize = 0;
    var ndigits: usize = 0;
    var run: usize = 0;
    var fullwidth = false;
    var sep: ?u21 = null;
    while (decodeAt(text, pos)) |c| {
        if (asciiDigit(c.cp)) |d| {
            value = value * 10 + @as(f64, @floatFromInt(d));
            trailing_zeros = if (d == 0) trailing_zeros + 1 else 0;
            ndigits += 1;
            run += 1;
            if (c.cp >= 0xFF10) fullwidth = true;
            pos = c.end;
            continue;
        }
        if (ndigits > 0 and isGroupSep(c.cp, style, fullwidth) and groupOfThree(text, c.end)) {
            const comma = c.cp == ',' or c.cp == '，';
            const same = if (sep) |s| s == c.cp else true;
            if (same and (comma or sep != null or run <= 3)) {
                sep = c.cp;
                run = 0;
                pos = c.end;
                continue;
            }
        }
        break;
    }
    if (ndigits == 0) return null;
    var precision: f64 = if (value == 0) 1 else pow10(trailing_zeros);
    if (decodeAt(text, pos)) |c| {
        const used = if (sep) |s| s == c.cp else false;
        if (isDecimalMark(c.cp, style) and !used) {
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

/// 千位分隔符后面必须正好是三位数字。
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
    /// 用了大数位（万、亿、兆）。
    big: bool,
    /// “数字 + 大数位”的简单写法（“11亿”“1.2万亿”）时末尾数级的倍数，否则为 1。
    scale: f64,
};

const Last = enum { none, arabic, digit, decimal, small, big };

/// 读一个由阿拉伯数字、汉字数字与数位组成的数。unit_start 允许以“百、千”开头（“百分之百”）。
fn parseExpr(text: []const u8, start: usize, unit_start: bool, style: Style) ?Expr {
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
    var big_groups: usize = 0;
    var tail_scale: f64 = 1;

    while (decodeAt(text, pos)) |c| {
        if (asciiDigit(c.cp) != null) {
            // 阿拉伯数字只能出现在开头、大数位之后，或已有阿拉伯数字时的小数位之后（“3千5百”）。
            const ok = last == .none or last == .big or (last == .small and arabic);
            if (!ok or cur != null) break;
            const a = parseArabic(text, pos, style) orelse break;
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
                big_groups += 1;
                tail_scale = u;
            } else if (last == .big and u > last_big) {
                // “1.2万亿”：万后面再接亿
                total *= u;
                prec *= u;
                tail_scale *= u;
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
                    if (parseArabic(text, p, style)) |a| {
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
        .big = big_groups > 0,
        .scale = if (last == .big and big_groups == 1) tail_scale else 1,
    };
}

// ───────────────────────── 在某处识别一个数字 ─────────────────────────

const Scan = struct { number: ?Number, next: usize };

fn approxBefore(text: []const u8, pos: usize) bool {
    var p = pos;
    while (prevItem(text, p)) |c| {
        if (!isBlankSpace(c.cp) or c.end != p) break;
        p = c.start;
    }
    const head = text[0..p];
    for (approx_prefixes) |w| {
        if (std.mem.endsWith(u8, head, w)) return true;
    }
    for (approx_words) |w| {
        if (head.len < w.len) continue;
        const s = head.len - w.len;
        if (!std.ascii.eqlIgnoreCase(head[s..], w)) continue;
        if (prevItem(text, s)) |b| {
            if (isLetter(b.cp)) continue;
        }
        return true;
    }
    return false;
}

fn approxAfter(text: []const u8, pos: usize) bool {
    return matchAny(text, skipSpaces(text, pos), &approx_suffixes) != null;
}

fn ordinalBefore(text: []const u8, pos: usize) bool {
    return std.mem.endsWith(u8, text[0..pos], "第");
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

/// 数字后面的计量单位；没有时用数字前面的货币符号。
fn applyUnit(text: []const u8, n: *Number, p: usize, big: bool, m: ?Money) void {
    if (matchUnit(text, p, big)) |u| {
        n.dim = u.dim;
        n.factor = u.factor;
        n.currency = u.currency;
        n.unit_end = u.end;
        return;
    }
    if (m) |mm| {
        n.dim = .currency;
        n.factor = 1;
        n.currency = mm.code;
    }
}

/// 在 pos 处试着识别一个数字。返回 null 表示这里不是数字的开头；
/// number 为 null 表示读到了一串数字字符但不算数字（next 指向它后面）。
fn scanAt(text: []const u8, pos: usize, style: Style) ?Scan {
    for (frac_prefixes) |fp| {
        if (!startsAt(text, pos, fp.word)) continue;
        const e = parseExpr(text, pos + fp.word.len, true, style) orelse return null;
        const n: Number = .{
            .value = e.value * fp.factor,
            .kind = .percent,
            .precision = e.precision * fp.factor,
            .approx = approxBefore(text, pos) or approxAfter(text, e.end),
            .start = pos,
            .end = e.end,
            .num_end = e.end,
            .unit_end = e.end,
        };
        return .{ .number = n, .next = n.end };
    }

    const c = decodeAt(text, pos) orelse return null;
    if (isAsciiLetter(c.cp)) return scanWords(text, pos);
    if (isCyrillic(c.cp)) {
        if (prevItem(text, pos)) |prev| {
            if (isLetter(prev.cp)) return null;
        }
        return monthAt(text, pos);
    }
    const is_arabic = asciiDigit(c.cp) != null;
    const is_han = hanDigit(c.cp) != null or c.cp == '十' or c.cp == '拾';
    if (!is_arabic and !is_han) return null;
    if (prevItem(text, pos)) |prev| {
        if (is_arabic and (isLetter(prev.cp) or prev.cp == '.' or prev.cp == '_'))
            return .{ .number = null, .next = skipArabicRun(text, pos) };
        // 前面是没能读成数字的汉字数字（“千万一”“万一”），整串跳过。
        if (is_han and isHanNumeral(prev.cp))
            return .{ .number = null, .next = skipHanRun(text, pos) };
    }

    const e = parseExpr(text, pos, false, style) orelse return null;
    var n: Number = .{ .value = e.value, .kind = .plain, .precision = e.precision, .approx = false, .start = pos, .end = e.end, .num_end = e.end, .unit_end = e.end, .scale = e.scale };
    var accepted = e.arabic;
    var p = e.end;
    const m = if (e.arabic) currencyBefore(text, pos) else null;

    if (e.arabic and !e.has_unit) {
        if (scaleWord(text, p, m != null)) |s| {
            n.value *= s.factor;
            n.precision *= s.factor;
            n.scale = s.factor;
            p = s.end;
            n.end = p;
        }
    }
    n.num_end = p;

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
                    n.scale = f;
                    p = u.end;
                    n.end = p;
                }
            }
            n.num_end = n.end;
        } else if (startsAt(text, p, "来")) {
            // “十来个”：约数，数值不变
            n.approx = true;
            p += "来".len;
        }
    }

    const mw = if (matchAny(text, p, &measure_exclusions) == null) matchAny(text, p, &measure_words) else null;
    if (!accepted) {
        if (mw != null) {
            accepted = true;
        } else if (e.has_unit and e.han_chars >= 2) {
            accepted = true; // 三十五、一千二百
        } else if (e.has_zero_char and e.han_chars >= 3) {
            accepted = true; // 二〇二四
        }
    }
    n.unit_end = n.end;
    if (n.kind == .plain) applyUnit(text, &n, p, e.big or n.scale > 1, m);
    if (approxBefore(text, if (m) |mm| mm.start else pos) or approxAfter(text, p) or approxAfter(text, n.unit_end)) n.approx = true;
    if (mw) |q| {
        if (approxAfter(text, q)) n.approx = true;
    }
    if (ordinalBefore(text, pos)) accepted = false;
    return .{ .number = if (accepted) n else null, .next = @max(@max(n.end, e.end), n.unit_end) };
}

/// 外文的月名，紧挨着日或年的数字时（“December 9”“June 2024”“27 June”“9 декабря”）读成月份数，确数。
fn monthAt(text: []const u8, pos: usize) ?Scan {
    for (month_names) |m| {
        var e = wordAt(text, pos, m.word, false) orelse continue;
        if (m.stem) {
            while (decodeAt(text, e)) |c| {
                if (!isCyrillic(c.cp)) break;
                e = c.end;
            }
        } else if (!boundaryAfter(text, e)) continue;
        var adjacent = false;
        const after = skipOneBlank(text, e);
        if (after != e) {
            if (decodeAt(text, after)) |c| adjacent = asciiDigit(c.cp) != null;
        }
        if (!adjacent) {
            if (prevItem(text, pos)) |b| {
                if (isBlankSpace(b.cp)) {
                    if (prevItem(text, b.start)) |d| adjacent = asciiDigit(d.cp) != null;
                }
            }
        }
        if (!adjacent) continue;
        const n: Number = .{ .value = m.month, .kind = .plain, .precision = 1, .approx = false, .start = pos, .end = e, .num_end = e, .unit_end = e };
        return .{ .number = n, .next = e };
    }
    return null;
}

/// 拼写出来的英文数：后面跟数位（“ten billion cubic meters”）或 percent 时才算数字；月名见 monthAt。
fn scanWords(text: []const u8, pos: usize) ?Scan {
    if (prevItem(text, pos)) |prev| {
        if (isLetter(prev.cp) or asciiDigit(prev.cp) != null) return null;
    }
    if (monthAt(text, pos)) |s| return s;
    const w = wordNumber(text, pos) orelse return null;
    var n: Number = .{ .value = w.value, .kind = .plain, .precision = precisionOf(w.value), .approx = false, .start = pos, .end = w.end, .num_end = w.end, .unit_end = w.end };
    const m = currencyBefore(text, pos);
    if (scaleWord(text, w.end, false)) |s| {
        n.value *= s.factor;
        n.precision *= s.factor;
        n.scale = s.factor;
        n.end = s.end;
        n.num_end = s.end;
        n.unit_end = s.end;
        applyUnit(text, &n, s.end, true, m);
    } else if (matchAny(text, w.end, &percent_signs)) |q| {
        n.kind = .percent;
        n.end = q;
        n.unit_end = q;
    } else return .{ .number = null, .next = w.end };
    n.approx = approxBefore(text, if (m) |mm| mm.start else pos) or approxAfter(text, n.unit_end);
    return .{ .number = n, .next = n.unit_end };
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

fn expectUnit(text: []const u8, value: f64, dim: Dim, base_value: f64) !Number {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), text);
    if (ns.len != 1) {
        std.debug.print("“{s}”里找到 {d} 个数字\n", .{ text, ns.len });
        for (ns) |n| std.debug.print("  {s} = {d}\n", .{ text[n.start..n.end], n.value });
        return error.TestUnexpectedResult;
    }
    try expectNear(value, ns[0].value);
    if (ns[0].dim != dim) {
        std.debug.print("“{s}”的量纲是 {s}，期望 {s}\n", .{ text, @tagName(ns[0].dim), @tagName(dim) });
        return error.TestUnexpectedResult;
    }
    try expectNear(base_value, ns[0].base());
    return ns[0];
}

test "计量单位（O1）：功率与电量" {
    _ = try expectUnit("装机360万千瓦", 3.6e6, .power, 3.6e9);
    _ = try expectUnit("capacity of 3,600 MW.", 3600, .power, 3.6e9);
    _ = try expectUnit("the 1,200-megawatt plant", 1200, .power, 1.2e9);
    _ = try expectUnit("мощностью 1 860 МВт", 1860, .power, 1.86e9);
    _ = try expectUnit("1.2 GW", 1.2, .power, 1.2e9);
    _ = try expectUnit("年发电量171亿千瓦时", 1.71e10, .energy, 1.71e13);
    _ = try expectUnit("17.1 TWh of electricity", 17.1, .energy, 1.71e13);
    _ = try expectUnit("17.1 billion kWh", 1.71e10, .energy, 1.71e13);
    _ = try expectUnit("около 17,1 млрд кВт·ч", 1.71e10, .energy, 1.71e13);
    _ = try expectUnit("80,45 млн кВт.ч", 8.045e7, .energy, 8.045e10);
    _ = try expectUnit("4.1 billion kilowatt-hours", 4.1e9, .energy, 4.1e12);
    _ = try expectUnit("8045万度", 8.045e7, .energy, 8.045e10);
    _ = try expectUnit("200度电", 200, .energy, 2e5);
    // “度”不带数级时多半是温度或角度，不当电量
    _ = try expectUnit("零下45度", 45, .none, 45);
    _ = try expectUnit("45摄氏度", 45, .none, 45);
}

test "计量单位（O1）：体积、质量、长度、面积" {
    _ = try expectUnit("650亿立方米", 6.5e10, .volume, 6.5e10);
    _ = try expectUnit("65 bcm", 65, .volume, 6.5e10);
    _ = try expectUnit("65 billion cubic meters", 6.5e10, .volume, 6.5e10);
    _ = try expectUnit("до 65 млрд м³ в год", 6.5e10, .volume, 6.5e10);
    _ = try expectUnit("65 млрд куб. м", 6.5e10, .volume, 6.5e10);
    _ = try expectUnit("28亿方", 2.8e9, .volume, 2.8e9);
    _ = try expectUnit("1.2亿吨", 1.2e8, .mass, 1.2e11);
    _ = try expectUnit("120 million tonnes", 1.2e8, .mass, 1.2e11);
    _ = try expectUnit("120 млн т", 1.2e8, .mass, 1.2e11);
    _ = try expectUnit("3000公里", 3000, .length, 3e6);
    _ = try expectUnit("3,000 km", 3000, .length, 3e6);
    _ = try expectUnit("1.4万平方公里", 1.4e4, .area, 1.4e10);
    _ = try expectUnit("14,000 km²", 14000, .area, 1.4e10);
    _ = try expectUnit("14 000 км²", 14000, .area, 1.4e10);
    // 俄文的“м”不能是“мая”的开头（“мая”是月份）
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), "5 мая");
    try testing.expectEqual(@as(usize, 2), ns.len);
    try testing.expectEqual(Dim.none, ns[0].dim);
    try expectNear(5, ns[1].value);
}

test "计量单位（O1）：货币只记币种" {
    var n = try expectUnit("40亿美元", 4e9, .currency, 4e9);
    try testing.expectEqualStrings("USD", n.currency);
    n = try expectUnit("$4 bn", 4e9, .currency, 4e9);
    try testing.expectEqualStrings("USD", n.currency);
    n = try expectUnit("€50m", 5e7, .currency, 5e7);
    try testing.expectEqualStrings("EUR", n.currency);
    n = try expectUnit("4 billion euros", 4e9, .currency, 4e9);
    try testing.expectEqualStrings("EUR", n.currency);
    n = try expectUnit("4 млрд долларов", 4e9, .currency, 4e9);
    try testing.expectEqualStrings("USD", n.currency);
    n = try expectUnit("1.2万亿日元", 1.2e12, .currency, 1.2e12);
    try testing.expectEqualStrings("JPY", n.currency);
}

test "相符：换算到基本单位再比较（O1）" {
    try testing.expect(try agreeText("360万千瓦", "3,600 MW"));
    try testing.expect(try agreeText("360万千瓦", "3600 MW"));
    try testing.expect(try agreeText("3600兆瓦", "3.6 GW"));
    try testing.expect(try agreeText("120万千瓦", "1,200-megawatt"));
    try testing.expect(try agreeText("120万千瓦", "1200 МВт"));
    try testing.expect(try agreeText("171亿千瓦时", "17.1 TWh"));
    try testing.expect(try agreeText("171亿千瓦时", "17.1 billion kWh"));
    try testing.expect(try agreeText("171亿度", "17,1 млрд кВт·ч"));
    try testing.expect(try agreeText("650亿立方米", "65 bcm"));
    try testing.expect(try agreeText("650亿立方米", "65 billion cubic meters"));
    try testing.expect(try agreeText("650亿立方米", "65 млрд м³"));
    try testing.expect(try agreeText("356亿立方米", "35,6 млрд м3"));
    try testing.expect(try agreeText("1.2亿吨", "120 million tonnes"));
    try testing.expect(try agreeText("1.2亿吨", "120 млн т"));
    try testing.expect(try agreeText("3000公里", "3,000 km"));
    try testing.expect(try agreeText("1.4万平方公里", "14 000 км²"));
    try testing.expect(try agreeText("40亿美元", "4 billion dollars"));
    try testing.expect(try agreeText("40亿美元", "USD 4 billion"));
    try testing.expect(try agreeText("40亿美元", "$4 bn"));
    try testing.expect(try agreeText("5000万欧元", "€50m"));
    try testing.expect(try agreeText("350万", "3.5 mn"));
    // 只有一边写了单位时按写出的数比较
    try testing.expect(try agreeText("40亿美元", "4 billion"));
}

test "不符：量纲不同、币种不同、数不对（O1）" {
    try testing.expect(!try agreeText("171亿千瓦", "17.1 billion kWh"));
    try testing.expect(!try agreeText("3600千瓦", "3600 kWh"));
    try testing.expect(!try agreeText("40亿美元", "4 billion euros"));
    try testing.expect(!try agreeText("40亿元", "4 billion dollars"));
    try testing.expect(!try agreeText("360万千瓦", "3,800 MW"));
    try testing.expect(!try agreeText("36万千瓦", "3,600 MW"));
    try testing.expect(!try agreeText("3000公里", "3,000 miles"));
    try testing.expect(!try agreeText("650亿立方米", "65 млрд т"));
}

test "写法（O2）：按语言读小数逗号与千位空格" {
    try testing.expectEqual(Style.comma, detectStyle("добыли 35,6 млрд м3 природного газа").?);
    try testing.expectEqual(Style.point, detectStyle("The plant has a capacity of 1,200 MW and the grid is weak.").?);
    try testing.expectEqual(Style.comma_dot, detectStyle("Der Umsatz ist mit 3,5 Mrd. Euro und damit von Jahr zu Jahr gestiegen.").?);
    try testing.expectEqual(Style.point, detectStyle("罗贡电站装机360万千瓦").?);
    try testing.expect(detectStyle("35,6") == null);

    var n = try expectOne("добыли 35,6 млрд м3 газа", 3.56e10, .plain, 1e8);
    try testing.expectEqual(Dim.volume, n.dim);
    _ = try expectOne("около 1 200 человек", 1200, .plain, 100);
    _ = try expectOne("около 1\u{00A0}200 человек", 1200, .plain, 100);
    _ = try expectOne("рост в 2,5 раза", 2.5, .plain, 0.1);
    _ = try expectOne("курс USD 77.9568", 77.9568, .plain, 0.0001);
    _ = try expectOne("共1\u{202F}200人", 1200, .plain, 100);
    _ = try expectOne("capacity of 1,200 MW", 1200, .plain, 100);
    n = try expectOne("Der Umsatz ist mit 1.200,5 Mio. Euro und damit gestiegen.", 1.2005e9, .plain, 1e5);
    try testing.expectEqualStrings("EUR", n.currency);
    // 西里尔文里第一组超过三位的不并（“в 2024 году”与后面的数不连）
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ns = try extract(arena_state.allocator(), "в 2024 500 тысяч человек, в 2023, 2024 годах");
    try testing.expectEqual(@as(usize, 4), ns.len);
    try expectNear(2024, ns[0].value);
    try expectNear(5e5, ns[1].value);
}

test "范围（O2）：前一端按后一端补数级、单位与百分号" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ns = try extract(a, "к 2030 году 10—11 млрд м³ в год");
    try testing.expectEqual(@as(usize, 3), ns.len);
    try expectNear(1e10, ns[1].base());
    try testing.expectEqual(Dim.volume, ns[1].dim);
    try expectNear(1.1e10, ns[2].base());
    ns = try extract(a, "loads that reached 105–123 percent of the permissible values");
    try testing.expectEqual(@as(usize, 2), ns.len);
    try testing.expectEqual(Kind.percent, ns[0].kind);
    try testing.expectEqual(Kind.percent, ns[1].kind);
    ns = try extract(a, "between 105 and 123 percent");
    try testing.expectEqual(Kind.percent, ns[0].kind);
    ns = try extract(a, "3000至3500公里");
    try testing.expectEqual(Dim.length, ns[0].dim);
    ns = try extract(a, "40亿至50亿美元");
    try testing.expectEqualStrings("USD", ns[0].currency);
    ns = try extract(a, "1至2万人");
    try expectNear(1e4, ns[0].value);
    // 前一端比后一端（不计数级）大时不补数级
    ns = try extract(a, "from 1200 to 1.5 million");
    try expectNear(1200, ns[0].value);
    // 年份之间的连字符不影响
    ns = try extract(a, "2023-2024");
    try expectNear(2023, ns[0].value);
    try testing.expectEqual(Dim.none, ns[0].dim);

    try testing.expect(try agreeText("105%至123%", "reached 105–123 percent of"));
    try testing.expect(try agreeText("100亿-110亿立方米", "10—11 млрд м³"));
}

test "拼写出来的英文数（O2）" {
    var n = try expectUnit("just over ten billion cubic meters of water", 1e10, .volume, 1e10);
    try testing.expect(n.approx);
    n = try expectUnit("approximately seven billion cubic meters", 7e9, .volume, 7e9);
    try testing.expect(n.approx);
    _ = try expectOne("twenty-five million people", 2.5e7, .plain, 1e6);
    _ = try expectOne("ten percent", 10, .percent, 10);
    try expectNone("six turbines");
    try expectNone("someone often");
    try testing.expect(try agreeText("略超100亿立方米", "just over ten billion cubic meters"));
}

test "修饰词（O2）：约数按末位取整" {
    var n = try expectOne("略超100亿", 1e10, .plain, 1e10);
    try testing.expect(n.approx);
    n = try expectOne("逾50%", 50, .percent, 10);
    try testing.expect(n.approx);
    n = try expectOne("不到50%", 50, .percent, 10);
    try testing.expect(n.approx);
    n = try expectOne("50%上下", 50, .percent, 10);
    try testing.expect(n.approx);
    n = try expectOne("100万千瓦左右", 1e6, .plain, 1e6);
    try testing.expect(n.approx);
    n = try expectOne("около 40%", 40, .percent, 10);
    try testing.expect(n.approx);
    try testing.expect(try agreeText("约40%", "38.6%"));
    try testing.expect(try agreeText("近50%", "47%"));
    try testing.expect(!try agreeText("50%", "47%"));
    try testing.expect(try agreeText("略超100亿", "10.3 billion"));
}

test "unitScale：计量单位" {
    var s = unitScale("亿立方米");
    try expectNear(1e8, s.factor);
    try testing.expectEqual(Dim.volume, s.dim);
    s = unitScale("万千瓦");
    try expectNear(1e4, s.factor);
    try testing.expectEqual(Dim.power, s.dim);
    try expectNear(1e3, s.unit_factor);
    s = unitScale("MW");
    try expectNear(1, s.factor);
    try expectNear(1e6, s.unit_factor);
    s = unitScale("亿美元");
    try testing.expectEqualStrings("USD", s.currency);
    s = unitScale("million tonnes");
    try expectNear(1e6, s.factor);
    try testing.expectEqual(Dim.mass, s.dim);
}

test "外文的月份（O2）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ns = try extract(a, "In a December 9 address to the population");
    try testing.expectEqual(@as(usize, 2), ns.len);
    try expectNear(12, ns[0].value);
    try expectNear(9, ns[1].value);
    ns = try extract(a, "importing power from China in December 2027 through");
    try expectNear(12, ns[0].value);
    ns = try extract(a, "since 28 January 2021.");
    try testing.expectEqual(@as(usize, 3), ns.len);
    try expectNear(1, ns[1].value);
    ns = try extract(a, "on Dec. 9");
    try expectNear(12, ns[0].value);
    ns = try extract(a, "Президент выступил 9 декабря, а в октябре 2026 года добыча упала");
    try testing.expectEqual(@as(usize, 4), ns.len);
    try expectNear(12, ns[1].value);
    try expectNear(10, ns[2].value);
    // 不挨着数字的月名、小写的 may 不算
    try expectNone("In June the ministers met.");
    _ = try expectOne("prices may 5", 5, .plain, 1);
    try testing.expect(try agreeText("12月", "In a December 9 address"));
    try testing.expect(!try agreeText("11月", "In a December 9 address"));
}

fn expectSplit(text: []const u8, prefix: []const u8, number: []const u8, unit_text: []const u8, suffix: []const u8) !void {
    const s = splitDisplay(text) orelse {
        std.debug.print("“{s}”拆不出数字\n", .{text});
        return error.TestUnexpectedResult;
    };
    testing.expectEqualStrings(prefix, s.prefix) catch |e| {
        std.debug.print("“{s}”的 prefix\n", .{text});
        return e;
    };
    testing.expectEqualStrings(number, s.number) catch |e| {
        std.debug.print("“{s}”的 number\n", .{text});
        return e;
    };
    testing.expectEqualStrings(unit_text, s.unit) catch |e| {
        std.debug.print("“{s}”的 unit\n", .{text});
        return e;
    };
    testing.expectEqualStrings(suffix, s.suffix) catch |e| {
        std.debug.print("“{s}”的 suffix\n", .{text});
        return e;
    };
    // 四段按顺序拼起来等于原文，且都是原文的切片
    try testing.expectEqual(@intFromPtr(text.ptr), @intFromPtr(s.prefix.ptr));
    try testing.expectEqual(@intFromPtr(s.prefix.ptr) + s.prefix.len, @intFromPtr(s.number.ptr));
    try testing.expectEqual(@intFromPtr(s.number.ptr) + s.number.len, @intFromPtr(s.unit.ptr));
    try testing.expectEqual(@intFromPtr(s.unit.ptr) + s.unit.len, @intFromPtr(s.suffix.ptr));
    try testing.expectEqual(text.len, s.prefix.len + s.number.len + s.unit.len + s.suffix.len);
}

test "splitDisplay：数字卡的数字与单位（B1）" {
    try expectSplit("360万千瓦", "", "360万", "千瓦", "");
    try expectSplit("约1.2万亿日元", "约", "1.2万亿", "日元", "");
    try expectSplit("3000至3500公里", "", "3000至3500", "公里", "");
    try expectSplit("40亿至50亿美元", "", "40亿至50亿", "美元", "");
    try expectSplit("略超100亿", "略超", "100亿", "", "");
    try expectSplit("65%", "", "65", "%", "");
    try expectSplit("2027年度", "", "2027", "年度", "");
    try expectSplit("650亿立方米", "", "650亿", "立方米", "");
    try expectSplit("105%至123%", "", "105%至123", "%", "");
    try expectSplit("100亿-110亿立方米", "", "100亿-110亿", "立方米", "");
    try expectSplit("70%以上", "", "70", "%", "以上");
    try expectSplit("近300人左右", "近", "300", "人", "左右");
    try expectSplit("超过2507万人次", "超过", "2507万", "人次", "");
    try expectSplit("18个月至两年", "", "18个月至两", "年", "");
    try expectSplit("逾 3,600 MW", "逾 ", "3,600", " MW", "");
    try expectSplit("1976年", "", "1976", "年", "");
    try testing.expect(splitDisplay("哈吉、乌吉") == null);
    try testing.expect(splitDisplay("") == null);
}
