//! `zzdev json`：给 shell 脚本用的 JSON 小工具，替代原先 justfile 与 scripts/e2e.sh 里的 `python3 -c`。
//!
//!   zzdev json obj [--json|--str 键=值 …]
//!       拼一个 JSON 对象写到标准输出。键里的点表示嵌套（a.b.c）；键后面带加号（a.b+=值）表示追加到数组。
//!       值默认自动判断：true、false、null 与数字按原样，其余当文字；--json 只管紧跟着的那一项，值是一段
//!       JSON；--str 同样只管一项，值一律当文字。
//!   zzdev json eq 甲.json 乙.json [--ignore 顶层键 …]
//!       两个 JSON 文件按语义比较（对象的键不看先后，数字按值），忽略列出的顶层键；
//!       相同时退出 0；不同时打印第一处差异，退出 1。
//!   zzdev json all 文件 路径 …
//!       列出的路径（a.b[2].c）在文件里都是 true 时退出 0，否则打印不是 true 的那几项，退出 1。

const std = @import("std");
const json = std.json;
const common = @import("../common.zig");
const sys = @import("../sys.zig");
const Ctx = @import("ctx.zig").Ctx;
const Allocator = std.mem.Allocator;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn usage() void {
    std.debug.print(
        \\用法：
        \\  zzdev json obj [--json|--str 键=值 …]                 拼一个 JSON 对象（键里的点表示嵌套，键后带 + 表示追加到数组）
        \\  zzdev json eq 甲.json 乙.json [--ignore 顶层键 …]        比较两个 JSON 文件，不同时打印第一处差异并退出 1
        \\  zzdev json all 文件 路径 …                              列出的路径都是 true 时退出 0，否则退出 1
        \\
    , .{});
}

/// 写到标准输出（一行）。
fn emit(io: std.Io, text: []const u8) void {
    var buf: [1 << 16]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(text) catch {};
    w.interface.writeAll("\n") catch {};
    w.interface.flush() catch {};
}

pub fn run(ctx: *Ctx) !u8 {
    if (ctx.args.len == 0) {
        usage();
        return 2;
    }
    const mode = ctx.args[0];
    const rest = ctx.args[1..];
    if (eql(mode, "obj")) return objCmd(ctx, rest);
    if (eql(mode, "eq")) return eqCmd(ctx, rest);
    if (eql(mode, "all")) return allCmd(ctx, rest);
    std.debug.print("zzdev json：不认识的用法“{s}”\n\n", .{mode});
    usage();
    return 2;
}

// ───────────────────────────── 取值与比较 ─────────────────────────────

fn isNumber(s: []const u8) bool {
    var p: usize = 0;
    if (p < s.len and (s[p] == '-' or s[p] == '+')) p += 1;
    const int_start = p;
    while (p < s.len and std.ascii.isDigit(s[p])) p += 1;
    const int_len = p - int_start;
    // JSON 不允许整数部分带前导的零（“007”），这种写法当文字。
    if (int_len > 1 and s[int_start] == '0') return false;
    var frac_len: usize = 0;
    if (p < s.len and s[p] == '.') {
        p += 1;
        const fs = p;
        while (p < s.len and std.ascii.isDigit(s[p])) p += 1;
        frac_len = p - fs;
    }
    if (int_len == 0 and frac_len == 0) return false;
    if (p < s.len and (s[p] == 'e' or s[p] == 'E')) {
        p += 1;
        if (p < s.len and (s[p] == '-' or s[p] == '+')) p += 1;
        const es = p;
        while (p < s.len and std.ascii.isDigit(s[p])) p += 1;
        if (p == es) return false;
    }
    return p == s.len;
}

fn autoValue(s: []const u8) json.Value {
    if (eql(s, "true")) return .{ .bool = true };
    if (eql(s, "false")) return .{ .bool = false };
    if (eql(s, "null")) return .null;
    if (isNumber(s)) {
        if (std.fmt.parseInt(i64, s, 10)) |i| return .{ .integer = i } else |_| {}
        if (std.fmt.parseFloat(f64, s)) |f| return .{ .float = f } else |_| {}
    }
    return .{ .string = s };
}

fn isNumberValue(v: json.Value) bool {
    return v == .integer or v == .float or v == .number_string;
}

fn numberOf(v: json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}

