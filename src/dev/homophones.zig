//! 同音字表：带调拼音音节 → 一个读音唯一的常用字，写成 native/ming/homophones.json。
//!
//! Ming 只收文字，不认拼音标注 `[行](hang2)`；服务把标注换成同音字（只改送去合成的文字，字幕不变）。
//! 没有这种字的音节不收：服务遇到时去掉标注、留原字，并在回复里注明。
//!
//! 挑字的规矩与原先的 Python 脚本 make_homophones.py 相同，只是数据换成公开数据（不再依赖 pypinyin 与 jieba 两个包）：
//! - 候选字：GB 2312 一级字（区位 16～55 区的 3755 个常用字；Unihan 的 kGB0）；
//! - 读音唯一：《现代汉语词典》里这个字只有一个读音（Unihan 的 kXHC1983），并且就是 kMandarin（最常用的读音）；
//!   词典查不到的字不收。词典把“一”“不”的变调也列为读音，它们自然不会入选（免得送去合成时被变调）；
//!   没有调号的读音（轻声）记作 5，例如 men5。
//! - 同一音节里有几个字时，取字频表里单字出现最多的那个（--freq；不给字频表时取码位最小的）。
//!   字频表用 jieba 的词典 dict.txt，与原版相同，这样差别只来自读音数据。
//!
//! 拼音的写法与 pypinyin 的 TONE3 相同（zz 的拼音标注也是这种写法）：háng → hang2，lǜ → lv4，lüè → lve4，nǚ → nv3。
//!
//! 用法：
//!   zzdev homophones --unihan Unihan_目录或文件 … [--freq 字频表] [--out 文件] [--compare 旧表]
//!     --unihan   Unihan 数据库解压出来的文件（用到 Unihan_OtherMappings.txt 与 Unihan_Readings.txt），或放着它们的目录
//!     --freq     字频表，每行“字 频次 …”：取每行第一个汉字和它后面第一个整数
//!     --out      写到这个文件（默认写标准输出）；排版与原来相同（按键排序，每项一行）
//!     --compare  与现有的表比对，按新增、缺少、换了字三类把差别写到标准错误（重新生成前先看差别）
//!
//! 数据文件都不进仓库，用参数给路径：
//! - Unihan 数据库：<https://www.unicode.org/Public/UCD/18.0.0/ucd/Unihan.zip>（把版本号换成 latest 就是最新版）。
//!   2026 年 12 月核对的是 Unicode 18.0.0（文件日期 2026-07-31，压缩包 SHA256 以 4c93ea9c 开头）。
//!   许可是 Unicode License V3 <https://www.unicode.org/license.txt>：可以自由使用、修改、分发，
//!   分发时要带上版权与许可声明。
//! - 字频表：jieba 的词典 <https://raw.githubusercontent.com/fxsjy/jieba/master/jieba/dict.txt>
//!   （2014 年 2 月以后没有改过）。许可是 MIT <https://github.com/fxsjy/jieba/blob/master/LICENSE>。

const std = @import("std");
const json = std.json;
const common = @import("../common.zig");
const sys = @import("../sys.zig");
const utf8 = @import("../utf8.zig");
const Ctx = @import("ctx.zig").Ctx;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const gb_first_row = 16;
const gb_last_row = 55;

/// 一个字在 Unihan 里用得到的几项。
const Rec = struct {
    /// kGB0：GB 2312 的区位，写成“区”乘 100 加“位”。
    gb0: ?u32 = null,
    /// kMandarin：最常用的读音（带调符号）。
    mandarin: ?[]const u8 = null,
    /// kXHC1983：《现代汉语词典》里的全部读音（带调符号）。
    xhc: std.ArrayList([]const u8) = .empty,
};

const Entry = struct {
    /// 音节，数字调。
    syl: []const u8,
    ch: u21,
};

// ───────────────────────────── 读音 ─────────────────────────────

