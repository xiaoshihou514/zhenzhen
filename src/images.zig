//! 找图（K2 find_images、V6）：从原文网页里找候选图片，规则与 aya 的 Images.hs 相同。
//!
//! 找图的顺序：og:image、twitter:image，再退到正文里地址带日期（与文章日期相差三天以内）的图；
//! 文件名像标志、图标、分享图、占位图的不要。下载后转成 JPEG，长边不超过 1400 像素；
//! 宽不足 400、高不足 200、长宽比在 0.6～2.6 之外，或灰度熵低于 0.4（大面积纯色）的丢掉。

const std = @import("std");
const common = @import("common.zig");
const sys = @import("sys.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Allocator = std.mem.Allocator;

const user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36";

// ───────────────────────────── HTML ─────────────────────────────

pub const Tag = struct { name: []const u8, attrs: []const [2][]const u8 };

fn lower(a: Allocator, s: []const u8) []const u8 {
    const out = a.alloc(u8, s.len) catch return s;
    return std.ascii.lowerString(out, s);
}

/// 粗略地扫出开标签与属性（够找 meta 与 img 用）。
pub fn tags(a: Allocator, html: []const u8) ![]Tag {
    var out: std.ArrayList(Tag) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |lt| {
        i = lt + 1;
        if (i >= html.len) break;
        if (html[i] == '!' or html[i] == '/' or html[i] == '?') continue;
        var j = i;
        while (j < html.len and (std.ascii.isAlphanumeric(html[j]) or html[j] == '-' or html[j] == ':')) j += 1;
        if (j == i) continue;
        const name = lower(a, html[i..j]);
        var attrs: std.ArrayList([2][]const u8) = .empty;
        // 属性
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
        try out.append(a, .{ .name = name, .attrs = attrs.items });
        i = j;
    }
    return out.items;
}

fn attr(t: Tag, key: []const u8) ?[]const u8 {
    for (t.attrs) |kv| if (std.mem.eql(u8, kv[0], key)) return kv[1];
    return null;
}

fn unescape(a: Allocator, s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var out = s;
    for ([_][2][]const u8{ .{ "&amp;", "&" }, .{ "&#38;", "&" }, .{ "&quot;", "\"" }, .{ "&#x2F;", "/" }, .{ "&#47;", "/" } }) |r| {
        out = std.mem.replaceOwned(u8, a, out, r[0], r[1]) catch out;
    }
    return out;
}

pub fn metaImages(a: Allocator, ts: []const Tag) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (ts) |t| {
        if (!std.mem.eql(u8, t.name, "meta")) continue;
        const key = lower(a, attr(t, "property") orelse attr(t, "name") orelse continue);
        const wanted = [_][]const u8{ "og:image", "og:image:url", "og:image:secure_url", "twitter:image", "twitter:image:src" };
        var hit = false;
        for (wanted) |w| if (std.mem.eql(u8, key, w)) {
            hit = true;
        };
        if (!hit) continue;
        const c = std.mem.trim(u8, attr(t, "content") orelse continue, " \t\r\n");
        if (c.len > 0) try out.append(a, unescape(a, c));
    }
    return out.items;
}

pub fn siteName(ts: []const Tag) ?[]const u8 {
    for (ts) |t| {
        if (!std.mem.eql(u8, t.name, "meta")) continue;
        const key = attr(t, "property") orelse continue;
        if (std.ascii.eqlIgnoreCase(key, "og:site_name")) return attr(t, "content");
    }
    return null;
}

/// 正文里像照片的图（JPEG、PNG、WebP），最多 3 张。
pub fn bodyImages(a: Allocator, ts: []const Tag) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (ts) |t| {
        if (out.items.len >= 3) break;
        if (!std.mem.eql(u8, t.name, "img")) continue;
        const src = attr(t, "src") orelse attr(t, "data-src") orelse continue;
        const l = lower(a, src);
        for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".webp" }) |ext| {
            if (std.mem.indexOf(u8, l, ext) != null) {
                try out.append(a, unescape(a, src));
                break;
            }
        }
    }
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

// ───────────────────────────── 下载与检查 ─────────────────────────────

pub const Found = struct { file: []const u8, url: []const u8, width: u32, height: u32, entropy: f64, credit: []const u8 };

