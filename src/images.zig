//! 找图（K2 find_images、V6、P2）：从原文网页里找候选图片，尽量取最大的版本，附说明文字，去重。
//!
//! 候选的来源，按先后：og:image 与 twitter:image（连同 og:image:width/height、og:image:alt）；JSON-LD 里的
//! image（字符串、对象、数组，ImageObject 的 url、contentUrl、width、height、caption；作者头像与标志不要）；
//! 正文的 <img>（连同 srcset、<picture><source srcset>）。正文图只取：与上面同一张的，在带 <figcaption> 的
//! <figure> 里或旁边有 caption 类说明的，或地址带日期、与文章日期相差三天以内的；链到别的网页的缩略图（推荐位、
//! 侧栏）、很小的图（头像、图标）与电子版的版面图不取。地址去掉尺寸记号后相同的算同一张，合成一组，记下各个尺寸。
//!
//! 每组先试从地址推出来的大图（?w=、?width=、&h=、?resize=、/resize/WxH/、/w_640/、/640x360/、_640x360.、
//! /thumb/…/640px- 一类），取不到或不比已知的大，就退回网页给的最大的那个。文件名像标志、图标、分享图、占位图的
//! 不要。下载后量原图像素，转成 JPEG，长边不超过 2400（底图层的宽）；宽不足 400、高不足 200、长宽比在 0.6～2.6
//! 之外，或灰度熵低于 0.4（大面积纯色）的丢掉。
//!
//! 去重：64 位 dHash（缩到 9×8 灰度，比相邻像素），汉明距离不超过 6、长宽比相差不到 15% 的算同一张，留像素多的，
//! 被合并的记在 merged 里。同一目录里以前从别的原文找到的图也参加比较（不同网站转载的同一张图）。宽度不到 800
//! 像素的图带 small 与警告，排在大图后面。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const sys = @import("sys.zig");
const utf8 = @import("utf8.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36";

/// 推大图时要的宽度（成片 1920 宽）。
pub const target_width: u32 = 1920;
/// 存下的 JPEG 长边上限：底图层按 1.25 倍渲染，1920×1.25 = 2400。
const max_edge: u32 = 2400;
/// 宽度不到这个数的图，画面上会发虚。
pub const small_width: u32 = 800;
/// dHash 的汉明距离不超过它、长宽比相差不到 max_ratio_diff 的，算同一张图。
pub const same_distance: u32 = 6;
const max_ratio_diff: f64 = 0.15;
/// 说明文字最多几个字。
pub const caption_chars: usize = 120;
/// 一组候选最多试几个网页给的尺寸（推出来的大图另算，最多两个）。
const tries_per_group: usize = 3;
/// 正文里最多取几张图（不算与 og:image、JSON-LD 同一张的）。
const max_body_groups: usize = 6;
/// 下载图片的总时限（秒）：到了就不再试新的候选。
const deadline_s: f64 = 150;

// ───────────────────────────── HTML ─────────────────────────────

pub const Token = struct {
    kind: Kind,
    /// 标签名（小写），开标签与闭标签用。
    name: []const u8 = "",
    attrs: []const [2][]const u8 = &.{},
    /// 文字，或 script、style 的原样内容。
    text: []const u8 = "",
    self_closing: bool = false,

    pub const Kind = enum { open, close, text, raw };
};

fn lower(a: Allocator, s: []const u8) []const u8 {
    const out = a.alloc(u8, s.len) catch return s;
    return std.ascii.lowerString(out, s);
}

fn indexOfIgnoreCasePos(h: []const u8, start: usize, needle: []const u8) ?usize {
    var i = start;
    while (i + needle.len <= h.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(h[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn containsIgnoreCase(h: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCasePos(h, 0, needle) != null;
}

/// 粗略地把网页切成开标签、闭标签、文字；注释丢掉，script 与 style 的内容原样留一段（JSON-LD 要用）。
pub fn tokenize(a: Allocator, html: []const u8) ![]Token {
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < html.len) {
        const lt = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
        if (lt > i) try out.append(a, .{ .kind = .text, .text = html[i..lt] });
        if (lt + 1 >= html.len) break;
        i = lt + 1;
        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            i = if (std.mem.indexOfPos(u8, html, lt + 4, "-->")) |e| e + 3 else html.len;
            continue;
        }
        if (html[i] == '!' or html[i] == '?') {
            i = if (std.mem.indexOfScalarPos(u8, html, i, '>')) |e| e + 1 else html.len;
            continue;
        }
        const closing = html[i] == '/';
        if (closing) i += 1;
        var j = i;
        while (j < html.len and (std.ascii.isAlphanumeric(html[j]) or html[j] == '-' or html[j] == ':')) j += 1;
        if (j == i) continue;
        const name = lower(a, html[i..j]);
        if (closing) {
            i = if (std.mem.indexOfScalarPos(u8, html, j, '>')) |e| e + 1 else html.len;
            try out.append(a, .{ .kind = .close, .name = name });
            continue;
        }
        var attrs: std.ArrayList([2][]const u8) = .empty;
        while (j < html.len and html[j] != '>') {
            while (j < html.len and (std.ascii.isWhitespace(html[j]) or html[j] == '/')) j += 1;
            if (j >= html.len or html[j] == '>') break;
            const ks = j;
            while (j < html.len and !std.ascii.isWhitespace(html[j]) and html[j] != '=' and html[j] != '>' and html[j] != '/') j += 1;
            const key = lower(a, html[ks..j]);
            while (j < html.len and std.ascii.isWhitespace(html[j])) j += 1;
            var val: []const u8 = "";
            if (j < html.len and html[j] == '=') {
                j += 1;
                while (j < html.len and std.ascii.isWhitespace(html[j])) j += 1;
                if (j < html.len and (html[j] == '"' or html[j] == '\'')) {
                    const q = html[j];
                    const vs = j + 1;
                    const ve = std.mem.indexOfScalarPos(u8, html, vs, q) orelse html.len;
                    val = html[vs..ve];
                    j = @min(html.len, ve + 1);
                } else {
                    const vs = j;
                    while (j < html.len and !std.ascii.isWhitespace(html[j]) and html[j] != '>') j += 1;
                    val = html[vs..j];
                }
            }
            if (key.len > 0) try attrs.append(a, .{ key, val });
            if (j == ks) j += 1;
        }
        const self_closing = j > 0 and j <= html.len and html[j - 1] == '/';
        i = @min(html.len, j + 1);
        try out.append(a, .{ .kind = .open, .name = name, .attrs = attrs.items, .self_closing = self_closing });
        if (std.mem.eql(u8, name, "script") or std.mem.eql(u8, name, "style")) {
            const end_tag = if (name[1] == 'c') "</script" else "</style";
            const e = indexOfIgnoreCasePos(html, i, end_tag) orelse html.len;
            try out.append(a, .{ .kind = .raw, .text = html[i..e] });
            i = e;
        }
    }
    return out.items;
}

pub fn attr(t: Token, key: []const u8) ?[]const u8 {
    for (t.attrs) |kv| if (std.mem.eql(u8, kv[0], key)) return kv[1];
    return null;
}

fn isOpen(t: Token, name: []const u8) bool {
    return t.kind == .open and std.mem.eql(u8, t.name, name);
}

fn isVoid(name: []const u8) bool {
    const void_tags = [_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr", "param" };
    for (void_tags) |v| if (std.mem.eql(u8, name, v)) return true;
    return false;
}

/// 外层元素（开标签的下标）：往回数，跳过已经闭合的元素。没闭合的 <p>、<li> 会让结果偏外一层，找说明文字够用。
fn parentOf(ts: []const Token, i: usize) ?usize {
    var depth: usize = 0;
    var k = i;
    var steps: usize = 0;
    while (k > 0 and steps < 3000) : (steps += 1) {
        k -= 1;
        const t = ts[k];
        switch (t.kind) {
            .close => depth += 1,
            .open => {
                if (t.self_closing or isVoid(t.name)) continue;
                if (depth == 0) return k;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// 开标签对应的闭标签下标（只数同名的标签）；找不到时到文末。
fn closeOf(ts: []const Token, o: usize) usize {
    const name = ts[o].name;
    var depth: usize = 0;
    var k = o + 1;
    while (k < ts.len and k < o + 5000) : (k += 1) {
        const t = ts[k];
        if (!std.mem.eql(u8, t.name, name)) continue;
        if (t.kind == .open and !t.self_closing) {
            depth += 1;
        } else if (t.kind == .close) {
            if (depth == 0) return k;
            depth -= 1;
        }
    }
    return k;
}

/// 两个下标之间的文字（去标签、解实体、合并空白）。
fn textBetween(a: Allocator, ts: []const Token, o: usize, c: usize) []const u8 {
    if (c <= o + 1) return "";
    var buf: std.ArrayList(u8) = .empty;
    for (ts[o + 1 .. @min(c, ts.len)]) |t| {
        if (t.kind != .text) continue;
        buf.appendSlice(a, t.text) catch break;
        buf.append(a, ' ') catch break;
        if (buf.items.len > 4000) break;
    }
    return squash(a, decodeEntities(a, buf.items));
}

fn entity(e: []const u8) ?u21 {
    if (e.len >= 2 and e[0] == '#') {
        const v = if (e[1] == 'x' or e[1] == 'X') std.fmt.parseInt(u21, e[2..], 16) else std.fmt.parseInt(u21, e[1..], 10);
        const cp = v catch return null;
        if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return null;
        return cp;
    }
    const names = [_]struct { []const u8, u21 }{
        .{ "amp", '&' },      .{ "lt", '<' },        .{ "gt", '>' },       .{ "quot", '"' },     .{ "apos", '\'' },
        .{ "nbsp", ' ' },     .{ "hellip", 0x2026 }, .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "lsquo", 0x2018 },
        .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201C },  .{ "rdquo", 0x201D }, .{ "middot", 0xB7 },  .{ "laquo", 0xAB },
        .{ "raquo", 0xBB },   .{ "copy", 0xA9 },     .{ "times", 0xD7 },
    };
    for (names) |n| if (std.mem.eql(u8, e, n[0])) return n[1];
    return null;
}

/// 解 HTML 实体（&amp;、&#38;、&#x2F;、&nbsp; 等）。
pub fn decodeEntities(a: Allocator, s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ';')) |semi| if (semi - i <= 10) {
                if (entity(s[i + 1 .. semi])) |cp| {
                    var buf: [4]u8 = undefined;
                    out.appendSlice(a, utf8.encode(&buf, cp)) catch return s;
                    i = semi + 1;
                    continue;
                }
            };
        }
        out.append(a, s[i]) catch return s;
        i += 1;
    }
    return out.items;
}

/// 合并空白（含全角空格、不换行空格），去掉首尾空白。
fn squash(a: Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = utf8.iter(s);
    var space = false;
    while (it.next()) |c| {
        if (utf8.isSpace(c.cp)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) out.append(a, ' ') catch return s;
        space = false;
        out.appendSlice(a, s[c.start..c.end]) catch return s;
    }
    return out.items;
}

/// 截到 n 个字，截掉了就加“…”。
pub fn clip(a: Allocator, s: []const u8, n: usize) []const u8 {
    var it = utf8.iter(s);
    var k: usize = 0;
    while (it.next()) |c| {
        k += 1;
        if (k > n) return std.fmt.allocPrint(a, "{s}…", .{std.mem.trimEnd(u8, s[0..c.start], " ,，、;；:：")}) catch s;
    }
    return s;
}

/// 整理说明文字：解实体、合并空白、截长；没有字母或汉字的（只有标点数字）不要。
pub fn cleanCaption(a: Allocator, raw: []const u8) ?[]const u8 {
    const s = squash(a, decodeEntities(a, raw));
    var letters: usize = 0;
    var it = utf8.iter(s);
    while (it.next()) |c| {
        if (c.cp < 0x80) {
            if (std.ascii.isAlphabetic(@intCast(c.cp))) letters += 1;
        } else if (c.cp >= 0xC0 and !(c.cp >= 0x2000 and c.cp <= 0x2BFF) and !(c.cp >= 0x3000 and c.cp <= 0x303F) and !(c.cp >= 0xFF00 and c.cp <= 0xFF20)) {
            letters += 1;
        }
    }
    if (letters < 2) return null;
    return clip(a, s, caption_chars);
}

/// alt 与 title 里常见的空话与文件名不当说明。
fn usefulAlt(a: Allocator, s: []const u8) bool {
    const l = lower(a, std.mem.trim(u8, s, " \t\r\n"));
    const useless = [_][]const u8{ "image", "photo", "picture", "img", "thumbnail", "featured image", "图片", "照片", "配图", "이미지", "사진", "写真", "画像", "図版", "写真・図版", "фото", "изображение" };
    for (useless) |u| if (std.mem.eql(u8, l, u)) return false;
    for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".webp", ".gif" }) |ext| if (std.mem.endsWith(u8, l, ext)) return false;
    return true;
}