/// 带调符号的元音 → 元音字母与声调数字（0 表示没有调号）。
fn marked(cp: u21) ?[2]u8 {
    return switch (cp) {
        0x0101 => .{ 'a', '1' },
        0x00E1 => .{ 'a', '2' },
        0x01CE => .{ 'a', '3' },
        0x00E0 => .{ 'a', '4' },
        0x0113 => .{ 'e', '1' },
        0x00E9 => .{ 'e', '2' },
        0x011B => .{ 'e', '3' },
        0x00E8 => .{ 'e', '4' },
        0x012B => .{ 'i', '1' },
        0x00ED => .{ 'i', '2' },
        0x01D0 => .{ 'i', '3' },
        0x00EC => .{ 'i', '4' },
        0x014D => .{ 'o', '1' },
        0x00F3 => .{ 'o', '2' },
        0x01D2 => .{ 'o', '3' },
        0x00F2 => .{ 'o', '4' },
        0x016B => .{ 'u', '1' },
        0x00FA => .{ 'u', '2' },
        0x01D4 => .{ 'u', '3' },
        0x00F9 => .{ 'u', '4' },
        0x01D6 => .{ 'v', '1' },
        0x01D8 => .{ 'v', '2' },
        0x01DA => .{ 'v', '3' },
        0x01DC => .{ 'v', '4' },
        0x00FC => .{ 'v', 0 }, // ü
        else => null,
    };
}

/// 带调符号的拼音换成数字调（pypinyin 的 TONE3 写法）；没有调号的是轻声，记作 5。
/// 不是拼音（出现了别的字符、或是空的）时返回 null。
fn tone3(a: Allocator, reading: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tone: u8 = '5';
    var it = utf8.iter(reading);
    while (it.next()) |c| {
        if (c.cp < 0x80) {
            if (!std.ascii.isAlphabetic(@intCast(c.cp))) return null;
            try out.append(a, std.ascii.toLower(@intCast(c.cp)));
            continue;
        }
        const m = marked(c.cp) orelse return null;
        try out.append(a, m[0]);
        if (m[1] != 0) tone = m[1];
    }
    if (out.items.len == 0) return null;
    try out.append(a, tone);
    return out.items;
}

// ───────────────────────────── 读数据 ─────────────────────────────

/// 读 Unihan 的文本（每个字段一行：码位、字段名、值），只留下 kGB0、kMandarin、kXHC1983。
/// 文件头里的版本号（“# Unicode Version 18.0.0”）记到 version 里。
fn parseUnihan(a: Allocator, text: []const u8, recs: *std.AutoHashMapUnmanaged(u21, Rec), version: *[]const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') {
            if (std.mem.startsWith(u8, line, "# Unicode Version ")) version.* = line["# Unicode Version ".len..];
            continue;
        }
        var fields = std.mem.splitScalar(u8, line, '\t');
        const cp_text = fields.next() orelse continue;
        const field = fields.next() orelse continue;
        const value = fields.rest();
        if (!std.mem.startsWith(u8, cp_text, "U+")) continue;
        const cp = std.fmt.parseInt(u21, cp_text[2..], 16) catch continue;
        const kind: enum { gb0, mandarin, xhc, other } = if (std.mem.eql(u8, field, "kGB0"))
            .gb0
        else if (std.mem.eql(u8, field, "kMandarin"))
            .mandarin
        else if (std.mem.eql(u8, field, "kXHC1983"))
            .xhc
        else
            .other;
        if (kind == .other or value.len == 0) continue;
        const gop = try recs.getOrPut(a, cp);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const rec = gop.value_ptr;
        switch (kind) {
            .gb0 => if (rec.gb0 == null) {
                rec.gb0 = std.fmt.parseInt(u32, std.mem.trim(u8, value, " "), 10) catch null;
            },
            .mandarin => if (rec.mandarin == null) {
                // 老版本里偶有两个值（逗号分开），取第一个。
                var words = std.mem.tokenizeAny(u8, value, " ,\t");
                rec.mandarin = words.next();
            },
            .xhc => {
                // 每组是“页码.位置,页码.位置:读音,读音”，只要冒号后面的读音。
                var groups = std.mem.tokenizeAny(u8, value, " \t");
                while (groups.next()) |g| {
                    const readings = if (std.mem.indexOfScalar(u8, g, ':')) |colon| g[colon + 1 ..] else g;
                    var parts = std.mem.splitScalar(u8, readings, ',');
                    while (parts.next()) |p| {
                        if (p.len > 0) try rec.xhc.append(a, p);
                    }
                }
            },
            .other => unreachable,
        }
    }
}

