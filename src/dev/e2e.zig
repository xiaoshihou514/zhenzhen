//! `zzdev e2e-check <出片目录>`：端到端测试（scripts/e2e.sh）里核对结果的那一段，替代原先的一大段 Python。
//! 读出片目录里的 first.json、second.json、check.json、check-noise.json：两次出片的结果与产物、第二次是否
//! 全部命中缓存、单独的成片检查、有没有选片头曲，再用 ffmpeg 量两处电平（片头曲单独出现时的响度、停顿处
//! 的底噪），并看底噪算静音、不是数字静音。失败逐条打印到标准输出，最后一行是总结；退出码 0（通过）或 1。

const std = @import("std");
const json = std.json;
const common = @import("../common.zig");
const sys = @import("../sys.zig");
const Ctx = @import("ctx.zig").Ctx;
const music = @import("music.zig");
const Allocator = std.mem.Allocator;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn field(v: json.Value, key: []const u8) ?json.Value {
    const o = common.getObject(v) orelse return null;
    return common.field(o, key);
}

fn numOf(v: json.Value, key: []const u8) ?f64 {
    return common.toF64(field(v, key) orelse return null);
}

fn strOf(v: json.Value, key: []const u8) ?[]const u8 {
    const o = common.getObject(v) orelse return null;
    return common.str(o, key);
}

/// JSON 的 true（别的一律不算）。
fn truthy(v: json.Value) bool {
    return v == .bool and v.bool;
}

fn text(a: Allocator, v: json.Value) []const u8 {
    return common.stringify(a, v) catch "?";
}

/// 数组里第一个 `name` 等于 name 的对象。
fn itemNamed(items: json.Value, name: []const u8) ?json.Value {
    if (items != .array) return null;
    for (items.array.items) |it| {
        if (strOf(it, "name")) |n| if (eql(n, name)) return it;
    }
    return null;
}

fn hasItemNamed(items: json.Value, name: []const u8) bool {
    return itemNamed(items, name) != null;
}

/// 读出片目录里的一个结果文件；读不了时打印原因，返回 null。
fn load(ctx: *Ctx, dir: []const u8, name: []const u8) ?json.Value {
    const path = std.fs.path.join(ctx.arena, &.{ dir, name }) catch return null;
    const bytes = sys.readFile(ctx.io, ctx.arena, path, 256 << 20) catch |e| {
        std.debug.print("e2e-check：读不了 {s}：{s}\n", .{ path, @errorName(e) });
        return null;
    };
    return common.parse(ctx.arena, bytes) catch |e| {
        std.debug.print("e2e-check：{s} 不是合法的 JSON：{s}\n", .{ path, @errorName(e) });
        return null;
    };
}

fn fileSize(ctx: *Ctx, path: []const u8) u64 {
    if (path.len == 0) return 0;
    return sys.fileSize(ctx.io, path) orelse 0;
}

/// ffmpeg 的 astats 输出里最后一处 `RMS level dB: ` 后面的数（或 -inf）。
pub fn lastRms(text_in: []const u8) ?[]const u8 {
    const mark = "RMS level dB: ";
    var last: ?[]const u8 = null;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text_in, i, mark)) |p| {
        const q = p + mark.len;
        if (std.mem.startsWith(u8, text_in[q..], "-inf")) {
            last = "-inf";
            i = q + 4;
        } else if (music.scanNumber(text_in, q)) |e| {
            last = text_in[q..e];
            i = e;
        } else {
            i = q;
        }
    }
    return last;
}

const Level = struct {
    /// 整体响度（LUFS）与均方根电平（dBFS）；量不出时为 null，文字是“None”（与原来的 Python 相同）。
    lufs: ?f64 = null,
    lufs_text: []const u8 = "None",
    rms: ?f64 = null,
    rms_text: []const u8 = "None",
};