// ───────────────────────────── 网页里的图 ─────────────────────────────

pub const Origin = enum { body, jsonld, meta };

/// 说明文字的来历，按可信程度排：figcaption 最好，其次 JSON-LD 或 caption 类元素里的说明，再次 alt、title，
/// 最后是图片所在元素里的短文字。
pub const CaptionFrom = enum { figcaption, caption, alt, title, nearby, none };

pub const Variant = struct {
    url: []const u8,
    /// 网页声明的宽高（srcset 的 w、og:image:width、JSON-LD 的 width）；0 是不知道。
    width: u32 = 0,
    height: u32 = 0,
    origin: Origin = .body,
};

pub const Caption = struct { text: []const u8 = "", from: CaptionFrom = .none };

/// 一张图（可能有几个尺寸的地址）。
pub const Candidate = struct {
    origin: Origin,
    variants: std.ArrayList(Variant) = .empty,
    keys: std.ArrayList([]const u8) = .empty,
    caption: Caption = .{},

    fn addVariant(c: *Candidate, a: Allocator, v: Variant) !void {
        for (c.variants.items) |*old| if (std.mem.eql(u8, old.url, v.url)) {
            if (v.width > old.width) {
                old.width = v.width;
                old.height = v.height;
            }
            return;
        };
        try c.variants.append(a, v);
        try c.keys.append(a, imageKey(a, v.url));
    }

    fn setCaption(c: *Candidate, cap: Caption) void {
        if (cap.text.len > 0 and @intFromEnum(cap.from) < @intFromEnum(c.caption.from)) c.caption = cap;
    }
};

pub const Groups = struct {
    a: Allocator,
    list: std.ArrayList(Candidate) = .empty,

    fn find(g: *const Groups, variants: []const Variant) ?usize {
        for (variants) |v| {
            const k = imageKey(g.a, v.url);
            for (g.list.items, 0..) |c, i| for (c.keys.items) |ck| if (std.mem.eql(u8, ck, k)) return i;
        }
        return null;
    }

    fn merge(g: *Groups, i: usize, variants: []const Variant, cap: Caption) !void {
        const c = &g.list.items[i];
        for (variants) |v| try c.addVariant(g.a, v);
        c.setCaption(cap);
    }

    fn add(g: *Groups, origin: Origin, variants: []const Variant, cap: Caption) !void {
        if (variants.len == 0) return;
        if (g.find(variants)) |i| return g.merge(i, variants, cap);
        try g.list.append(g.a, .{ .origin = origin });
        try g.merge(g.list.items.len - 1, variants, cap);
    }
};

fn parseU32(s: []const u8) u32 {
    const t = std.mem.trim(u8, s, " \t\r\n\"'");
    var e: usize = 0;
    while (e < t.len and std.ascii.isDigit(t[e])) e += 1;
    const v = std.fmt.parseInt(u32, t[0..e], 10) catch return 0;
    return if (v < 100_000) v else 0;
}

pub const MetaImage = struct { v: Variant, alt: []const u8 = "" };

/// og:image 与 twitter:image，连同声明的宽高与 og:image:alt、twitter:image:alt。
pub fn metaImages(a: Allocator, ts: []const Token) ![]MetaImage {
    var out: std.ArrayList(MetaImage) = .empty;
    var og: ?usize = null;
    var tw: ?usize = null;
    var pending_w: u32 = 0;
    var pending_h: u32 = 0;
    for (ts) |t| {
        if (!isOpen(t, "meta")) continue;
        const key = lower(a, attr(t, "property") orelse attr(t, "name") orelse continue);
        const content = std.mem.trim(u8, attr(t, "content") orelse continue, " \t\r\n");
        if (std.mem.eql(u8, key, "og:image") or std.mem.eql(u8, key, "og:image:url") or std.mem.eql(u8, key, "og:image:secure_url")) {
            if (content.len == 0) continue;
            const u = decodeEntities(a, content);
            if (og) |k| if (std.mem.eql(u8, out.items[k].v.url, u)) continue;
            try out.append(a, .{ .v = .{ .url = u, .width = pending_w, .height = pending_h, .origin = .meta } });
            pending_w = 0;
            pending_h = 0;
            og = out.items.len - 1;
        } else if (std.mem.eql(u8, key, "og:image:width")) {
            if (og) |k| out.items[k].v.width = parseU32(content) else pending_w = parseU32(content);
        } else if (std.mem.eql(u8, key, "og:image:height")) {
            if (og) |k| out.items[k].v.height = parseU32(content) else pending_h = parseU32(content);
        } else if (std.mem.eql(u8, key, "og:image:alt")) {
            if (og) |k| out.items[k].alt = content;
        } else if (std.mem.eql(u8, key, "twitter:image") or std.mem.eql(u8, key, "twitter:image:src")) {
            if (content.len == 0) continue;
            try out.append(a, .{ .v = .{ .url = decodeEntities(a, content), .origin = .meta } });
            tw = out.items.len - 1;
        } else if (std.mem.eql(u8, key, "twitter:image:alt")) {
            if (tw) |k| out.items[k].alt = content;
        }
    }
    return out.items;
}

pub fn siteName(ts: []const Token) ?[]const u8 {
    for (ts) |t| {
        if (!isOpen(t, "meta")) continue;
        const key = attr(t, "property") orelse continue;
        if (std.ascii.eqlIgnoreCase(key, "og:site_name")) return attr(t, "content");
    }
    return null;
}

// ───────────── JSON-LD ─────────────

pub const LdImage = struct { url: []const u8, width: u32 = 0, height: u32 = 0, caption: []const u8 = "" };

fn ldNumber(v: ?json.Value) u32 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |n| if (n > 0 and n < 100_000) @intCast(n) else 0,
        .float => |f| if (f > 0 and f < 100_000) @intFromFloat(f) else 0,
        .string, .number_string => |s| parseU32(s),
        .object => |o| ldNumber(o.get("value")),
        else => 0,
    };
}

fn ldTypeIs(o: json.ObjectMap, names: []const []const u8) bool {
    const t = o.get("@type") orelse return false;
    switch (t) {
        .string => |s| {
            for (names) |n| if (std.mem.eql(u8, s, n)) return true;
        },
        .array => |arr| for (arr.items) |x| if (x == .string) {
            for (names) |n| if (std.mem.eql(u8, x.string, n)) return true;
        },
        else => {},
    }
    return false;
}

fn looksLikeImageUrl(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "http") and !std.mem.startsWith(u8, s, "//")) return false;
    if (std.mem.indexOfScalar(u8, s, '#') != null) return false;
    const p = s[0 .. std.mem.indexOfScalar(u8, s, '?') orelse s.len];
    for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".webp" }) |ext| if (std.ascii.endsWithIgnoreCase(p, ext)) return true;
    return false;
}

fn ldImageObject(a: Allocator, o: json.ObjectMap, out: *std.ArrayList(LdImage)) void {
    if (common.str(o, "@id")) |id| if (containsIgnoreCase(id, "logo")) return;
    const w = ldNumber(o.get("width"));
    const h = ldNumber(o.get("height"));
    const cap = common.str(o, "caption") orelse "";
    var any = false;
    const content = common.str(o, "contentUrl");
    if (content) |u| {
        out.append(a, .{ .url = u, .width = w, .height = h, .caption = cap }) catch {};
        any = true;
    }
    if (common.str(o, "url")) |u| if (content == null or !std.mem.eql(u8, u, content.?)) {
        out.append(a, .{ .url = u, .width = w, .height = h, .caption = cap }) catch {};
        any = true;
    };
    // 只有 @id 的引用：@id 本身就是图片地址时才算（Yoast 常这样写）。
    if (!any) if (common.str(o, "@id")) |id| if (looksLikeImageUrl(id)) out.append(a, .{ .url = id, .width = w, .height = h, .caption = cap }) catch {};
}

fn ldImageValue(a: Allocator, v: json.Value, out: *std.ArrayList(LdImage)) void {
    switch (v) {
        .string => |s| out.append(a, .{ .url = s }) catch {},
        .array => |arr| for (arr.items) |x| ldImageValue(a, x, out),
        .object => |o| ldImageObject(a, o, out),
        else => {},
    }
}

fn ldWalk(a: Allocator, v: json.Value, out: *std.ArrayList(LdImage), depth: u8) void {
    if (depth > 16) return;
    switch (v) {
        .array => |arr| for (arr.items) |x| ldWalk(a, x, out, depth + 1),
        .object => |o| {
            // 作者、机构、网站的 image 是头像与标志。
            if (ldTypeIs(o, &.{ "Person", "Organization", "NewsMediaOrganization", "Corporation", "WebSite", "Brand" })) return;
            if (ldTypeIs(o, &.{"ImageObject"})) return ldImageObject(a, o, out);
            var it = o.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                const skip = [_][]const u8{ "logo", "author", "publisher", "creator", "sourceOrganization", "brand", "copyrightHolder", "potentialAction" };
                var skipped = false;
                for (skip) |s| if (std.mem.eql(u8, k, s)) {
                    skipped = true;
                };
                if (skipped) continue;
                if (std.mem.eql(u8, k, "image") or std.mem.eql(u8, k, "thumbnailUrl") or std.mem.eql(u8, k, "primaryImageOfPage") or std.mem.eql(u8, k, "associatedMedia")) {
                    ldImageValue(a, e.value_ptr.*, out);
                    continue;
                }
                ldWalk(a, e.value_ptr.*, out, depth + 1);
            }
        },
        else => {},
    }
}

/// 一段 JSON-LD 文字里的图。写坏了的（不是合法 JSON）当没有。
pub fn ldImages(a: Allocator, text: []const u8) []LdImage {
    var s = std.mem.trim(u8, text, " \t\r\n");
    for ([_][]const u8{ "<!--", "//<![CDATA[", "<![CDATA[" }) |p| if (std.mem.startsWith(u8, s, p)) {
        s = std.mem.trim(u8, s[p.len..], " \t\r\n");
    };
    for ([_][]const u8{ "-->", "//]]>", "]]>" }) |p| if (std.mem.endsWith(u8, s, p)) {
        s = std.mem.trim(u8, s[0 .. s.len - p.len], " \t\r\n");
    };
    const v = common.parse(a, s) catch return &.{};
    var out: std.ArrayList(LdImage) = .empty;
    ldWalk(a, v, &out, 0);
    return out.items;
}

// ───────────── 尺寸记号 ─────────────

const UrlParts = struct { origin: []const u8, path: []const u8, query: []const u8 };