/// 按语义相等：对象不看键的先后，数字按值（1 与 1.0 相同）。
pub fn jsonEql(x: json.Value, y: json.Value) bool {
    switch (x) {
        .null => return y == .null,
        .bool => |b| return y == .bool and y.bool == b,
        .integer, .float, .number_string => {
            if (!isNumberValue(y)) return false;
            if (x == .integer and y == .integer) return x.integer == y.integer;
            return numberOf(x) == numberOf(y);
        },
        .string => |s| return y == .string and eql(y.string, s),
        .array => |arr| {
            if (y != .array or y.array.items.len != arr.items.len) return false;
            for (arr.items, y.array.items) |p, q| if (!jsonEql(p, q)) return false;
            return true;
        },
        .object => |o| {
            if (y != .object or y.object.count() != o.count()) return false;
            var it = o.iterator();
            while (it.next()) |e| {
                const q = y.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEql(e.value_ptr.*, q)) return false;
            }
            return true;
        },
    }
}

/// 第一处差异的位置（例如 `scenes[2].data.title`）；相同时为 null。
pub fn firstDiff(a: Allocator, x: json.Value, y: json.Value, path: []const u8) ?[]const u8 {
    if (jsonEql(x, y)) return null;
    switch (x) {
        .object => |o| {
            if (y != .object) return path;
            var it = o.iterator();
            while (it.next()) |e| {
                const sub = if (path.len == 0) e.key_ptr.* else std.fmt.allocPrint(a, "{s}.{s}", .{ path, e.key_ptr.* }) catch path;
                if (y.object.get(e.key_ptr.*)) |q| {
                    if (firstDiff(a, e.value_ptr.*, q, sub)) |d| return d;
                } else return sub;
            }
            var it2 = y.object.iterator();
            while (it2.next()) |e| {
                if (o.get(e.key_ptr.*) == null) return if (path.len == 0) e.key_ptr.* else std.fmt.allocPrint(a, "{s}.{s}", .{ path, e.key_ptr.* }) catch path;
            }
            return path;
        },
        .array => |arr| {
            if (y != .array) return path;
            for (arr.items, 0..) |item, i| {
                if (i >= y.array.items.len) break;
                const sub = std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }) catch path;
                if (firstDiff(a, item, y.array.items[i], sub)) |d| return d;
            }
            if (arr.items.len != y.array.items.len) return std.fmt.allocPrint(a, "{s}[{d}]", .{ path, @min(arr.items.len, y.array.items.len) }) catch path;
            return path;
        },
        else => return if (path.len == 0) "（整个文件）" else path,
    }
}

/// 按路径取值：`a.b[2].c`，也支持 `[0]`。
pub fn get(v: json.Value, path: []const u8) ?json.Value {
    var cur = v;
    var i: usize = 0;
    while (i < path.len) {
        if (path[i] == '.') i += 1;
        if (i < path.len and path[i] == '[') {
            const close = std.mem.indexOfScalarPos(u8, path, i, ']') orelse return null;
            const idx = std.fmt.parseInt(usize, path[i + 1 .. close], 10) catch return null;
            if (cur != .array or idx >= cur.array.items.len) return null;
            cur = cur.array.items[idx];
            i = close + 1;
            continue;
        }
        const start = i;
        while (i < path.len and path[i] != '.' and path[i] != '[') i += 1;
        const key = path[start..i];
        if (cur != .object) return null;
        cur = cur.object.get(key) orelse return null;
    }
    return cur;
}

/// 读一个 JSON 文件；读不了或不是 JSON 时打印原因，返回 null。
fn loadFile(ctx: *Ctx, path: []const u8) ?json.Value {
    const bytes = sys.readFile(ctx.io, ctx.arena, path, 256 << 20) catch |e| {
        std.debug.print("zzdev json：读不了 {s}：{s}\n", .{ path, @errorName(e) });
        return null;
    };
    return common.parse(ctx.arena, bytes) catch |e| {
        std.debug.print("zzdev json：{s} 不是合法的 JSON：{s}\n", .{ path, @errorName(e) });
        return null;
    };
}

fn shorthand(a: Allocator, v: json.Value) []const u8 {
    return common.stringify(a, v) catch "{}";
}

// ───────────────────────────── obj ─────────────────────────────

const PutError = error{ NotObject, NotArray };

/// 把值放进 root：键里的点表示逐层进去（不是对象的层就新建对象）；append 时这一层要是数组（没有就新建）。
fn put(a: Allocator, root: *json.Value, key: []const u8, v: json.Value, append: bool) PutError!void {
    var cur: *json.Value = root;
    var it = std.mem.splitScalar(u8, key, '.');
    while (it.next()) |seg| {
        const last = it.peek() == null;
        if (cur.* != .object) return error.NotObject;
        if (!last) {
            if (cur.object.getPtr(seg)) |p| {
                cur = p;
            } else {
                cur.object.put(a, seg, .{ .object = .empty }) catch return error.NotObject;
                cur = cur.object.getPtr(seg).?;
            }
            continue;
        }
        if (append) {
            if (cur.object.get(seg)) |existing| {
                if (existing != .array) return error.NotArray;
                var arr = existing;
                arr.array.append(v) catch return error.NotArray;
                cur.object.put(a, seg, arr) catch return error.NotObject;
            } else {
                var arr = json.Array.init(a);
                arr.append(v) catch return error.NotArray;
                cur.object.put(a, seg, .{ .array = arr }) catch return error.NotObject;
            }
        } else {
            cur.object.put(a, seg, v) catch return error.NotObject;
        }
    }
}