/// 读字频表：每行第一个汉字，和它后面第一个整数。其余行（不是字、没有数）不算。
fn parseFreq(a: Allocator, text: []const u8, freqs: *std.AutoHashMapUnmanaged(u21, i64)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        var ch: ?u21 = null;
        while (words.next()) |wd| {
            if (ch == null) {
                if (utf8.count(wd) == 1 and utf8.isHan(firstCodepoint(wd))) ch = firstCodepoint(wd);
                continue;
            }
            if (std.fmt.parseInt(i64, wd, 10)) |n| {
                if (n >= 0) try freqs.put(a, ch.?, n);
            } else |_| {}
            break;
        }
    }
}

fn firstCodepoint(s: []const u8) u21 {
    var it = utf8.iter(s);
    return it.next().?.cp;
}

// ───────────────────────────── 挑字 ─────────────────────────────

/// 一级字里读音唯一的字，按音节挑出字频最高的那个。码位小的先看，字频相同（或不给字频表）时就是它。
fn build(a: Allocator, recs: *std.AutoHashMapUnmanaged(u21, Rec), freqs: *const std.AutoHashMapUnmanaged(u21, i64)) ![]Entry {
    var level1: std.ArrayList(u21) = .empty;
    var it = recs.iterator();
    while (it.next()) |kv| {
        const row = kv.value_ptr.gb0 orelse continue;
        if (row / 100 < gb_first_row or row / 100 > gb_last_row) continue;
        try level1.append(a, kv.key_ptr.*);
    }
    std.mem.sort(u21, level1.items, {}, std.sort.asc(u21));

    const Best = struct { ch: u21, freq: i64 };
    var best: std.StringHashMapUnmanaged(Best) = .empty;
    for (level1.items) |cp| {
        const rec = recs.getPtr(cp).?;
        if (rec.xhc.items.len == 0) continue;
        // 词典里的读音各不相同才算过；有一个认不出的读音就不收这个字。
        var syl: ?[]const u8 = null;
        var bad = false;
        for (rec.xhc.items) |reading| {
            const s = (try tone3(a, reading)) orelse {
                bad = true;
                break;
            };
            if (syl == null) {
                syl = s;
            } else if (!std.mem.eql(u8, syl.?, s)) {
                bad = true;
                break;
            }
        }
        if (bad or syl == null) continue;
        const m = rec.mandarin orelse continue;
        const mand = (try tone3(a, m)) orelse continue;
        if (!std.mem.eql(u8, mand, syl.?)) continue;
        const freq = freqs.get(cp) orelse 0;
        const gop = try best.getOrPut(a, syl.?);
        if (!gop.found_existing or freq > gop.value_ptr.freq) gop.value_ptr.* = .{ .ch = cp, .freq = freq };
    }
    var out: std.ArrayList(Entry) = .empty;
    var bit = best.iterator();
    while (bit.next()) |kv| try out.append(a, .{ .syl = kv.key_ptr.*, .ch = kv.value_ptr.ch });
    std.mem.sort(Entry, out.items, {}, lessByKey);
    return out.items;
}

fn lessByKey(_: void, x: Entry, y: Entry) bool {
    return std.mem.order(u8, x.syl, y.syl) == .lt;
}

/// 表的 JSON 文本：与 Python `json.dump(表, ensure_ascii=False, sort_keys=True, indent=0)` 相同。
fn tableJson(a: Allocator, table: []const Entry) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll("{");
    for (table, 0..) |e, i| {
        if (i > 0) try w.writeAll(",");
        var buf: [4]u8 = undefined;
        try w.print("\n\"{s}\": \"{s}\"", .{ e.syl, utf8.encode(&buf, e.ch) });
    }
    try w.writeAll(if (table.len > 0) "\n}\n" else "}\n");
    return aw.written();
}