fn splitUrl(u: []const u8) UrlParts {
    const v = u[0 .. std.mem.indexOfScalar(u8, u, '#') orelse u.len];
    const host_start = if (std.mem.indexOf(u8, v, "://")) |k| k + 3 else 0;
    const path_start = std.mem.indexOfAnyPos(u8, v, host_start, "/?") orelse v.len;
    const q = std.mem.indexOfScalarPos(u8, v, path_start, '?') orelse v.len;
    return .{ .origin = v[0..path_start], .path = v[path_start..q], .query = if (q < v.len) v[q + 1 ..] else "" };
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// “640x360” 这样的一段。
fn sizePair(s: []const u8) ?[2]u32 {
    const x = std.mem.indexOfAny(u8, s, "xX") orelse return null;
    const w = s[0..x];
    const h = s[x + 1 ..];
    if (w.len < 2 or w.len > 4 or h.len < 2 or h.len > 4 or !allDigits(w) or !allDigits(h)) return null;
    return .{ std.fmt.parseInt(u32, w, 10) catch return null, std.fmt.parseInt(u32, h, 10) catch return null };
}

/// 文件名末尾的“-640x360”“_640x360”：返回去掉它之后的长度。
fn suffixSize(stem: []const u8) ?struct { cut: usize, w: u32, h: u32 } {
    const k = std.mem.lastIndexOfAny(u8, stem, "-_") orelse return null;
    const wh = sizePair(stem[k + 1 ..]) orelse return null;
    if (k == 0) return null;
    return .{ .cut = k, .w = wh[0], .h = wh[1] };
}

/// Cloudinary 一类的变换段（w_640,h_360,c_fill）：每项都是“字母_值”。
fn transformSegment(seg: []const u8) bool {
    if (seg.len < 3) return false;
    var it = std.mem.splitScalar(u8, seg, ',');
    var has_size = false;
    while (it.next()) |p| {
        const u = std.mem.indexOfScalar(u8, p, '_') orelse return false;
        if (u == 0 or u > 3 or u + 1 >= p.len) return false;
        for (p[0..u]) |c| if (!std.ascii.isLower(c)) return false;
        if ((std.mem.eql(u8, p[0..u], "w") or std.mem.eql(u8, p[0..u], "h")) and allDigits(p[u + 1 ..])) has_size = true;
    }
    return has_size;
}

/// 维基共享资源缩略图的末段“640px-Name.jpg”。
fn thumbPx(seg: []const u8) ?u32 {
    const k = std.mem.indexOf(u8, seg, "px-") orelse return null;
    if (!allDigits(seg[0..k])) return null;
    return std.fmt.parseInt(u32, seg[0..k], 10) catch null;
}

const size_params = [_][]const u8{ "w", "h", "width", "height", "resize", "fit", "quality", "q", "auto", "format", "fm", "dpr", "size", "sz", "s", "imwidth", "imformat" };

fn isSizeParam(k: []const u8) bool {
    for (size_params) |p| if (std.ascii.eqlIgnoreCase(k, p)) return true;
    return false;
}

/// 末段像不像一个文件（有图片扩展名，或是很长的散列名）：是的话查询参数只管尺寸与格式，键里不要。
fn distinctiveName(seg: []const u8) bool {
    const l = seg;
    for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".webp", ".gif", ".avif" }) |ext| if (std.ascii.endsWithIgnoreCase(l, ext)) return true;
    for ([_][]const u8{ ".php", ".asp", ".aspx", ".jsp", ".cgi", ".ashx" }) |ext| if (std.ascii.endsWithIgnoreCase(l, ext)) return false;
    return l.len >= 12;
}

/// 地址里写的宽度（尺寸记号推出来的）；没有记号时为 null。
pub fn urlWidth(url: []const u8) ?u32 {
    const p = splitUrl(url);
    var qi = std.mem.splitScalar(u8, p.query, '&');
    while (qi.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        const v = kv[eq + 1 ..];
        if ((std.ascii.eqlIgnoreCase(k, "w") or std.ascii.eqlIgnoreCase(k, "width") or std.ascii.eqlIgnoreCase(k, "imwidth")) and allDigits(v)) return std.fmt.parseInt(u32, v, 10) catch null;
        if (std.ascii.eqlIgnoreCase(k, "resize") or std.ascii.eqlIgnoreCase(k, "fit")) {
            const c = std.mem.indexOfAny(u8, v, ",%") orelse v.len;
            if (allDigits(v[0..c])) return std.fmt.parseInt(u32, v[0..c], 10) catch null;
        }
    }
    var si = std.mem.splitScalar(u8, p.path, '/');
    var buf: [64][]const u8 = undefined;
    var n: usize = 0;
    while (si.next()) |s| {
        if (n == buf.len) break;
        buf[n] = s;
        n += 1;
    }
    const all = buf[0..n];
    for (all, 0..) |s, i| {
        if (std.mem.eql(u8, s, "resize") and i + 1 < all.len) {
            if (sizePair(all[i + 1])) |wh| return wh[0];
            if (allDigits(all[i + 1])) return std.fmt.parseInt(u32, all[i + 1], 10) catch null;
        }
        if (transformSegment(s)) {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |t| if (std.mem.startsWith(u8, t, "w_") and allDigits(t[2..])) return std.fmt.parseInt(u32, t[2..], 10) catch null;
        }
        if (sizePair(s)) |wh| return wh[0];
    }
    if (all.len > 0) {
        const last = all[all.len - 1];
        if (thumbPx(last)) |px| if (std.mem.indexOf(u8, p.path, "/thumb/") != null) return px;
        const dot = std.mem.lastIndexOfScalar(u8, last, '.') orelse last.len;
        if (suffixSize(last[0..dot])) |ss| return ss.w;
    }
    return null;
}

fn scaled(h: u32, w_old: u32, w_new: u32) u32 {
    if (w_old == 0) return h;
    return @intFromFloat(@round(@as(f64, @floatFromInt(h)) * @as(f64, @floatFromInt(w_new)) / @as(f64, @floatFromInt(w_old))));
}

/// 从地址的尺寸记号推出更大的版本（宽 target）；推不出时为空。最多两个，先试的在前。
pub fn biggerUrls(a: Allocator, url: []const u8, target: u32) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const p = splitUrl(url);
    const rest = url[p.origin.len + p.path.len + (if (p.query.len > 0) @as(usize, 1) else 0) + p.query.len ..];

    // 查询参数：w/width 与 h/height，或 resize/fit=W,H。
    if (p.query.len > 0) {
        var w_old: u32 = 0;
        var qi = std.mem.splitScalar(u8, p.query, '&');
        while (qi.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            if ((std.ascii.eqlIgnoreCase(k, "w") or std.ascii.eqlIgnoreCase(k, "width") or std.ascii.eqlIgnoreCase(k, "imwidth")) and allDigits(kv[eq + 1 ..])) {
                w_old = std.fmt.parseInt(u32, kv[eq + 1 ..], 10) catch 0;
            }
        }
        var q: std.ArrayList(u8) = .empty;
        var changed = false;
        qi = std.mem.splitScalar(u8, p.query, '&');
        var first = true;
        while (qi.next()) |kv| {
            if (!first) try q.append(a, '&');
            first = false;
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse {
                try q.appendSlice(a, kv);
                continue;
            };
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            const is_w = std.ascii.eqlIgnoreCase(k, "w") or std.ascii.eqlIgnoreCase(k, "width") or std.ascii.eqlIgnoreCase(k, "imwidth");
            const is_h = std.ascii.eqlIgnoreCase(k, "h") or std.ascii.eqlIgnoreCase(k, "height");
            if (is_w and w_old > 0 and w_old < target) {
                try q.print(a, "{s}={d}", .{ k, target });
                changed = true;
            } else if (is_h and w_old > 0 and w_old < target and allDigits(v)) {
                try q.print(a, "{s}={d}", .{ k, scaled(std.fmt.parseInt(u32, v, 10) catch 0, w_old, target) });
            } else if ((std.ascii.eqlIgnoreCase(k, "resize") or std.ascii.eqlIgnoreCase(k, "fit")) and w_old == 0) {
                // resize=640,360 或 resize=640%2C360
                const sep: []const u8 = if (std.mem.indexOfScalar(u8, v, ',') != null) "," else if (containsIgnoreCase(v, "%2C")) "%2C" else "";
                const c = if (sep.len > 0) indexOfIgnoreCasePos(v, 0, sep).? else v.len;
                const rw = if (allDigits(v[0..c])) std.fmt.parseInt(u32, v[0..c], 10) catch 0 else 0;
                if (rw > 0 and rw < target) {
                    const rh_s = if (c < v.len) v[c + sep.len ..] else "";
                    if (allDigits(rh_s)) {
                        try q.print(a, "{s}={d}{s}{d}", .{ k, target, v[c .. c + sep.len], scaled(std.fmt.parseInt(u32, rh_s, 10) catch 0, rw, target) });
                    } else try q.print(a, "{s}={d}", .{ k, target });
                    changed = true;
                } else try q.appendSlice(a, kv);
            } else try q.appendSlice(a, kv);
        }
        if (changed) try out.append(a, try std.fmt.allocPrint(a, "{s}{s}?{s}{s}", .{ p.origin, p.path, q.items, rest }));
    }

    // 路径：/resize/WxH/、w_640 变换段、/640x360/ 段、维基缩略图、文件名后缀 -640x360。
    var segs: std.ArrayList([]const u8) = .empty;
    var si = std.mem.splitScalar(u8, p.path, '/');
    while (si.next()) |s| try segs.append(a, s);
    const tail = url[p.origin.len + p.path.len ..];
    const join = struct {
        fn f(al: Allocator, origin: []const u8, ss: []const []const u8, t: []const u8) ![]const u8 {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(al, origin);
            for (ss, 0..) |s, i| {
                if (i > 0) try b.append(al, '/');
                try b.appendSlice(al, s);
            }
            try b.appendSlice(al, t);
            return b.items;
        }
    }.f;
    var path_changed = false;
    var new_segs = try a.dupe([]const u8, segs.items);
    for (segs.items, 0..) |s, i| {
        if (std.mem.eql(u8, s, "resize") and i + 1 < segs.items.len) {
            const nx = segs.items[i + 1];
            if (sizePair(nx)) |wh| if (wh[0] < target) {
                new_segs[i + 1] = try std.fmt.allocPrint(a, "{d}x{d}", .{ target, scaled(wh[1], wh[0], target) });
                path_changed = true;
            };
            if (allDigits(nx)) if (std.fmt.parseInt(u32, nx, 10) catch null) |w| if (w < target) {
                new_segs[i + 1] = try std.fmt.allocPrint(a, "{d}", .{target});
                path_changed = true;
            };
            continue;
        }
        if (i > 0 and std.mem.eql(u8, segs.items[i - 1], "resize")) continue;
        if (transformSegment(s)) {
            var w_old: u32 = 0;
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |t| if (std.mem.startsWith(u8, t, "w_") and allDigits(t[2..])) {
                w_old = std.fmt.parseInt(u32, t[2..], 10) catch 0;
            };
            if (w_old > 0 and w_old < target) {
                var b: std.ArrayList(u8) = .empty;
                it = std.mem.splitScalar(u8, s, ',');
                var first = true;
                while (it.next()) |t| {
                    if (!first) try b.append(a, ',');
                    first = false;
                    if (std.mem.startsWith(u8, t, "w_") and allDigits(t[2..])) {
                        try b.print(a, "w_{d}", .{target});
                    } else if (std.mem.startsWith(u8, t, "h_") and allDigits(t[2..])) {
                        try b.print(a, "h_{d}", .{scaled(std.fmt.parseInt(u32, t[2..], 10) catch 0, w_old, target)});
                    } else try b.appendSlice(a, t);
                }
                new_segs[i] = b.items;
                path_changed = true;
            }
            continue;
        }
        if (i + 1 < segs.items.len) if (sizePair(s)) |wh| if (wh[0] < target) {
            new_segs[i] = try std.fmt.allocPrint(a, "{d}x{d}", .{ target, scaled(wh[1], wh[0], target) });
            path_changed = true;
        };
    }
    if (path_changed) try out.append(a, try join(a, p.origin, new_segs, tail));

    if (segs.items.len > 0) {
        const last = segs.items[segs.items.len - 1];
        const thumb_at = std.mem.indexOf(u8, p.path, "/thumb/");
        if (thumb_at != null and thumbPx(last) != null) {
            const px = thumbPx(last).?;
            if (px < target) {
                const k = std.mem.indexOf(u8, last, "px-").?;
                const ns = try a.dupe([]const u8, segs.items);
                ns[ns.len - 1] = try std.fmt.allocPrint(a, "{d}{s}", .{ target, last[k..] });
                try out.append(a, try join(a, p.origin, ns, tail));
            }
            // 原图：去掉 /thumb 与末段。
            var orig: std.ArrayList([]const u8) = .empty;
            for (segs.items[0 .. segs.items.len - 1]) |s| if (!std.mem.eql(u8, s, "thumb")) try orig.append(a, s);
            try out.append(a, try join(a, p.origin, orig.items, tail));
        } else {
            const dot = std.mem.lastIndexOfScalar(u8, last, '.') orelse last.len;
            if (suffixSize(last[0..dot])) |ss| if (ss.w < target) {
                const ns = try a.dupe([]const u8, segs.items);
                ns[ns.len - 1] = try std.fmt.allocPrint(a, "{s}{s}", .{ last[0..ss.cut], last[dot..] });
                try out.append(a, try join(a, p.origin, ns, tail));
            };
        }
    }
    var uniq: std.ArrayList([]const u8) = .empty;
    for (out.items) |u| {
        if (std.mem.eql(u8, u, url)) continue;
        var dup = false;
        for (uniq.items) |x| if (std.mem.eql(u8, x, u)) {
            dup = true;
        };
        if (!dup) try uniq.append(a, u);
        if (uniq.items.len >= 2) break;
    }
    return uniq.items;
}