fn objCmd(ctx: *Ctx, args: []const []const u8) !u8 {
    const a = ctx.arena;
    var root: json.Value = .{ .object = .empty };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        // --json、--str 只管紧跟着的那一项。
        var mode: enum { auto, json_text, str } = .auto;
        const arg = args[i];
        if (eql(arg, "--json") or eql(arg, "--str")) {
            mode = if (arg[2] == 'j') .json_text else .str;
            i += 1;
            if (i >= args.len) {
                std.debug.print("zzdev json obj：{s} 后面要跟 键=值\n\n", .{arg});
                usage();
                return 2;
            }
        }
        const item = args[i];
        if (item.len == 0 or item[0] == '-') {
            std.debug.print("zzdev json obj：不认识的参数“{s}”\n\n", .{item});
            usage();
            return 2;
        }
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse {
            std.debug.print("zzdev json obj：每一项都要写成 键=值，实际是“{s}”\n\n", .{item});
            usage();
            return 2;
        };
        const append = eq > 0 and item[eq - 1] == '+';
        const key = if (append) item[0 .. eq - 1] else item[0..eq];
        const val = item[eq + 1 ..];
        if (key.len == 0) {
            std.debug.print("zzdev json obj：“{s}”没有键\n\n", .{item});
            return 2;
        }
        const v: json.Value = switch (mode) {
            .str => .{ .string = val },
            .json_text => common.parse(a, val) catch {
                std.debug.print("zzdev json obj：“{s}”的值不是合法的 JSON\n", .{key});
                return 2;
            },
            .auto => autoValue(val),
        };
        put(a, &root, key, v, append) catch |e| {
            switch (e) {
                error.NotObject => std.debug.print("zzdev json obj：“{s}”经过的地方已经是别的值，不是对象\n", .{key}),
                error.NotArray => std.debug.print("zzdev json obj：“{s}”已经是别的值，追加（+=）要它是数组\n", .{key}),
            }
            return 2;
        };
    }
    const text = try common.stringify(a, root);
    emit(ctx.io, text);
    return 0;
}

// ───────────────────────────── eq ─────────────────────────────

fn eqCmd(ctx: *Ctx, args: []const []const u8) !u8 {
    const a = ctx.arena;
    var files: std.ArrayList([]const u8) = .empty;
    var ignores: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--ignore")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("zzdev json eq：--ignore 后面要跟键名\n\n", .{});
                usage();
                return 2;
            }
            try ignores.append(a, args[i]);
        } else if (std.mem.startsWith(u8, arg, "--ignore=")) {
            try ignores.append(a, arg["--ignore=".len..]);
        } else if (arg.len == 0 or arg[0] == '-') {
            std.debug.print("zzdev json eq：不认识的参数“{s}”\n\n", .{arg});
            usage();
            return 2;
        } else {
            try files.append(a, arg);
        }
    }
    if (files.items.len != 2) {
        std.debug.print("zzdev json eq：要给两个 JSON 文件\n\n", .{});
        usage();
        return 2;
    }
    const x = loadFile(ctx, files.items[0]) orelse return 2;
    const y = loadFile(ctx, files.items[1]) orelse return 2;
    var xx = x;
    var yy = y;
    for (ignores.items) |k| {
        if (xx == .object) _ = xx.object.orderedRemove(k);
        if (yy == .object) _ = yy.object.orderedRemove(k);
    }
    if (jsonEql(xx, yy)) return 0;
    emit(ctx.io, try std.fmt.allocPrint(a, "不同：{s}", .{firstDiff(a, xx, yy, "") orelse ""}));
    return 1;
}

// ───────────────────────────── all ─────────────────────────────