/// 与现有的表比对，把差别写到标准错误：新增（旧表没有的音节）、缺少（新表没有的音节）、换了字（都有但字不同）。
fn compare(a: Allocator, path: []const u8, old: json.ObjectMap, table: []const Entry) void {
    var added: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var changed: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (table) |e| {
        seen.put(a, e.syl, {}) catch {};
        var buf: [4]u8 = undefined;
        const ch = utf8.encode(&buf, e.ch);
        const prev = old.get(e.syl);
        if (prev == null) {
            added.append(a, std.fmt.allocPrint(a, "{s}→{s}", .{ e.syl, ch }) catch continue) catch {};
        } else if (!std.mem.eql(u8, textOf(prev.?), ch)) {
            changed.append(a, std.fmt.allocPrint(a, "{s}：{s}→{s}", .{ e.syl, textOf(prev.?), ch }) catch continue) catch {};
        }
    }
    var it = old.iterator();
    while (it.next()) |kv| {
        if (!seen.contains(kv.key_ptr.*)) {
            missing.append(a, std.fmt.allocPrint(a, "{s}（{s}）", .{ kv.key_ptr.*, textOf(kv.value_ptr.*) }) catch continue) catch {};
        }
    }
    std.debug.print("[同音字表] 与 {s} 比对：新增 {d}，缺少 {d}，换了字 {d}\n", .{ path, added.items.len, missing.items.len, changed.items.len });
    std.debug.print("[同音字表] 新增：{s}\n", .{if (added.items.len > 0) join(a, added.items, " ") else "无"});
    std.debug.print("[同音字表] 缺少：{s}\n", .{if (missing.items.len > 0) join(a, missing.items, " ") else "无"});
    std.debug.print("[同音字表] 换了字：{s}\n", .{if (changed.items.len > 0) join(a, changed.items, " ") else "无"});
}

fn textOf(v: json.Value) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn join(a: Allocator, parts: []const []const u8, sep: []const u8) []const u8 {
    return std.mem.join(a, sep, parts) catch "";
}

fn usage() void {
    std.debug.print(
        \\用法：zzdev homophones --unihan Unihan_目录或文件 … [--freq 字频表] [--out 文件] [--compare 旧表]
        \\
        \\生成 Ming 的同音字表（带调拼音音节 → 读音唯一的常用字）。
        \\  --unihan 路径  Unihan 数据库的文件或目录（要 Unihan_OtherMappings.txt 与 Unihan_Readings.txt），可以给几个
        \\  --freq 文件    字频表（每行“字 频次 …”），同音节里取单字出现最多的；不给时取码位最小的
        \\  --out 文件     写到这个文件（默认写标准输出）
        \\  --compare 旧表 与现有的表比对，把新增、缺少、换了字写到标准错误
        \\
        \\数据来源、版本与许可见 src/dev/homophones.zig 开头。
        \\
    , .{});
}