/// 同一张图的键：去掉协议、www.、尺寸记号（路径里的与查询参数里的）。键相同的地址算同一张图的不同尺寸。
pub fn imageKey(a: Allocator, url: []const u8) []const u8 {
    const p = splitUrl(url);
    var host = p.origin;
    if (std.mem.indexOf(u8, host, "://")) |k| host = host[k + 3 ..];
    if (std.mem.startsWith(u8, host, "//")) host = host[2..];
    if (std.mem.startsWith(u8, host, "www.")) host = host[4..];
    var b: std.ArrayList(u8) = .empty;
    b.appendSlice(a, lower(a, host)) catch return url;
    var segs: std.ArrayList([]const u8) = .empty;
    var si = std.mem.splitScalar(u8, p.path, '/');
    while (si.next()) |s| segs.append(a, s) catch return url;
    const thumb = std.mem.indexOf(u8, p.path, "/thumb/") != null;
    var last_name: []const u8 = "";
    for (segs.items, 0..) |s, i| {
        if (i == 0 and s.len == 0) continue;
        const is_last = i + 1 == segs.items.len;
        if (std.mem.eql(u8, s, "resize") or (i > 0 and std.mem.eql(u8, segs.items[i - 1], "resize"))) continue;
        if (transformSegment(s)) continue;
        if (!is_last and sizePair(s) != null) continue;
        if (thumb and std.mem.eql(u8, s, "thumb")) continue;
        if (thumb and is_last and thumbPx(s) != null) continue;
        var seg = s;
        if (is_last) {
            const dot = std.mem.lastIndexOfScalar(u8, seg, '.') orelse seg.len;
            if (suffixSize(seg[0..dot])) |ss| seg = std.fmt.allocPrint(a, "{s}{s}", .{ seg[0..ss.cut], seg[dot..] }) catch seg;
            last_name = seg;
        }
        b.append(a, '/') catch return url;
        b.appendSlice(a, seg) catch return url;
    }
    if (p.query.len > 0 and !distinctiveName(last_name)) {
        var kept: std.ArrayList(u8) = .empty;
        var qi = std.mem.splitScalar(u8, p.query, '&');
        while (qi.next()) |kv| {
            const k = kv[0 .. std.mem.indexOfScalar(u8, kv, '=') orelse kv.len];
            if (kv.len == 0 or isSizeParam(k)) continue;
            kept.append(a, if (kept.items.len == 0) '?' else '&') catch return url;
            kept.appendSlice(a, kv) catch return url;
        }
        b.appendSlice(a, kept.items) catch return url;
    }
    return b.items;
}

/// srcset（“a.jpg 480w, b.jpg 2x”）。x 描述按 base_width（img 的 width 属性）换成宽度；地址里可以有逗号。
pub fn parseSrcset(a: Allocator, s: []const u8, base_width: u32) ![]Variant {
    var out: std.ArrayList(Variant) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and (std.ascii.isWhitespace(s[i]) or s[i] == ',')) i += 1;
        if (i >= s.len) break;
        const us = i;
        while (i < s.len and !std.ascii.isWhitespace(s[i])) i += 1;
        var url = s[us..i];
        var desc: []const u8 = "";
        if (std.mem.endsWith(u8, url, ",")) {
            url = std.mem.trimEnd(u8, url, ",");
        } else {
            const ds = i;
            while (i < s.len and s[i] != ',') i += 1;
            desc = s[ds..i];
        }
        if (url.len == 0) continue;
        var v: Variant = .{ .url = decodeEntities(a, url) };
        var di = std.mem.tokenizeAny(u8, desc, " \t\r\n");
        while (di.next()) |d| {
            if (d.len < 2) continue;
            const num = d[0 .. d.len - 1];
            switch (d[d.len - 1]) {
                'w' => v.width = parseU32(num),
                'h' => v.height = parseU32(num),
                'x' => {
                    const x = std.fmt.parseFloat(f64, num) catch 0;
                    if (base_width > 0 and x > 0 and x < 10) v.width = @intFromFloat(@round(@as(f64, @floatFromInt(base_width)) * x));
                },
                else => {},
            }
        }
        try out.append(a, v);
    }
    return out.items;
}

fn otherImgBetween(ts: []const Token, i: usize, j: usize) bool {
    const lo = @min(i, j);
    const hi = @max(i, j);
    for (ts[lo + 1 .. hi], lo + 1..) |t, k| if (k != i and isOpen(t, "img")) return true;
    return false;
}

/// 图片的说明文字：先 figcaption，再 caption 类元素、alt、title，最后是所在元素里的短文字。
pub fn captionOf(a: Allocator, ts: []const Token, i: usize) Caption {
    // 外层八级里的 figure（有的网站 img 在 figure 里套了五层 div），四级里的 caption 类元素，三级里的短文字
    var anc: [8]usize = undefined;
    var n: usize = 0;
    var k = i;
    while (n < anc.len) {
        k = parentOf(ts, k) orelse break;
        anc[n] = k;
        n += 1;
    }
    for (anc[0..n]) |o| {
        if (!std.mem.eql(u8, ts[o].name, "figure")) continue;
        const c = closeOf(ts, o);
        var j = o + 1;
        while (j < c) : (j += 1) if (isOpen(ts[j], "figcaption")) {
            if (cleanCaption(a, textBetween(a, ts, j, closeOf(ts, j)))) |t| return .{ .text = t, .from = .figcaption };
        };
    }
    for (anc[0..@min(n, 4)]) |o| {
        const c = closeOf(ts, o);
        if (c - o > 80) break;
        var j = o + 1;
        while (j < c) : (j += 1) {
            const t = ts[j];
            if (t.kind != .open or j == i or std.mem.eql(u8, t.name, "img") or std.mem.eql(u8, t.name, "figcaption")) continue;
            const cls = attr(t, "class") orelse continue;
            if (!containsIgnoreCase(cls, "caption") and !containsIgnoreCase(cls, "cutline")) continue;
            // 中间隔着别的图的，是那张图的说明
            if (otherImgBetween(ts, i, j)) continue;
            if (cleanCaption(a, textBetween(a, ts, j, closeOf(ts, j)))) |s| return .{ .text = s, .from = .caption };
        }
    }
    if (attr(ts[i], "alt")) |s| if (usefulAlt(a, s)) if (cleanCaption(a, s)) |t| return .{ .text = t, .from = .alt };
    if (attr(ts[i], "title")) |s| if (usefulAlt(a, s)) if (cleanCaption(a, s)) |t| return .{ .text = t, .from = .title };
    // 所在元素里的短文字（太长的多半是正文段落，不当说明）
    for (anc[0..@min(n, 3)]) |o| {
        const raw = textBetween(a, ts, o, closeOf(ts, o));
        if (raw.len == 0) continue;
        if (utf8.count(raw) > 200) break;
        if (cleanCaption(a, raw)) |t| return .{ .text = t, .from = .nearby };
        break;
    }
    return .{};
}

fn badExtension(url: []const u8) bool {
    const p = splitUrl(url).path;
    for ([_][]const u8{ ".svg", ".gif", ".ico", ".bmp", ".avif" }) |ext| if (std.ascii.endsWithIgnoreCase(p, ext)) return true;
    return false;
}

/// 图片是不是链到别的网页（推荐位、侧栏的缩略图）。链到大图或看图页（地址里有 photo、gallery 一类字样）的不算。
fn linkedAway(ts: []const Token, i: usize) bool {
    var k = i;
    var n: usize = 0;
    while (n < 4) : (n += 1) {
        k = parentOf(ts, k) orelse return false;
        if (!std.mem.eql(u8, ts[k].name, "a")) continue;
        const href = attr(ts[k], "href") orelse return false;
        const p = splitUrl(href).path;
        for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".webp" }) |ext| if (std.ascii.endsWithIgnoreCase(p, ext)) return false;
        for ([_][]const u8{ "photo", "gallery", "image", "picture", "slide", "zoom" }) |w| if (containsIgnoreCase(p, w)) return false;
        return true;
    }
    return false;
}

pub const PageInfo = struct {
    url: []const u8,
    /// 文章日期（天数）；正文图地址里的日期要与它相差三天以内。
    day: ?i64 = null,
    /// 电子版：正文图是版面缩略图，不取。
    epaper: bool = false,
};

/// 网页里的候选图，按先后分组：og:image、twitter:image，JSON-LD，正文。
pub fn collect(a: Allocator, ts: []const Token, page: PageInfo) !Groups {
    var g: Groups = .{ .a = a };
    for (try metaImages(a, ts)) |m| {
        var v = m.v;
        v.url = resolveUrl(a, page.url, v.url) orelse continue;
        const cap: Caption = if (usefulAlt(a, m.alt)) .{ .text = cleanCaption(a, m.alt) orelse "", .from = .alt } else .{};
        try g.add(.meta, &.{v}, cap);
    }
    for (ts, 0..) |t, i| {
        if (!isOpen(t, "script")) continue;
        if (!containsIgnoreCase(attr(t, "type") orelse "", "ld+json")) continue;
        if (i + 1 >= ts.len or ts[i + 1].kind != .raw) continue;
        for (ldImages(a, ts[i + 1].text)) |li| {
            const u = resolveUrl(a, page.url, decodeEntities(a, li.url)) orelse continue;
            const cap: Caption = if (li.caption.len > 0) .{ .text = cleanCaption(a, li.caption) orelse "", .from = .caption } else .{};
            try g.add(.jsonld, &.{.{ .url = u, .width = li.width, .height = li.height, .origin = .jsonld }}, cap);
        }
    }

    var body_groups: usize = 0;
    var sources: std.ArrayList(Variant) = .empty;
    var in_picture = false;
    for (ts, 0..) |t, i| {
        if (t.kind == .open and std.mem.eql(u8, t.name, "picture")) {
            in_picture = true;
            sources.clearRetainingCapacity();
            continue;
        }
        if (t.kind == .close and std.mem.eql(u8, t.name, "picture")) {
            in_picture = false;
            sources.clearRetainingCapacity();
            continue;
        }
        if (in_picture and isOpen(t, "source")) {
            if (containsIgnoreCase(attr(t, "type") orelse "", "avif")) continue;
            const ss = attr(t, "srcset") orelse attr(t, "data-srcset") orelse continue;
            for (try parseSrcset(a, ss, 0)) |v| try sources.append(a, v);
            continue;
        }
        if (!isOpen(t, "img")) continue;
        const attr_w = parseU32(attr(t, "width") orelse "");
        const attr_h = parseU32(attr(t, "height") orelse "");
        var raw: std.ArrayList(Variant) = .empty;
        for ([_][]const u8{ "srcset", "data-srcset", "data-lazy-srcset" }) |k| if (attr(t, k)) |ss| {
            try raw.appendSlice(a, try parseSrcset(a, ss, attr_w));
        };
        for ([_][]const u8{ "src", "data-src", "data-lazy-src", "data-original", "data-full-src" }) |k| if (attr(t, k)) |s| {
            try raw.append(a, .{ .url = decodeEntities(a, s) });
        };
        if (in_picture) try raw.appendSlice(a, sources.items);
        var vs: std.ArrayList(Variant) = .empty;
        var max_declared: u32 = 0;
        for (raw.items) |v| {
            const u = resolveUrl(a, page.url, v.url) orelse continue;
            if (badExtension(u)) continue;
            var nv = v;
            nv.url = u;
            nv.origin = .body;
            max_declared = @max(max_declared, @max(v.width, urlWidth(u) orelse 0));
            try vs.append(a, nv);
        }
        if (vs.items.len == 0) continue;
        if (g.find(vs.items)) |gi| {
            try g.merge(gi, vs.items, captionOf(a, ts, i));
            continue;
        }
        if (page.epaper or body_groups >= max_body_groups) continue;
        // 头像、图标：声明的尺寸都很小
        if ((attr_w > 0 and attr_w < 200) or (attr_h > 0 and attr_h < 120)) if (max_declared < 400) continue;
        if (max_declared > 0 and max_declared < 300) continue;
        if (linkedAway(ts, i)) continue;
        const cap = captionOf(a, ts, i);
        var dated = false;
        if (page.day) |pd| for (vs.items) |v| if (dayFromUrl(v.url)) |d| if (@abs(d - pd) <= 3) {
            dated = true;
        };
        if (cap.from != .figcaption and cap.from != .caption and !dated) continue;
        try g.add(.body, vs.items, cap);
        body_groups += 1;
    }
    return g;
}