fn fetch(app: *App, url: []const u8, referer: ?[]const u8, out: ?[]const u8, max_bytes: usize) sys.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(app.arena, &.{ app.cfg.paths.curl, "-sS", "-L", "--compressed", "--max-time", "30", "-A", user_agent, "--max-filesize", std.fmt.allocPrint(app.arena, "{d}", .{max_bytes}) catch "12000000" }) catch {};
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
    const html = page.stdout[0..@min(page.stdout.len, 600_000)];
    const ts = try tags(a, html);
    const credit = app.str("media") orelse siteName(ts) orelse hostOf(url);

    var candidates: std.ArrayList([]const u8) = .empty;
    const page_day = if (app.str("date")) |d| (dayFromUrl(d) orelse return app.fail("date 应当写成 2026-12-16 这样，实际是“{s}”", .{d})) else dayFromUrl(url);
    const epaper = std.mem.indexOf(u8, url, "paper.people.com.cn") != null or std.mem.indexOf(u8, url, "epaper.gmw.cn") != null or std.mem.indexOf(u8, url, "paper.ce.cn") != null;
    for (try metaImages(a, ts)) |m| if (resolveUrl(a, url, m)) |u| try candidates.append(a, u);
    for (try bodyImages(a, ts)) |b| {
        const u = resolveUrl(a, url, b) orelse continue;
        // 正文图只认地址带日期、与文章日期相差三天以内的（避开侧栏与推荐位）；电子版的正文图是版面缩略图，不取。
        const d = dayFromUrl(u) orelse continue;
        const pd = page_day orelse continue;
        if (epaper or @abs(d - pd) > 3) continue;
        try candidates.append(a, u);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var found: std.ArrayList(Found) = .empty;
    var tried: usize = 0;
    for (candidates.items) |u| {
        if (found.items.len >= max or tried >= max + 2) break;
        if (seen.contains(u)) continue;
        try seen.put(a, u, {});
        if (generic(a, u)) {
            try notes.append(a, try std.fmt.allocPrint(a, "像标志或分享图，不用：{s}", .{u}));
            continue;
        }
        tried += 1;
        const stem = common.hashHex(a, &.{ url, u });
        const final = try std.fmt.allocPrint(a, "{s}/{s}.jpg", .{ dir, stem });
        if (!sys.exists(app.io, final)) {
            const raw = try std.fmt.allocPrint(a, "{s}/{s}.download", .{ dir, stem });
            const r = fetch(app, u, url, raw, 12_000_000);
            defer sys.deleteFile(app.io, raw);
            if (!r.ok or (sys.fileSize(app.io, raw) orelse 0) < 8000) {
                try notes.append(a, try std.fmt.allocPrint(a, "下载失败或文件太小：{s}", .{u}));
                continue;
            }
            const vf = "scale='if(gt(iw,ih),min(1400,iw),-2)':'if(gt(iw,ih),-2,min(1400,ih))'";
            const c = sys.run(a, app.io, &.{ app.cfg.paths.ffmpeg, "-nostdin", "-loglevel", "error", "-y", "-i", raw, "-frames:v", "1", "-vf", vf, "-q:v", "3", final }, .{ .timeout_s = 60 });
            if (!c.ok) {
                try notes.append(a, try std.fmt.allocPrint(a, "不是能读的图片：{s}", .{u}));
                continue;
            }
        }
        const wh = dims(app, final) orelse continue;
        const e = entropyOf(app, final) orelse 0;
        if (!usable(wh[0], wh[1], e)) {
            try notes.append(a, try std.fmt.allocPrint(a, "{d}×{d}、灰度熵 {d:.2}，不合用：{s}", .{ wh[0], wh[1], e, u }));
            sys.deleteFile(app.io, final);
            continue;
        }
        try found.append(a, .{ .file = final, .url = u, .width = wh[0], .height = wh[1], .entropy = @round(e * 100) / 100, .credit = credit });
    }
    if (candidates.items.len == 0) try notes.append(a, "网页里没有 og:image，正文里也没有带日期的大图");
    return app.ok(.{ .ok = true, .images = found.items, .credit = credit, .notes = notes.items });
}

test "扫标签、补全地址、认日期、认标志" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const html =
        \\<html><head><META property="og:image" content="/img/2026/12/16/a.jpg?x=1&amp;y=2">
        \\<meta property='og:site_name' content='共同社'><meta name=twitter:image content=https://x.com/logo.png>
        \\</head><body><img data-src="//cdn.x.com/p/20261215/b.webp"><img src="c.gif"></body></html>
    ;
    const ts = try tags(a, html);
    const metas = try metaImages(a, ts);
    try std.testing.expectEqual(@as(usize, 2), metas.len);
    try std.testing.expectEqualStrings("/img/2026/12/16/a.jpg?x=1&y=2", metas[0]);
    try std.testing.expectEqualStrings("共同社", siteName(ts).?);
    const body = try bodyImages(a, ts);
    try std.testing.expectEqual(@as(usize, 1), body.len);
    try std.testing.expectEqualStrings("https://www.x.com/img/2026/12/16/a.jpg?x=1&y=2", resolveUrl(a, "https://www.x.com/news/a.html", metas[0]).?);
    try std.testing.expectEqualStrings("https://cdn.x.com/p/20261215/b.webp", resolveUrl(a, "https://www.x.com/news/a.html", body[0]).?);
    try std.testing.expectEqualStrings("https://www.x.com/news/c.gif", resolveUrl(a, "https://www.x.com/news/a.html", "c.gif").?);
    try std.testing.expect(generic(a, "https://x.com/logo.png"));
    try std.testing.expect(!generic(a, "https://x.com/photo.jpg?logo=1"));
    const d1 = dayFromUrl("https://www.x.com/2026/12/16/a.html").?;
    try std.testing.expectEqual(d1, dayFromUrl("https://x.com/20261216/a.html").?);
    try std.testing.expectEqual(d1, dayFromUrl("http://paper.x.cn/n1/2026/1216/c1-1.html").?);
    try std.testing.expectEqual(d1 - 1, dayFromUrl("https://cdn.x.com/p/20261215/b.webp").?);
    try std.testing.expect(dayFromUrl("https://x.com/a/123.html") == null);
    try std.testing.expect(usable(800, 600, 0.7));
    try std.testing.expect(!usable(300, 600, 0.7));
    try std.testing.expect(!usable(800, 600, 0.2));
}