fn allCmd(ctx: *Ctx, args: []const []const u8) !u8 {
    if (args.len < 2) {
        std.debug.print("zzdev json all：要给一个 JSON 文件和至少一个路径\n\n", .{});
        usage();
        return 2;
    }
    const v = loadFile(ctx, args[0]) orelse return 2;
    var ok = true;
    for (args[1..]) |path| {
        const got = get(v, path);
        if (got != null and got.? == .bool and got.?.bool) continue;
        ok = false;
        const shown = if (got) |g| shorthand(ctx.arena, g) else "（没有这个路径）";
        emit(ctx.io, try std.fmt.allocPrint(ctx.arena, "“{s}”不是 true：{s}", .{ path, shown }));
    }
    return if (ok) 0 else 1;
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;

test "自动判断值的类型" {
    try testing.expect(autoValue("true") == .bool);
    try testing.expect(autoValue("false").bool == false);
    try testing.expect(autoValue("null") == .null);
    try testing.expectEqual(@as(i64, 12), autoValue("12").integer);
    try testing.expectEqualStrings("007", autoValue("007").string);
    try testing.expectEqual(@as(i64, 0), autoValue("0").integer);
    try testing.expectEqual(@as(i64, -3), autoValue("-3").integer);
    try testing.expectEqual(@as(f64, 1.5), autoValue("1.5").float);
    try testing.expectEqual(@as(f64, 100000), autoValue("1e5").float);
    try testing.expectEqualStrings("out/draft", autoValue("out/draft").string);
    try testing.expectEqualStrings("1.2.3", autoValue("1.2.3").string);
    try testing.expectEqualStrings("主机甲", autoValue("主机甲").string);
    try testing.expectEqualStrings("", autoValue("").string);
    try testing.expectEqualStrings("x1", autoValue("x1").string);
}

test "拼对象：嵌套、追加、三种值的写法" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root: json.Value = .{ .object = .empty };
    try put(a, &root, "storyboard", .{ .string = "examples/minute.json" }, false);
    try put(a, &root, "draft", .{ .bool = true }, false);
    try put(a, &root, "config.audio.music_dir", .{ .string = "/m" }, false);
    try put(a, &root, "config.speech.command", .{ .string = "a.sh" }, true);
    try put(a, &root, "config.speech.command", .{ .string = "主机甲" }, true);
    const text = try common.stringify(a, root);
    try testing.expectEqualStrings("{\"storyboard\":\"examples/minute.json\",\"draft\":true,\"config\":{\"audio\":{\"music_dir\":\"/m\"},\"speech\":{\"command\":[\"a.sh\",\"主机甲\"]}}}", text);
    // 键里的点进到字符串里去会出错；往不是数组的地方追加也会出错。
    try testing.expectError(error.NotObject, put(a, &root, "storyboard.look", .{ .string = "diorama" }, false));
    try testing.expect(jsonEql(try common.parse(a, text), try common.parse(a,
        \\{"storyboard":"examples/minute.json","draft":true,"config":{"audio":{"music_dir":"/m"},"speech":{"command":["a.sh","主机甲"]}}}
    )));
    try testing.expectError(error.NotObject, put(a, &root, "draft.x", .null, false));
    try testing.expectError(error.NotArray, put(a, &root, "draft", .null, true));
}

test "按语义比较与第一处差异" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const x = try common.parse(a, "{\"a\":1,\"b\":[1,2,{\"c\":\"x\"}],\"d\":1.0}");
    const y = try common.parse(a, "{\"d\":1,\"b\":[1,2,{\"c\":\"y\"}],\"a\":1.0}");
    try testing.expect(jsonEql(x, try common.parse(a, "{\"b\":[1,2,{\"c\":\"x\"}],\"a\":1,\"d\":1.0}")));
    try testing.expect(!jsonEql(x, y));
    try testing.expectEqualStrings("b[2].c", firstDiff(a, x, y, "").?);
    try testing.expectEqualStrings("a", firstDiff(a, try common.parse(a, "{\"a\":1}"), try common.parse(a, "{\"a\":2}"), "").?);
    try testing.expectEqualStrings("b[1]", firstDiff(a, try common.parse(a, "{\"b\":[1,2]}"), try common.parse(a, "{\"b\":[1]}"), "").?);
    try testing.expect(firstDiff(a, x, x, "") == null);
    try testing.expect(!jsonEql(try common.parse(a, "{\"a\":1}"), try common.parse(a, "{\"a\":1,\"b\":null}")));
}

test "按路径取值" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v = try common.parse(a, "{\"ok\":true,\"check\":{\"passed\":true,\"items\":[{\"name\":\"版式\"},{\"name\":\"静音\",\"passed\":false}]}}");
    try testing.expect(get(v, "ok").? == .bool);
    try testing.expect(get(v, "check.passed").?.bool);
    try testing.expectEqualStrings("静音", get(v, "check.items[1].name").?.string);
    try testing.expect(get(v, "check.items[5]") == null);
    try testing.expect(get(v, "check.items.name") == null);
    try testing.expect(get(v, "nope") == null);
    const arr = try common.parse(a, "[[10,20],[30]]");
    try testing.expectEqual(@as(i64, 30), get(arr, "[1][0]").?.integer);
}