pub const Try = struct {
    url: []const u8,
    /// 网页声明或地址写的宽度；0 是不知道。
    width: u32 = 0,
    /// 推出来的地址：量出来要比 base 宽才算数。
    guess: bool = false,
    base: u32 = 0,
};

fn known(v: Variant) u32 {
    return @max(v.width, urlWidth(v.url) orelse 0);
}

fn variantOrder(_: void, x: Variant, y: Variant) bool {
    // 不知道宽度的按 1000 排（og:image 常见的大小）；一样宽时正文与 JSON-LD 的在前（og:image 常加了水印或裁成分享图）。
    const kx = if (known(x) > 0) known(x) else 1000;
    const ky = if (known(y) > 0) known(y) else 1000;
    if (kx != ky) return kx > ky;
    return @intFromEnum(x.origin) < @intFromEnum(y.origin);
}

/// 一组候选按什么顺序试：先推出来的大图，再网页给的各个尺寸（从大到小）。
pub fn tryList(a: Allocator, c: Candidate) ![]Try {
    const vs = try a.dupe(Variant, c.variants.items);
    std.mem.sort(Variant, vs, {}, variantOrder);
    var base: u32 = 0;
    for (vs) |v| base = @max(base, known(v));
    var out: std.ArrayList(Try) = .empty;
    if (base < target_width) outer: for (vs) |v| {
        for (try biggerUrls(a, v.url, target_width)) |u| {
            const gw = urlWidth(u) orelse target_width;
            if (gw <= base) continue;
            var seen = false;
            for (vs) |x| if (std.mem.eql(u8, x.url, u)) {
                seen = true;
            };
            for (out.items) |x| if (std.mem.eql(u8, x.url, u)) {
                seen = true;
            };
            if (seen) continue;
            try out.append(a, .{ .url = u, .width = gw, .guess = true, .base = base });
            if (out.items.len >= 2) break :outer;
        }
    };
    for (vs) |v| try out.append(a, .{ .url = v.url, .width = known(v) });
    return out.items;
}

/// 全站通用的分享图、标志与占位图。
pub fn generic(a: Allocator, url: []const u8) bool {
    const no_query = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const name = lower(a, no_query[(if (std.mem.lastIndexOfScalar(u8, no_query, '/')) |k| k + 1 else 0)..]);
    const markers = [_][]const u8{ "logo", "icon", "avatar", "qrcode", "ewm", "share", "banner", "sprite", "blank", "loading", "og_image", "ogimage", "ogp", "pic_fb", "default", "noimage", "placeholder", "fallback" };
    for (markers) |m| if (std.mem.indexOf(u8, name, m) != null) return true;
    return false;
}

/// 相对地址按网页地址补全。
pub fn resolveUrl(a: Allocator, base: []const u8, ref: []const u8) ?[]const u8 {
    const r = std.mem.trim(u8, ref, " \t\r\n");
    if (r.len == 0 or std.mem.startsWith(u8, r, "data:") or std.mem.startsWith(u8, r, "javascript:")) return null;
    if (std.mem.indexOf(u8, r, "{{") != null) return null;
    if (std.mem.startsWith(u8, r, "http://") or std.mem.startsWith(u8, r, "https://")) return r;
    const scheme_end = std.mem.indexOf(u8, base, "://") orelse return null;
    const scheme = base[0..scheme_end];
    if (std.mem.startsWith(u8, r, "//")) return std.fmt.allocPrint(a, "{s}:{s}", .{ scheme, r }) catch null;
    const host_start = scheme_end + 3;
    const path_start = std.mem.indexOfScalarPos(u8, base, host_start, '/') orelse base.len;
    const origin = base[0..path_start];
    if (r[0] == '/') return std.fmt.allocPrint(a, "{s}{s}", .{ origin, r }) catch null;
    const no_query = base[0 .. std.mem.indexOfAny(u8, base, "?#") orelse base.len];
    const dir_end = if (std.mem.lastIndexOfScalar(u8, no_query, '/')) |k| (if (k >= path_start) k + 1 else no_query.len) else no_query.len;
    if (dir_end == no_query.len and path_start == base.len) return std.fmt.allocPrint(a, "{s}/{s}", .{ origin, r }) catch null;
    return std.fmt.allocPrint(a, "{s}{s}", .{ no_query[0..dir_end], r }) catch null;
}

fn hostOf(url: []const u8) []const u8 {
    const s = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    const e = std.mem.indexOfAnyPos(u8, url, s, "/?#:") orelse url.len;
    var h = url[s..e];
    if (std.mem.startsWith(u8, h, "www.")) h = h[4..];
    return h;
}

fn daysFromCivil(y: i64, m: i64, d: i64) i64 {
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn digitsAt(s: []const u8, i: usize, n: usize) ?i64 {
    if (i + n > s.len) return null;
    for (s[i .. i + n]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s[i .. i + n], 10) catch null;
}

fn validDay(y: i64, m: i64, d: i64) ?i64 {
    if (y < 2000 or y > 2099 or m < 1 or m > 12 or d < 1 or d > 31) return null;
    return daysFromCivil(y, m, d);
}

/// 地址里的日期（天数）：2026/12/16、2026-12-16、20261216、2026/1216、202612/16。
pub fn dayFromUrl(url: []const u8) ?i64 {
    var i: usize = 0;
    while (i + 4 <= url.len) : (i += 1) {
        if (i > 0 and std.ascii.isDigit(url[i - 1])) continue;
        const y = digitsAt(url, i, 4) orelse continue;
        if (y < 2000 or y > 2099) continue;
        const k = i + 4;
        if (k < url.len and (url[k] == '/' or url[k] == '-' or url[k] == '_')) {
            if (digitsAt(url, k + 1, 2)) |m| {
                const k2 = k + 3;
                if (k2 < url.len and (url[k2] == '/' or url[k2] == '-' or url[k2] == '_')) {
                    if (digitsAt(url, k2 + 1, 2)) |d| if (validDay(y, m, d)) |day| return day;
                }
                // 2026/1216
                if (digitsAt(url, k + 1, 4)) |md| if (validDay(y, @divFloor(md, 100), @mod(md, 100))) |day| return day;
            }
        }
        if (digitsAt(url, k, 4)) |md| {
            // 20261216
            if (validDay(y, @divFloor(md, 100), @mod(md, 100))) |day| return day;
        }
        if (digitsAt(url, k, 2)) |m| {
            // 202612/16
            if (k + 2 < url.len and url[k + 2] == '/') if (digitsAt(url, k + 3, 2)) |d| if (validDay(y, m, d)) |day| return day;
        }
    }
    return null;
}

// ───────────────────────────── 感知散列与去重 ─────────────────────────────

/// 64 位 dHash：9×8 的灰度像素（逐行），每行比较相邻的两个，左边亮记 1。
pub fn dhash(px: *const [72]u8) u64 {
    var h: u64 = 0;
    for (0..8) |r| for (0..8) |c| {
        h <<= 1;
        if (px[r * 9 + c] > px[r * 9 + c + 1]) h |= 1;
    };
    return h;
}

pub fn hamming(x: u64, y: u64) u32 {
    return @popCount(x ^ y);
}

/// 两张图是不是同一张：散列相近，长宽比也相近（不同裁切不算）。
pub fn sameImage(h1: u64, w1: u32, ht1: u32, h2: u64, w2: u32, ht2: u32) bool {
    if (hamming(h1, h2) > same_distance) return false;
    const r1 = @as(f64, @floatFromInt(w1)) / @as(f64, @floatFromInt(@max(1, ht1)));
    const r2 = @as(f64, @floatFromInt(w2)) / @as(f64, @floatFromInt(@max(1, ht2)));
    return @abs(r1 - r2) / @max(r1, r2) <= max_ratio_diff;
}

pub const MergedOut = struct { url: []const u8, page: []const u8, source_width: u32, source_height: u32 };

/// 一张找到的图（内部用）。
pub const Img = struct {
    file: []const u8,
    url: []const u8,
    page: []const u8,
    credit: []const u8,
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
    entropy: f64,
    hash: u64,
    caption: Caption = .{},
    merged: std.ArrayList(MergedOut) = .empty,
    /// 换成了以前从别的原文找到的那张。
    from_other_page: bool = false,
    /// 用的是缓存（别的结果可能也指着这个文件，不合用时不删）。
    cached: bool = false,

    fn pixels(m: Img) u64 {
        return @as(u64, m.source_width) * m.source_height;
    }

    fn asMerged(m: Img) MergedOut {
        return .{ .url = m.url, .page = m.page, .source_width = m.source_width, .source_height = m.source_height };
    }

    fn same(m: Img, o: Img) bool {
        return sameImage(m.hash, m.source_width, m.source_height, o.hash, o.source_width, o.source_height);
    }

    fn hasUrl(m: Img, u: []const u8) bool {
        if (std.mem.eql(u8, m.url, u)) return true;
        for (m.merged.items) |x| if (std.mem.eql(u8, x.url, u)) return true;
        return false;
    }
};

/// 把 img 并进 found 里同一张的那项（留像素多的，另一张记进 merged）；没有同一张时返回 false。
pub fn mergeInto(a: Allocator, found: []Img, img: Img) !bool {
    for (found) |*f| {
        if (!f.same(img)) continue;
        if (f.hasUrl(img.url)) return true;
        var keep = img;
        var drop = f.*;
        if (img.pixels() <= f.pixels()) {
            keep = f.*;
            drop = img;
        }
        var merged: std.ArrayList(MergedOut) = .empty;
        try merged.appendSlice(a, f.merged.items);
        try merged.appendSlice(a, img.merged.items);
        try merged.append(a, drop.asMerged());
        keep.merged = merged;
        if (@intFromEnum(drop.caption.from) < @intFromEnum(keep.caption.from)) keep.caption = drop.caption;
        f.* = keep;
        return true;
    }
    return false;
}

fn smallLast(_: void, x: Img, y: Img) bool {
    return x.source_width >= small_width and y.source_width < small_width;
}

/// 大图在前，小图（宽不到 800）在后；同类里保持原来的先后。
pub fn order(imgs: []Img) void {
    std.sort.insertion(Img, imgs, {}, smallLast);
}

// ───────────────────────────── 下载与检查 ─────────────────────────────

pub const Found = struct {
    file: []const u8,
    url: []const u8,
    page: []const u8,
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
    entropy: f64,
    dhash: []const u8,
    credit: []const u8,
    caption: ?[]const u8 = null,
    caption_from: ?[]const u8 = null,
    small: bool,
    warnings: []const []const u8,
    merged: []const MergedOut,
};

/// 取网页或图片（一次一个，不并发）。图片加 --fail：404 之类的错误页不当图片存下。
fn fetch(app: *App, url: []const u8, referer: ?[]const u8, out: ?[]const u8, max_bytes: usize) sys.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(app.arena, &.{ app.cfg.paths.curl, "-sS", "-L", "--compressed", "--max-time", "30", "-A", user_agent, "--max-filesize", std.fmt.allocPrint(app.arena, "{d}", .{max_bytes}) catch "12000000" }) catch {};
    if (out != null) argv.append(app.arena, "--fail") catch {};
    if (referer) |r| argv.appendSlice(app.arena, &.{ "-e", r }) catch {};
    if (out) |o| argv.appendSlice(app.arena, &.{ "-o", o }) catch {};
    argv.appendSlice(app.arena, &.{ "--", url }) catch {};
    return sys.run(app.arena, app.io, argv.items, .{ .timeout_s = 45, .stdout_limit = max_bytes + 1024 });
}