/// 量成片里从 start 秒起 dur 秒这一段的响度与均方根电平。
fn level(ctx: *Ctx, video: []const u8, start: []const u8, dur: []const u8) Level {
    const r = sys.run(ctx.arena, ctx.io, &.{ "ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-ss", start, "-t", dur, "-i", video, "-vn", "-af", "ebur128=framelog=verbose,astats=measure_overall=RMS_level:measure_perchannel=none", "-f", "null", "-" }, .{ .timeout_s = 600 });
    var out = Level{};
    if (music.lufsText(r.stderr)) |t| {
        out.lufs = std.fmt.parseFloat(f64, t) catch null;
        out.lufs_text = t;
    }
    if (lastRms(r.stderr)) |t| {
        out.rms = std.fmt.parseFloat(f64, t) catch null;
        out.rms_text = t;
    }
    return out;
}

fn emit(io: std.Io, line: []const u8) void {
    var buf: [1 << 16]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(line) catch {};
    w.interface.writeAll("\n") catch {};
    w.interface.flush() catch {};
}

const Checker = struct {
    a: Allocator,
    bad: std.ArrayList([]const u8) = .empty,

    fn need(c: *Checker, cond: bool, comptime fmt: []const u8, args: anytype) void {
        if (cond) return;
        const msg = std.fmt.allocPrint(c.a, fmt, args) catch "（内存不足，问题未能记录）";
        c.bad.append(c.a, msg) catch {};
    }
};

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    if (ctx.args.len != 1) {
        std.debug.print("用法：zzdev e2e-check <出片目录>（核对 scripts/e2e.sh 写在目录里的结果）\n", .{});
        return 2;
    }
    const dir = ctx.args[0];
    var c = Checker{ .a = a };
    const first = load(ctx, dir, "first.json") orelse return 2;
    const second = load(ctx, dir, "second.json") orelse return 2;
    const check = load(ctx, dir, "check.json") orelse return 2;
    const noise_check = load(ctx, dir, "check-noise.json") orelse return 2;

    c.need(truthy(field(first, "ok") orelse .null), "第一次出片失败：{s}", .{text(a, field(first, "problems") orelse .null)});
    for ([_][]const u8{ "video", "srt", "cover", "chapters" }) |k| {
        c.need(fileSize(ctx, strOf(first, k) orelse "") > 0, "缺少产物 {s}", .{k});
    }
    const duration = numOf(first, "duration") orelse 0;
    c.need(duration >= 55 and duration <= 80, "时长 {d} 不在 55～80 秒", .{duration});
    const first_check = field(first, "check") orelse .null;
    c.need(truthy(field(first_check, "passed") orelse .null), "成片检查不合格", .{});
    c.need((numOf(field(first, "evidence") orelse .null, "checked") orelse 0) > 0, "没有做出处检查", .{});
    var first_line: ?[]const u8 = null;
    if (strOf(first, "chapters")) |p| {
        if (sys.readFile(ctx.io, a, p, 16 << 20)) |bytes| {
            const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
            first_line = bytes[0..end];
        } else |_| {}
    }
    c.need(first_line != null and eql(first_line.?, "00:00 片头"), "章节清单第一行不对", .{});
    // 第二版：转场、烧进画面的字幕、两种尺寸的封面、版式检查。
    c.need((numOf(first, "transitions") orelse 0) > 0, "没有转场", .{});
    c.need(truthy(field(first, "subtitles_burned") orelse .null), "字幕没有烧进画面", .{});
    c.need(fileSize(ctx, strOf(first, "cover_720") orelse "") > 0, "缺少 1280×720 的封面", .{});
    c.need(hasItemNamed(field(first_check, "items") orelse .null, "版式"), "成片检查没有版式一项", .{});
    c.need(truthy(field(second, "ok") orelse .null), "第二次出片失败", .{});
    const sp = field(second, "speech") orelse .null;
    const cached = numOf(sp, "cached");
    const requested = numOf(sp, "requested");
    c.need(cached != null and requested != null and cached.? == requested.?, "第二次配音没有全部命中缓存：{s}", .{text(a, sp)});
    var enc: std.ArrayList(json.Value) = .empty;
    if (field(second, "timings")) |ts| {
        if (ts == .array) for (ts.array.items) |t| {
            if (strOf(t, "stage")) |s| if (eql(s, "编码")) try enc.append(a, t);
        };
    }
    const enc_fast = enc.items.len > 0 and (numOf(enc.items[0], "seconds") orelse 1) < 1.0;
    c.need(enc_fast, "第二次仍在编码：{s}", .{text(a, json.Value{ .array = listOf(a, enc.items) })});
    c.need(truthy(field(check, "ok") orelse .null) and truthy(field(check, "passed") orelse .null), "单独检查不合格：{s}", .{text(a, field(check, "problems") orelse .null)});
    // 声音（H1、H2、H5）：选了曲、片头曲在，停顿处是底噪（约 −62 dBFS），底噪算静音、但不是数字静音。
    var has_theme = false;
    if (field(first, "music")) |ms| {
        if (ms == .array) for (ms.array.items) |m| {
            if (m == .string and std.mem.startsWith(u8, m.string, "片头曲：")) has_theme = true;
        };
    }
    c.need(has_theme, "没有选片头曲：{s}", .{text(a, field(first, "music") orelse .null)});
    const video = strOf(first, "video") orelse "";
    const theme = level(ctx, video, "0.3", "3");
    c.need(theme.lufs != null and theme.lufs.? >= -21 and theme.lufs.? <= -15, "片头曲单独出现时的响度 {s} LUFS，应约 −18", .{theme.lufs_text});
    const noise = level(ctx, video, "20", "4");
    c.need(noise.rms != null and noise.rms.? >= -66 and noise.rms.? <= -58, "停顿处的底噪 {s} dBFS，应约 −62", .{noise.rms_text});
    const items = field(noise_check, "items") orelse .null;
    const silence = itemNamed(items, "静音");
    c.need(silence != null and !truthy(field(silence.?, "passed") orelse .null), "底噪没有被当作静音：{s}", .{text(a, silence orelse .null)});
    const noise_item = itemNamed(items, "底噪");
    c.need(noise_item != null and truthy(field(noise_item.?, "passed") orelse .null), "停顿处有数字静音：{s}", .{text(a, noise_item orelse .null)});

    for (c.bad.items) |b| emit(ctx.io, try std.fmt.allocPrint(a, "失败：{s}", .{b}));
    if (c.bad.items.len == 0) {
        emit(ctx.io, "端到端：通过");
        return 0;
    }
    emit(ctx.io, try std.fmt.allocPrint(a, "端到端：{d} 项失败", .{c.bad.items.len}));
    return 1;
}