// ───────────────────────────── 子命令 ─────────────────────────────

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    var paths: std.ArrayList([]const u8) = .empty;
    var freq_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var compare_path: ?[]const u8 = null;
    var i: usize = 0;
    var bad = false;
    while (i < ctx.args.len) : (i += 1) {
        const arg = ctx.args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage();
            return 0;
        }
        const needs_value = std.mem.eql(u8, arg, "--unihan") or std.mem.eql(u8, arg, "--freq") or std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "--compare");
        const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
        if (!needs_value) {
            std.debug.print("homophones：不认识的参数“{s}”\n\n", .{arg});
            bad = true;
            break;
        }
        const value = if (arg.len > name.len + 1 and arg[name.len] == '=') arg[name.len + 1 ..] else blk: {
            i += 1;
            if (i >= ctx.args.len) {
                std.debug.print("{s} 后面要跟一个值\n\n", .{name});
                bad = true;
                break :blk "";
            }
            break :blk ctx.args[i];
        };
        if (std.mem.eql(u8, name, "--unihan")) {
            try paths.append(a, value);
        } else if (std.mem.eql(u8, name, "--freq")) {
            freq_path = value;
        } else if (std.mem.eql(u8, name, "--out")) {
            out_path = value;
        } else {
            compare_path = value;
        }
    }
    if (bad or paths.items.len == 0) {
        if (!bad) std.debug.print("homophones：要用 --unihan 给 Unihan 数据的路径\n\n", .{});
        usage();
        return 2;
    }

    // Unihan：目录就把里面的 .txt 都读了。
    var files: std.ArrayList([]const u8) = .empty;
    for (paths.items) |p| {
        var dir: Io.Dir = Io.Dir.cwd().openDir(ctx.io, p, .{ .iterate = true }) catch {
            try files.append(a, p);
            continue;
        };
        defer dir.close(ctx.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |entry| {
            // 网络文件系统上目录项的类型常是 unknown，也算。
            if ((entry.kind == .file or entry.kind == .unknown or entry.kind == .sym_link) and std.mem.endsWith(u8, entry.name, ".txt")) try names.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        for (names.items) |n| try files.append(a, try std.fs.path.join(a, &.{ p, n }));
    }

    var recs: std.AutoHashMapUnmanaged(u21, Rec) = .empty;
    var version: []const u8 = "";
    for (files.items) |path| {
        const text = sys.readFile(ctx.io, a, path, 512 << 20) catch |e| {
            std.debug.print("homophones：读不了 {s}：{s}\n", .{ path, @errorName(e) });
            return error.BadFile;
        };
        try parseUnihan(a, text, &recs, &version);
    }
    var freqs: std.AutoHashMapUnmanaged(u21, i64) = .empty;
    if (freq_path) |p| {
        const text = sys.readFile(ctx.io, a, p, 512 << 20) catch |e| {
            std.debug.print("homophones：读不了字频表 {s}：{s}\n", .{ p, @errorName(e) });
            return error.BadFile;
        };
        try parseFreq(a, text, &freqs);
    } else {
        std.debug.print("[同音字表] 没有给 --freq：同音节里取码位最小的字（常见的字排不到前面）\n", .{});
    }
    if (version.len > 0) std.debug.print("[同音字表] Unihan {s}\n", .{version});

    const table = try build(a, &recs, &freqs);
    const text = try tableJson(a, table);
    std.debug.print("[同音字表] {d} 个音节\n", .{table.len});
    if (compare_path) |p| {
        const bytes = sys.readFile(ctx.io, a, p, 64 << 20) catch |e| {
            std.debug.print("homophones：读不了旧表 {s}：{s}\n", .{ p, @errorName(e) });
            return error.BadFile;
        };
        const v = common.parse(a, bytes) catch {
            std.debug.print("homophones：旧表 {s} 不是合法的 JSON\n", .{p});
            return error.BadFile;
        };
        const old = common.getObject(v) orelse {
            std.debug.print("homophones：旧表 {s} 应当是一个 JSON 对象\n", .{p});
            return error.BadFile;
        };
        compare(a, p, old, table);
    }
    if (out_path) |p| {
        try sys.writeAtomic(ctx.io, a, p, text);
    } else {
        var buf: [1 << 16]u8 = undefined;
        var w = Io.File.stdout().writerStreaming(ctx.io, &buf);
        w.interface.writeAll(text) catch {};
        w.interface.flush() catch {};
    }
    return 0;
}

// ───────────────────────────── 测试 ─────────────────────────────

/// 测试用的 Unihan 片段。多行字符串里不能有制表符，先用“|”占着，用时换回来。
fn sampleUnihan(a: Allocator) ![]const u8 {
    return std.mem.replaceOwned(u8, a,
        \\
        \\# Unihan_Readings.txt
        \\# Unicode Version 0.0.0
        \\U+4E00|kGB0|5027
        \\U+4E00|kMandarin|yī
        \\U+4E00|kXHC1983|1351.020:yī 1360.040:yí 1368.160:yì
        \\U+662F|kGB0|4243
        \\U+662F|kMandarin|shì
        \\U+662F|kXHC1983|1171.090:shì
        \\U+4E16|kGB0|4226
        \\U+4E16|kMandarin|shì
        \\U+4E16|kXHC1983|1169.100:shì
        \\U+5973|kGB0|3678
        \\U+5973|kMandarin|nǚ
        \\U+5973|kXHC1983|0842.010:nǚ
        \\U+7565|kGB0|3041
        \\U+7565|kMandarin|lüè
        \\U+7565|kXHC1983|0816.060:lüè
        \\U+4E0D|kGB0|1807
        \\U+4E0D|kMandarin|bù
        \\U+4E0D|kXHC1983|0085.150:bú 0087.100:bù
        \\U+4EEC|kGB0|3546
        \\U+4EEC|kMandarin|men
        \\U+4EEC|kXHC1983|0780.150,0781.020:men
        \\U+6696|kGB0|3679
        \\U+6696|kMandarin|nuǎn
        \\U+9ECE|kGB0|3253
        \\U+9ECE|kMandarin|lí
        \\U+9ECE|kXHC1983|0757.030:lí 0757.040:lì
        \\U+5353|kGB0|5532
        \\U+5353|kMandarin|zhuó
        \\U+5353|kXHC1983|1300.010:zhuō
        \\U+5FF5|kGB3|3121
        \\U+5FF5|kMandarin|niàn
        \\U+5FF5|kXHC1983|0947.020:niàn
        \\U+3400|kMandarin|qiū
    , "|", "\t");
}
test "带调拼音换成数字调" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "háng", "hang2" },
        .{ "lǜ", "lv4" },
        .{ "lüè", "lve4" },
        .{ "nǚ", "nv3" },
        .{ "shì", "shi4" },
        .{ "yī", "yi1" },
        .{ "men", "men5" },
        .{ "fú", "fu2" },
        .{ "ǒu", "ou3" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], (try tone3(a, c[0])).?);
    try std.testing.expect((try tone3(a, "ê̄")) == null);
    try std.testing.expect((try tone3(a, "a b")) == null);
    try std.testing.expect((try tone3(a, "")) == null);
}