/// 灰度熵（0～1）：照片一般在 0.6 以上，标志图很低。
fn entropyOf(app: *App, file: []const u8) ?f64 {
    const r = sys.run(app.arena, app.io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-i", file, "-frames:v", "1", "-vf", "scale=256:-2,format=gray", "-f", "rawvideo", "-" }, .{ .timeout_s = 30 });
    if (!r.ok or r.stdout.len == 0) return null;
    var hist = [_]u64{0} ** 256;
    for (r.stdout) |b| hist[b] += 1;
    const n: f64 = @floatFromInt(r.stdout.len);
    var h: f64 = 0;
    for (hist) |c| {
        if (c == 0) continue;
        const p = @as(f64, @floatFromInt(c)) / n;
        h -= p * std.math.log2(p);
    }
    return h / 8.0;
}

fn dhashOf(app: *App, file: []const u8) ?u64 {
    const r = sys.run(app.arena, app.io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-i", file, "-frames:v", "1", "-vf", "scale=9:8:flags=area,format=gray", "-f", "rawvideo", "-pix_fmt", "gray", "-" }, .{ .timeout_s = 30, .stdout_limit = 4096 });
    if (!r.ok or r.stdout.len != 72) return null;
    return dhash(r.stdout[0..72]);
}

fn dims(app: *App, file: []const u8) ?[2]u32 {
    const r = sys.run(app.arena, app.io, &.{ app.cfg.paths.ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", file }, .{ .timeout_s = 30 });
    if (!r.ok) return null;
    var it = std.mem.tokenizeAny(u8, r.stdout, ",\r\n ");
    const w = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    return .{ w, h };
}

pub fn usable(w: u32, h: u32, entropy: f64) bool {
    const ratio = @as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(@max(1, h)));
    return w >= 400 and h >= 200 and ratio >= 0.6 and ratio <= 2.6 and entropy >= 0.4;
}

/// 附注（与 JPEG 同名的 .json）：原图尺寸、散列、出处与说明，下次直接用，也供以后别的原文去重。
const Side = struct {
    url: []const u8,
    page: []const u8 = "",
    credit: []const u8 = "",
    caption: []const u8 = "",
    caption_from: []const u8 = "",
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
    entropy: f64,
    dhash: []const u8,
};

fn hashHex(a: Allocator, h: u64) []const u8 {
    return std.fmt.allocPrint(a, "{x:0>16}", .{h}) catch "0000000000000000";
}

fn sideToImg(file: []const u8, s: Side) ?Img {
    const h = std.fmt.parseInt(u64, s.dhash, 16) catch return null;
    return .{
        .file = file,
        .url = s.url,
        .page = s.page,
        .credit = s.credit,
        .width = s.width,
        .height = s.height,
        .source_width = s.source_width,
        .source_height = s.source_height,
        .entropy = s.entropy,
        .hash = h,
        .caption = .{ .text = s.caption, .from = std.meta.stringToEnum(CaptionFrom, s.caption_from) orelse .none },
    };
}

fn readSide(app: *App, path: []const u8) ?Side {
    const bytes = sys.readFile(app.io, app.arena, path, 1 << 20) catch return null;
    return json.parseFromSliceLeaky(Side, app.arena, bytes, .{ .ignore_unknown_fields = true }) catch null;
}

fn writeSide(app: *App, m: Img) void {
    const a = app.arena;
    const path = std.fmt.allocPrint(a, "{s}.json", .{m.file[0 .. m.file.len - ".jpg".len]}) catch return;
    const s: Side = .{
        .url = m.url,
        .page = m.page,
        .credit = m.credit,
        .caption = m.caption.text,
        .caption_from = if (m.caption.from == .none) "" else @tagName(m.caption.from),
        .width = m.width,
        .height = m.height,
        .source_width = m.source_width,
        .source_height = m.source_height,
        .entropy = m.entropy,
        .dhash = hashHex(a, m.hash),
    };
    const bytes = common.stringify(a, s) catch return;
    sys.writeAtomic(app.io, a, path, bytes) catch |e| sys.warn("找图", "附注写不进去 {s}：{s}", .{ path, @errorName(e) });
}

const Fetcher = struct {
    app: *App,
    dir: []const u8,
    page: []const u8,
    credit: []const u8,
    downloads: usize = 0,

    /// 取一张图：有缓存就用缓存，否则下载、量原图尺寸、转 JPEG、算熵与散列。失败时 why 写原因。
    fn get(f: *Fetcher, u: []const u8, why: *[]const u8) ?Img {
        const app = f.app;
        const a = app.arena;
        const stem = common.hashHex(a, &.{u});
        const final = std.fmt.allocPrint(a, "{s}/{s}.jpg", .{ f.dir, stem }) catch return null;
        const side_path = std.fmt.allocPrint(a, "{s}/{s}.json", .{ f.dir, stem }) catch return null;
        if (sys.exists(app.io, final)) {
            if (readSide(app, side_path)) |s| if (std.mem.eql(u8, s.url, u)) if (sideToImg(final, s)) |m| {
                var img = m;
                img.page = f.page;
                img.credit = f.credit;
                img.caption = .{};
                img.cached = true;
                return img;
            };
        }
        const raw = std.fmt.allocPrint(a, "{s}/{s}.download", .{ f.dir, stem }) catch return null;
        f.downloads += 1;
        const r = fetch(app, u, f.page, raw, 12_000_000);
        defer sys.deleteFile(app.io, raw);
        if (!r.ok or (sys.fileSize(app.io, raw) orelse 0) < 8000) {
            why.* = "下载失败或文件太小";
            return null;
        }
        const src = dims(app, raw) orelse {
            why.* = "不是能读的图片";
            return null;
        };
        const vf = std.fmt.allocPrint(a, "scale='if(gt(iw,ih),min({d},iw),-2)':'if(gt(iw,ih),-2,min({d},ih))'", .{ max_edge, max_edge }) catch return null;
        const c = sys.run(a, app.io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", raw, "-frames:v", "1", "-vf", vf, "-q:v", "3", final }, .{ .timeout_s = 60 });
        if (!c.ok) {
            why.* = "不是能读的图片";
            return null;
        }
        const wh = dims(app, final) orelse {
            why.* = "转成的 JPEG 读不出尺寸";
            return null;
        };
        var sw = src[0];
        var sh = src[1];
        // 带旋转标记的 JPEG：转出来横竖对调了
        if (sw != sh and wh[0] != wh[1] and (sw > sh) != (wh[0] > wh[1])) std.mem.swap(u32, &sw, &sh);
        const img: Img = .{
            .file = final,
            .url = u,
            .page = f.page,
            .credit = f.credit,
            .width = wh[0],
            .height = wh[1],
            .source_width = sw,
            .source_height = sh,
            .entropy = @round((entropyOf(app, final) orelse 0) * 100) / 100,
            .hash = dhashOf(app, final) orelse 0,
        };
        writeSide(app, img);
        return img;
    }

    fn discard(f: *Fetcher, m: Img) void {
        if (m.cached) return;
        sys.deleteFile(f.app.io, m.file);
        sys.deleteFile(f.app.io, std.fmt.allocPrint(f.app.arena, "{s}.json", .{m.file[0 .. m.file.len - ".jpg".len]}) catch return);
    }
};

/// 同一目录里以前从别的原文找到的图：同一张的并进来（留像素多的）。返回合并了几张。
fn mergeEarlier(app: *App, dir: []const u8, page: []const u8, found: []Img) usize {
    if (found.len == 0) return 0;
    const a = app.arena;
    var n: usize = 0;
    var d = Io.Dir.cwd().openDir(app.io, dir, .{ .iterate = true }) catch return 0;
    defer d.close(app.io);
    var it = d.iterate();
    while (it.next(app.io) catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const side_path = std.fs.path.join(a, &.{ dir, e.name }) catch continue;
        const s = readSide(app, side_path) orelse continue;
        if (s.page.len == 0 or std.mem.eql(u8, s.page, page)) continue;
        const file = std.fmt.allocPrint(a, "{s}.jpg", .{side_path[0 .. side_path.len - ".json".len]}) catch continue;
        const m = sideToImg(file, s) orelse continue;
        if (m.hash == 0 or !sys.exists(app.io, file)) continue;
        for (found) |*f| {
            if (f.hasUrl(m.url) or !f.same(m)) continue;
            const was = f.file;
            var one = [_]Img{f.*};
            _ = mergeInto(a, &one, m) catch continue;
            f.* = one[0];
            if (!std.mem.eql(u8, f.file, was)) f.from_other_page = true;
            n += 1;
            break;
        }
    }
    return n;
}

pub fn findImagesCmd(app: *App) !Reply {
    const a = app.arena;
    const url = try app.need("url", "原文网页地址");
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return app.fail("url 应当是 http 或 https 地址", .{});
    const dir = sys.absolute(app.io, a, app.expand(app.str("dir") orelse "$ZZ_HOME/cache/images"));
    try sys.mkdirp(app.io, dir);
    const max: usize = @intCast(std.math.clamp(common.int(app.req, "max") orelse 4, 1, 8));
    var notes: std.ArrayList([]const u8) = .empty;
    if (std.mem.indexOf(u8, url, ".wikipedia.org/") != null) {
        return app.ok(.{ .ok = true, .images = &[_]Found{}, .notes = &[_][]const u8{"维基百科的网页不取图"} });
    }
    const page = fetch(app, url, null, null, 4 << 20);
    if (!page.ok) return app.fail("网页取不下来：{s}", .{page.describe(a)});
    const html = page.stdout[0..@min(page.stdout.len, 1_500_000)];
    const ts = try tokenize(a, html);
    const credit = app.str("media") orelse siteName(ts) orelse hostOf(url);
    const page_day = if (app.str("date")) |d| (dayFromUrl(d) orelse return app.fail("date 应当写成 2026-12-16 这样，实际是“{s}”", .{d})) else dayFromUrl(url);
    const epaper = std.mem.indexOf(u8, url, "paper.people.com.cn") != null or std.mem.indexOf(u8, url, "epaper.gmw.cn") != null or std.mem.indexOf(u8, url, "paper.ce.cn") != null;
    const groups = try collect(a, ts, .{ .url = url, .day = page_day, .epaper = epaper });

    var f: Fetcher = .{ .app = app, .dir = dir, .page = url, .credit = credit };
    var found: std.ArrayList(Img) = .empty;
    var merged_n: usize = 0;
    const budget = 2 * max + 4;
    const started = sys.now();
    group: for (groups.list.items) |g| {
        if (found.items.len >= max) break;
        if (f.downloads >= budget or sys.now() - started > deadline_s) {
            try notes.append(a, try std.fmt.allocPrint(a, "已经下载了 {d} 次（或到了 {d:.0} 秒），其余候选不再试", .{ f.downloads, deadline_s }));
            break;
        }
        var attempts: usize = 0;
        var logo: ?[]const u8 = null;
        var best: ?Img = null;
        for (try tryList(a, g)) |t| {
            if (!t.guess and attempts >= tries_per_group) break;
            if (generic(a, t.url)) {
                logo = logo orelse t.url;
                continue;
            }
            // 已经有了一张，剩下的地址写的宽度不比它大，就不再试
            if (best) |b| if (t.width <= b.source_width) break;
            if (!t.guess) attempts += 1;
            var why: []const u8 = "";
            const m = f.get(t.url, &why) orelse {
                try notes.append(a, if (t.guess)
                    try std.fmt.allocPrint(a, "试推出来的大图没取到（{s}），退回网页给的地址：{s}", .{ why, t.url })
                else
                    try std.fmt.allocPrint(a, "{s}：{s}", .{ why, t.url }));
                continue;
            };
            if (t.guess and m.source_width <= t.base) {
                try notes.append(a, try std.fmt.allocPrint(a, "推出来的大图只有 {d}×{d}，不比网页给的大，退回：{s}", .{ m.source_width, m.source_height, t.url }));
                f.discard(m);
                continue;
            }
            if (!usable(m.width, m.height, m.entropy)) {
                try notes.append(a, try std.fmt.allocPrint(a, "{d}×{d}、灰度熵 {d:.2}，不合用：{s}", .{ m.width, m.height, m.entropy, t.url }));
                f.discard(m);
                continue;
            }
            if (best == null or m.source_width > best.?.source_width) best = m;
            // 推大图成功，或量出来与地址写的差不多：不再试更小的。有的图床给的比地址写的小，就再试下一个，留宽的。
            if (t.guess or @as(u64, m.source_width) * 10 >= @as(u64, t.width) * 9) break;
        }
        if (best) |b| {
            var m = b;
            m.caption = g.caption;
            if (m.hash != 0 and try mergeInto(a, found.items, m)) {
                merged_n += 1;
            } else try found.append(a, m);
            continue :group;
        }
        if (attempts == 0) if (logo) |u| try notes.append(a, try std.fmt.allocPrint(a, "像标志或分享图，不用：{s}", .{u}));
    }
    if (groups.list.items.len == 0) try notes.append(a, "网页里没有 og:image、JSON-LD 图片，正文里也没有带说明或日期的大图");
    merged_n += mergeEarlier(app, dir, url, found.items);
    order(found.items);

    var out: std.ArrayList(Found) = .empty;
    for (found.items) |m| {
        // 附注记下这次的出处与说明（以后别的原文去重时用）
        if (!m.from_other_page) writeSide(app, m);
        var warnings: std.ArrayList([]const u8) = .empty;
        const small = m.source_width < small_width;
        if (small) try warnings.append(a, try std.fmt.allocPrint(a, "宽度只有 {d} 像素（不到 {d}），画面上会发虚；能换就换大图", .{ m.source_width, small_width }));
        if (m.from_other_page) try warnings.append(a, try std.fmt.allocPrint(a, "另一篇原文（{s}）里也有这张图，已合并为像素较大的那张，署名随它", .{m.page}));
        try out.append(a, .{
            .file = m.file,
            .url = m.url,
            .page = m.page,
            .width = m.width,
            .height = m.height,
            .source_width = m.source_width,
            .source_height = m.source_height,
            .entropy = m.entropy,
            .dhash = hashHex(a, m.hash),
            .credit = m.credit,
            .caption = if (m.caption.text.len > 0) m.caption.text else null,
            .caption_from = if (m.caption.text.len > 0) @tagName(m.caption.from) else null,
            .small = small,
            .warnings = warnings.items,
            .merged = m.merged.items,
        });
    }
    return app.ok(.{ .ok = true, .images = out.items, .credit = credit, .deduplicated = merged_n, .notes = notes.items });
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

test "扫标签、补全地址、认日期、认标志" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const html =
        \\<html><head><META property="og:image" content="/img/2026/12/16/a.jpg?x=1&amp;y=2">
        \\<meta property='og:site_name' content='共同社'><meta name=twitter:image content=https://x.com/logo.png>
        \\<script>var s = '<img src="/x/2026/12/16/fake.jpg">';</script><!-- <img src="/old.jpg"> -->
        \\</head><body><img data-src="//cdn.x.com/p/20261215/b.webp"><img src="c.gif"/></body></html>
    ;
    const ts = try tokenize(a, html);
    const metas = try metaImages(a, ts);
    try testing.expectEqual(@as(usize, 2), metas.len);
    try testing.expectEqualStrings("/img/2026/12/16/a.jpg?x=1&y=2", metas[0].v.url);
    try testing.expectEqualStrings("共同社", siteName(ts).?);
    var imgs: std.ArrayList(Token) = .empty;
    for (ts) |t| if (isOpen(t, "img")) try imgs.append(a, t);
    try testing.expectEqual(@as(usize, 2), imgs.items.len);
    try testing.expect(!imgs.items[0].self_closing);
    try testing.expect(imgs.items[1].self_closing);
    try testing.expectEqualStrings("https://www.x.com/img/2026/12/16/a.jpg?x=1&y=2", resolveUrl(a, "https://www.x.com/news/a.html", metas[0].v.url).?);
    try testing.expectEqualStrings("https://cdn.x.com/p/20261215/b.webp", resolveUrl(a, "https://www.x.com/news/a.html", "//cdn.x.com/p/20261215/b.webp").?);
    try testing.expectEqualStrings("https://www.x.com/news/c.gif", resolveUrl(a, "https://www.x.com/news/a.html", "c.gif").?);
    try testing.expect(resolveUrl(a, "https://x.com/", "{{ IMAGE }}") == null);
    try testing.expect(generic(a, "https://x.com/logo.png"));
    try testing.expect(!generic(a, "https://x.com/photo.jpg?logo=1"));
    const d1 = dayFromUrl("https://www.x.com/2026/12/16/a.html").?;
    try testing.expectEqual(d1, dayFromUrl("https://x.com/20261216/a.html").?);
    try testing.expectEqual(d1, dayFromUrl("http://paper.x.cn/n1/2026/1216/c1-1.html").?);
    try testing.expectEqual(d1 - 1, dayFromUrl("https://cdn.x.com/p/20261215/b.webp").?);
    try testing.expect(dayFromUrl("https://x.com/a/123.html") == null);
    try testing.expect(usable(800, 600, 0.7));
    try testing.expect(!usable(300, 600, 0.7));
    try testing.expect(!usable(800, 600, 0.2));
}

test "og:image 的宽高与 alt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const html =
        \\<meta property="og:image:width" content="1200"><meta property="og:image" content="https://x.com/a.jpg">
        \\<meta property="og:image:height" content="630"><meta property="og:image:alt" content="港口的集装箱">
        \\<meta property="og:image:secure_url" content="https://x.com/a.jpg">
        \\<meta name="twitter:image" content="https://x.com/b.jpg"><meta name="twitter:image:alt" content="码头">
    ;
    const ts = try tokenize(a, html);
    const ms = try metaImages(a, ts);
    try testing.expectEqual(@as(usize, 2), ms.len);
    try testing.expectEqual(@as(u32, 1200), ms[0].v.width);
    try testing.expectEqual(@as(u32, 630), ms[0].v.height);
    try testing.expectEqualStrings("港口的集装箱", ms[0].alt);
    try testing.expectEqualStrings("码头", ms[1].alt);
}

test "srcset：w 与 x 描述、地址里的逗号" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v1 = try parseSrcset(a, "a-300x150.jpg 300w, a.jpg 2048w,a-1024x512.jpg 1024w", 0);
    try testing.expectEqual(@as(usize, 3), v1.len);
    try testing.expectEqualStrings("a.jpg", v1[1].url);
    try testing.expectEqual(@as(u32, 2048), v1[1].width);
    try testing.expectEqual(@as(u32, 1024), v1[2].width);
    const v2 = try parseSrcset(a, "https://r.cdn.com/upload/w_640,h_360,c_fill/p.jpg 640w, https://r.cdn.com/upload/w_1280,h_720,c_fill/p.jpg 1280w", 0);
    try testing.expectEqual(@as(usize, 2), v2.len);
    try testing.expectEqualStrings("https://r.cdn.com/upload/w_1280,h_720,c_fill/p.jpg", v2[1].url);
    try testing.expectEqual(@as(u32, 1280), v2[1].width);
    const v3 = try parseSrcset(a, "s.jpg, m.jpg 1.5x, l.jpg 2x", 600);
    try testing.expectEqual(@as(usize, 3), v3.len);
    try testing.expectEqual(@as(u32, 0), v3[0].width);
    try testing.expectEqual(@as(u32, 900), v3[1].width);
    try testing.expectEqual(@as(u32, 1200), v3[2].width);
    const v4 = try parseSrcset(a, "x.jpg?a=1&amp;w=480 480w", 0);
    try testing.expectEqualStrings("x.jpg?a=1&w=480", v4[0].url);
}

test "JSON-LD：字符串、对象、数组，跳过头像与标志" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ld1 =
        \\{"@context":"https://schema.org","@graph":[
        \\ {"@type":"NewsArticle","image":{"@id":"https://x.com/p/#primaryimage"},"thumbnailUrl":"https://x.com/up/a-150x150.jpg",
        \\  "author":{"@type":"Person","image":{"@type":"ImageObject","url":"https://gravatar.com/avatar/1"}},
        \\  "publisher":{"@type":"Organization","logo":{"@type":"ImageObject","url":"https://x.com/brand.png"}}},
        \\ {"@type":"ImageObject","@id":"https://x.com/p/#primaryimage","url":"https://x.com/up/a.jpg","contentUrl":"https://x.com/up/a.jpg","width":2400,"height":"1600","caption":"Gas cylinders by a gate"},
        \\ {"@type":"ImageObject","@id":"https://x.com/#/schema/logo/image/","url":"https://x.com/up/brand-black.png","width":606,"height":324},
        \\ {"@type":"Person","name":"A","image":{"@type":"ImageObject","url":"https://gravatar.com/avatar/2"}}]}
    ;
    const r1 = ldImages(a, ld1);
    try testing.expectEqual(@as(usize, 2), r1.len);
    try testing.expectEqualStrings("https://x.com/up/a-150x150.jpg", r1[0].url);
    try testing.expectEqualStrings("https://x.com/up/a.jpg", r1[1].url);
    try testing.expectEqual(@as(u32, 2400), r1[1].width);
    try testing.expectEqual(@as(u32, 1600), r1[1].height);
    try testing.expectEqualStrings("Gas cylinders by a gate", r1[1].caption);
    const ld2 =
        \\<!-- {"@type":"NewsArticle","image":["https://x.com/1.jpg",{"@type":"ImageObject","url":"https://x.com/2.jpg","width":{"@type":"QuantitativeValue","value":1500}}]} -->
    ;
    const r2 = ldImages(a, ld2);
    try testing.expectEqual(@as(usize, 2), r2.len);
    try testing.expectEqualStrings("https://x.com/1.jpg", r2[0].url);
    try testing.expectEqual(@as(u32, 1500), r2[1].width);
    // 只有 @id、@id 本身是图片地址
    const r3 = ldImages(a, "{\"@type\":\"Article\",\"image\":{\"@id\":\"https://x.com/up/2.jpg\"}}");
    try testing.expectEqual(@as(usize, 1), r3.len);
    try testing.expectEqual(@as(usize, 0), ldImages(a, "{not json").len);
}

test "尺寸记号：推大图、量宽度、同一张图的键" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const T = target_width;
    const one = struct {
        fn f(al: Allocator, u: []const u8) ![]const u8 {
            const r = try biggerUrls(al, u, T);
            try testing.expect(r.len >= 1);
            return r[0];
        }
    }.f;
    try testing.expectEqualStrings("https://x.com/p.jpg?w=1920&h=1080", try one(a, "https://x.com/p.jpg?w=640&h=360"));
    try testing.expectEqualStrings("https://cdn.x.au/abc?impolicy=crop&cropW=4032&width=1920&height=1080", try one(a, "https://cdn.x.au/abc?impolicy=crop&cropW=4032&width=862&height=485"));
    try testing.expectEqualStrings("https://i0.wp.com/x.com/a.jpg?resize=1920,1080", try one(a, "https://i0.wp.com/x.com/a.jpg?resize=640,360"));
    try testing.expectEqualStrings("https://img.x.com/resize/1920x1080/a.jpg", try one(a, "https://img.x.com/resize/640x360/a.jpg"));
    try testing.expectEqualStrings("https://r.cdn.com/upload/w_1920,h_1080,c_fill/v1/p.jpg", try one(a, "https://r.cdn.com/upload/w_640,h_360,c_fill/v1/p.jpg"));
    try testing.expectEqualStrings("https://cf.net/article/1920x1080/p.jpg", try one(a, "https://cf.net/article/1200x675/p.jpg"));
    try testing.expectEqualStrings("https://x.com/up/2026/12/2.jpg", try one(a, "https://x.com/up/2026/12/2-1024x512.jpg"));
    try testing.expectEqualStrings("https://x.com/news/photo.jpg?v=2", try one(a, "https://x.com/news/photo_640x360.jpg?v=2"));
    const wm = try biggerUrls(a, "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Dam.jpg/640px-Dam.jpg", T);
    try testing.expectEqual(@as(usize, 2), wm.len);
    try testing.expectEqualStrings("https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Dam.jpg/1920px-Dam.jpg", wm[0]);
    try testing.expectEqualStrings("https://upload.wikimedia.org/wikipedia/commons/a/ab/Dam.jpg", wm[1]);
    // 已经够大的、没有记号的不推
    try testing.expectEqual(@as(usize, 0), (try biggerUrls(a, "https://x.com/p.jpg?w=2400", T)).len);
    try testing.expectEqual(@as(usize, 0), (try biggerUrls(a, "https://x.com/IMG_1234.jpg", T)).len);

    try testing.expectEqual(@as(?u32, 640), urlWidth("https://x.com/p.jpg?w=640&h=360"));
    try testing.expectEqual(@as(?u32, 1200), urlWidth("https://cf.net/article/1200x675/p.jpg"));
    try testing.expectEqual(@as(?u32, 1024), urlWidth("https://x.com/2-1024x512.jpg"));
    try testing.expectEqual(@as(?u32, 640), urlWidth("https://r.cdn.com/upload/w_640,h_360/p.jpg"));
    try testing.expectEqual(@as(?u32, 640), urlWidth("https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Dam.jpg/640px-Dam.jpg"));
    try testing.expect(urlWidth("https://x.com/IMG_1234.jpg") == null);

    const k = imageKey(a, "https://www.x.com/up/2026/12/2-1024x512.jpg");
    try testing.expectEqualStrings("x.com/up/2026/12/2.jpg", k);
    try testing.expectEqualStrings(k, imageKey(a, "http://x.com/up/2026/12/2.jpg"));
    try testing.expectEqualStrings(imageKey(a, "https://cf.net/article/1200x675/p.jpg"), imageKey(a, "https://cf.net/article/718x300/p.jpg"));
    try testing.expectEqualStrings(imageKey(a, "https://cdn.sg/image/st/0123456789abcdef0123?t=og"), imageKey(a, "https://cdn.sg/image/st/0123456789abcdef0123?w=480"));
    try testing.expectEqualStrings(imageKey(a, "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Dam.jpg/640px-Dam.jpg"), imageKey(a, "https://upload.wikimedia.org/wikipedia/commons/a/ab/Dam.jpg"));
    // 不像文件名的地址，标识参数要留着
    try testing.expect(!std.mem.eql(u8, imageKey(a, "https://x.com/image.php?id=1&w=640"), imageKey(a, "https://x.com/image.php?id=2&w=640")));
    try testing.expectEqualStrings(imageKey(a, "https://x.com/image.php?id=1&w=640"), imageKey(a, "https://x.com/image.php?id=1&w=1280"));
}