fn listOf(a: Allocator, items: []const json.Value) json.Array {
    var arr = json.Array.init(a);
    for (items) |it| arr.append(it) catch {};
    return arr;
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

test "电平的文本" {
    const out =
        \\[Parsed_astats_1 @ 0x1] Overall
        \\[Parsed_astats_1 @ 0x1] RMS level dB: -62.4
        \\[Parsed_astats_1 @ 0x1] Peak level dB: -49.0
        \\[Parsed_ebur128_0 @ 0x1] Summary:
        \\
        \\  Integrated loudness:
        \\    I:         -18.0 LUFS
        \\
        \\[Parsed_astats_1 @ 0x1] Overall
        \\[Parsed_astats_1 @ 0x1] RMS level dB: -62.7
    ;
    try testing.expectEqualStrings("-62.7", lastRms(out).?);
    try testing.expectEqualStrings("-62.4", lastRms("RMS level dB: -62.4\nRMS level dB: x").?);
    try testing.expectEqualStrings("-inf", lastRms("RMS level dB: -inf").?);
    try testing.expect(lastRms("没有") == null);
    try testing.expectEqualStrings("-18.0", music.lufsText(out).?);
}

test "按名字找检查项" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v = try common.parse(a, "{\"items\":[{\"name\":\"静音\",\"passed\":false},{\"name\":\"底噪\",\"passed\":true}]}");
    const items = field(v, "items").?;
    try testing.expect(!truthy(field(itemNamed(items, "静音").?, "passed").?));
    try testing.expect(truthy(field(itemNamed(items, "底噪").?, "passed").?));
    try testing.expect(itemNamed(items, "版式") == null);
    try testing.expect(!hasItemNamed(.null, "版式"));
}