test "按 Unihan 与字频表挑字" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var recs: std.AutoHashMapUnmanaged(u21, Rec) = .empty;
    var version: []const u8 = "";
    try parseUnihan(a, try sampleUnihan(a), &recs, &version);
    try std.testing.expectEqualStrings("0.0.0", version);

    // 不给字频：同音节取码位小的（世 在 是 之前）。
    var no_freq: std.AutoHashMapUnmanaged(u21, i64) = .empty;
    const t1 = try build(a, &recs, &no_freq);
    // 一（变调也算读音）、不（变调）、暖（词典里没有）、黎（多音）、卓（与 kMandarin 不同）、念（不在一级字）都不收。
    try std.testing.expectEqualStrings(
        "{\n\"lve4\": \"略\",\n\"men5\": \"们\",\n\"nv3\": \"女\",\n\"shi4\": \"世\"\n}\n",
        try tableJson(a, t1),
    );

    // 给字频：是 比 世 常见。
    var freqs: std.AutoHashMapUnmanaged(u21, i64) = .empty;
    try parseFreq(a, "的 31859 uj\n是 80000 v\n世\t3000 n\nAT&T 3 nz\n行 1000\n的不算 -5\n", &freqs);
    try std.testing.expectEqual(@as(i64, 31859), freqs.get('的').?);
    try std.testing.expectEqual(@as(i64, 80000), freqs.get('是').?);
    try std.testing.expectEqual(@as(i64, 1000), freqs.get('行').?);
    try std.testing.expect(freqs.get('不') == null);
    const t2 = try build(a, &recs, &freqs);
    try std.testing.expectEqualStrings(
        "{\n\"lve4\": \"略\",\n\"men5\": \"们\",\n\"nv3\": \"女\",\n\"shi4\": \"是\"\n}\n",
        try tableJson(a, t2),
    );
    try std.testing.expectEqualStrings("{}\n", try tableJson(a, &.{}));
}

test "JSON 的取值" {
    try std.testing.expectEqualStrings("女", textOf(.{ .string = "女" }));
    try std.testing.expectEqualStrings("", textOf(.{ .integer = 1 }));
}