test "说明文字：figcaption、caption 类、alt、title、附近的短文字" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const html =
        \\<figure><div class="img"><span><i>放大</i></span><img id="a" src="a.jpg" alt="别的"></div>
        \\ <figcaption> <strong>郭嘉昆</strong> <p>[资料照片&nbsp;&amp; 禁止转载]</p></figcaption></figure>
        \\<div class="wp-caption"><img id="b" src="b.jpg"><p class="wp-caption-text">Workers harvest berries in Sweden.</p></div>
        \\<p><img id="c" src="c.jpg" alt="IMG_0001.jpg" title="Tashkent at night"></p>
        \\<div><span><img id="d" src="d.jpg" alt=""></span><span>Rogun dam under construction</span></div>
        \\<div><img id="e" src="e.jpg" alt="photo"><p>
    ++ "很长的正文段落。" ** 40 ++
        \\</p></div>
        \\<p><img id="f" src="f.jpg" alt="
    ++ "长" ** 130 ++
        \\"></p>
    ;
    const ts = try tokenize(a, html);
    var caps: [6]Caption = undefined;
    var n: usize = 0;
    for (ts, 0..) |t, i| if (isOpen(t, "img")) {
        caps[n] = captionOf(a, ts, i);
        n += 1;
    };
    try testing.expectEqual(@as(usize, 6), n);
    try testing.expectEqual(CaptionFrom.figcaption, caps[0].from);
    try testing.expectEqualStrings("郭嘉昆 [资料照片 & 禁止转载]", caps[0].text);
    try testing.expectEqual(CaptionFrom.caption, caps[1].from);
    try testing.expectEqualStrings("Workers harvest berries in Sweden.", caps[1].text);
    try testing.expectEqual(CaptionFrom.title, caps[2].from);
    try testing.expectEqualStrings("Tashkent at night", caps[2].text);
    try testing.expectEqual(CaptionFrom.nearby, caps[3].from);
    try testing.expectEqualStrings("Rogun dam under construction", caps[3].text);
    try testing.expectEqual(CaptionFrom.none, caps[4].from);
    try testing.expectEqual(CaptionFrom.alt, caps[5].from);
    try testing.expectEqual(caption_chars + 1, utf8.count(caps[5].text));
    try testing.expect(std.mem.endsWith(u8, caps[5].text, "…"));
}

test "dHash 与汉明距离" {
    // 每行从左到右变暗：每个比较都是“左边亮”，散列全 1；反过来全 0。
    var dark: [72]u8 = undefined;
    var light: [72]u8 = undefined;
    for (0..8) |r| for (0..9) |c| {
        dark[r * 9 + c] = @intCast(250 - c * 20 - r);
        light[r * 9 + c] = @intCast(10 + c * 20 + r);
    };
    try testing.expectEqual(~@as(u64, 0), dhash(&dark));
    try testing.expectEqual(@as(u64, 0), dhash(&light));
    try testing.expectEqual(@as(u32, 64), hamming(dhash(&dark), dhash(&light)));
    // 同一张图加一点噪声（缩放、重新压缩）：只有少数几位不同
    var noisy = dark;
    noisy[0] = noisy[1] - 1; // 第一行第一个比较翻转
    noisy[40] = noisy[41]; // 相等算“不亮”，又翻一位
    const d = hamming(dhash(&dark), dhash(&noisy));
    try testing.expectEqual(@as(u32, 2), d);
    try testing.expect(sameImage(dhash(&dark), 1200, 800, dhash(&noisy), 600, 400));
    // 散列相同但长宽比差得多：不同的裁切，不算同一张
    try testing.expect(!sameImage(dhash(&dark), 1200, 630, dhash(&dark), 1140, 1140));
    try testing.expect(!sameImage(dhash(&dark), 1200, 800, dhash(&light), 1200, 800));
    // 按位的位置：第 r 行第 c 个比较是第 63-(r*8+c) 位
    var one = light;
    one[2 * 9 + 3] = 255;
    try testing.expectEqual(@as(u64, 1) << (63 - (2 * 8 + 3)), dhash(&one));
}

test "去重：留像素多的，记下被合并的；小图排在后面" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base: Img = .{ .file = "a.jpg", .url = "https://x.com/a_700.jpg", .page = "p1", .credit = "x", .width = 700, .height = 464, .source_width = 700, .source_height = 464, .entropy = 0.7, .hash = 0xF0F0_F0F0_F0F0_F0F0 };
    var found: std.ArrayList(Img) = .empty;
    try found.append(a, base);
    var big = base;
    big.file = "b.jpg";
    big.url = "https://x.com/a.jpg";
    big.source_width = 1500;
    big.source_height = 991;
    big.width = 1500;
    big.height = 991;
    big.hash = base.hash ^ 0b101; // 差两位
    big.caption = .{ .text = "Berry pickers", .from = .figcaption };
    try testing.expect(try mergeInto(a, found.items, big));
    try testing.expectEqual(@as(usize, 1), found.items.len);
    try testing.expectEqualStrings("https://x.com/a.jpg", found.items[0].url);
    try testing.expectEqual(@as(usize, 1), found.items[0].merged.items.len);
    try testing.expectEqualStrings("https://x.com/a_700.jpg", found.items[0].merged.items[0].url);
    try testing.expectEqualStrings("Berry pickers", found.items[0].caption.text);
    var other = base;
    other.url = "https://x.com/other.jpg";
    other.hash = ~base.hash;
    try testing.expect(!try mergeInto(a, found.items, other));

    var list = [_]Img{ base, big, other };
    list[0].url = "s1";
    list[1].url = "big";
    list[2].url = "s2";
    order(&list);
    try testing.expectEqualStrings("big", list[0].url);
    try testing.expectEqualStrings("s1", list[1].url);
    try testing.expectEqualStrings("s2", list[2].url);
}

test "整页：分组、正文图的取舍、试图的先后" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const html = sys.readFile(testing.io, a, "tests/fixtures/images/article.html", 1 << 20) catch return error.SkipZigTest;
    const ts = try tokenize(a, html);
    const page = "https://news.example.com/2026/12/17/dam.html";
    const g = try collect(a, ts, .{ .url = page, .day = dayFromUrl(page) });
    const items = g.list.items;
    // og:image（-1024x512）、正文大图（srcset 里有 2048w 的原图）与 JSON-LD 的 @id 是同一张；JSON-LD 里另一张；
    // 带 figcaption 的 <picture>；链到看图页的 figure；地址带日期的一张。标志、作者照片、推荐位、头像、模板、svg
    // 与没有说明的旧图都不要。
    try testing.expectEqual(@as(usize, 5), items.len);
    try testing.expectEqual(Origin.meta, items[0].origin);
    try testing.expectEqual(CaptionFrom.figcaption, items[0].caption.from);
    try testing.expectEqualStrings("罗贡水电站的大坝工地（资料照片）", items[0].caption.text);
    const t0 = try tryList(a, items[0]);
    try testing.expectEqualStrings("https://news.example.com/wp-content/uploads/2026/12/rogun.jpg", t0[0].url);
    try testing.expect(!t0[0].guess);
    try testing.expectEqualStrings("https://news.example.com/wp-content/uploads/2026/12/rogun-1024x512.jpg", t0[1].url);

    try testing.expectEqual(Origin.jsonld, items[1].origin);
    try testing.expectEqual(CaptionFrom.caption, items[1].caption.from);
    try testing.expectEqualStrings("Pipeline near Bukhara", items[1].caption.text);

    // 推大图：<picture> 只给了 ?w=640 与 ?w=480 的版本
    try testing.expectEqual(Origin.body, items[2].origin);
    try testing.expectEqualStrings("Transmission towers in the Fergana Valley. (Photo: Example Agency)", items[2].caption.text);
    const t2 = try tryList(a, items[2]);
    try testing.expectEqual(@as(usize, 3), t2.len);
    try testing.expect(t2[0].guess);
    try testing.expectEqualStrings("https://img.example.net/photos/9f8e7d6c5b4a39281706?w=1920&h=1080", t2[0].url);
    try testing.expectEqual(@as(u32, 640), t2[0].base);
    try testing.expectEqual(@as(u32, 1920), t2[0].width);
    try testing.expectEqual(@as(u32, 640), t2[1].width);
    try testing.expectEqualStrings("https://img.example.net/photos/9f8e7d6c5b4a39281706?w=640&h=360", t2[1].url);
    try testing.expectEqualStrings("https://img.example.net/photos/9f8e7d6c5b4a39281706?w=480&h=270", t2[2].url);

    try testing.expectEqualStrings("Spillway of the Nurek dam", items[3].caption.text);
    try testing.expectEqualStrings("https://photos.example.org/img/rogun-site_L.jpg", items[3].variants.items[0].url);

    try testing.expectEqual(CaptionFrom.alt, items[4].caption.from);
    try testing.expectEqualStrings("Workers at the pipeline site", items[4].caption.text);
    try testing.expectEqualStrings("https://news.example.com/uploads/2026/12/16/pipeline-site.jpg", items[4].variants.items[0].url);
}
