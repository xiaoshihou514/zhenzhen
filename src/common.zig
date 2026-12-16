//! 各模块共用的小件：问题清单、JSON 取值与输出。

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;

/// 问题清单：中文逐条列出，带位置（例如 `scenes[12].lines[3].step`）。
pub const Problems = struct {
    arena: Allocator,
    items: std.ArrayList([]const u8) = .empty,

    pub fn init(arena: Allocator) Problems {
        return .{ .arena = arena };
    }

    pub fn add(p: *Problems, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(p.arena, fmt, args) catch "（内存不足，问题未能记录）";
        p.items.append(p.arena, s) catch {};
    }

    pub fn ok(p: Problems) bool {
        return p.items.items.len == 0;
    }

    pub fn slice(p: Problems) []const []const u8 {
        return p.items.items;
    }
};

/// 拼路径：`scenes[3]`、`scenes[3].data.title`。
pub fn path(arena: Allocator, base: []const u8, name: []const u8) []const u8 {
    if (base.len == 0) return name;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ base, name }) catch base;
}

pub fn pathIndex(arena: Allocator, base: []const u8, i: usize) []const u8 {
    return std.fmt.allocPrint(arena, "{s}[{d}]", .{ base, i }) catch base;
}

pub fn typeName(v: json.Value) []const u8 {
    return switch (v) {
        .null => "空值",
        .bool => "布尔值",
        .integer, .float, .number_string => "数字",
        .string => "字符串",
        .array => "数组",
        .object => "对象",
    };
}

pub fn getObject(v: json.Value) ?json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

pub fn field(obj: json.ObjectMap, key: []const u8) ?json.Value {
    const v = obj.get(key) orelse return null;
    if (v == .null) return null;
    return v;
}

pub fn str(obj: json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = field(obj, key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn num(obj: json.ObjectMap, key: []const u8) ?f64 {
    const v = field(obj, key) orelse return null;
    return toF64(v);
}

pub fn toF64(v: json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

pub fn int(obj: json.ObjectMap, key: []const u8) ?i64 {
    const v = field(obj, key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (@floor(f) == f) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn boolean(obj: json.ObjectMap, key: []const u8) ?bool {
    const v = field(obj, key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

pub fn array(obj: json.ObjectMap, key: []const u8) ?[]json.Value {
    const v = field(obj, key) orelse return null;
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

/// 把任意值写成 JSON 字符串。
pub fn stringify(arena: Allocator, v: anytype) ![]u8 {
    return json.Stringify.valueAlloc(arena, v, .{ .emit_null_optional_fields = false });
}

pub fn stringifyPretty(arena: Allocator, v: anytype) ![]u8 {
    return json.Stringify.valueAlloc(arena, v, .{ .emit_null_optional_fields = false, .whitespace = .indent_2 });
}

pub fn parse(arena: Allocator, bytes: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, arena, bytes, .{ .duplicate_field_behavior = .use_last });
}

/// 64 位 FNV-1a 散列的十六进制串（缓存文件名用）。
pub fn hashHex(arena: Allocator, parts: []const []const u8) []const u8 {
    var h = std.hash.Fnv1a_64.init();
    for (parts) |p| {
        h.update(p);
        h.update("\x1f");
    }
    return std.fmt.allocPrint(arena, "{x:0>16}", .{h.final()}) catch "0";
}

/// 文字里有没有链接（F3：画面上不出现模型给的链接）。
pub fn hasUrl(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "http://") != null or std.mem.indexOf(u8, s, "https://") != null or
        std.mem.indexOf(u8, s, "www.") != null;
}

/// 把秒数写成 `00:00` 或 `0:00:00`。
pub fn clock(arena: Allocator, seconds: f64) []const u8 {
    const total: u64 = @intFromFloat(@max(0, @floor(seconds)));
    const h = total / 3600;
    const m = (total % 3600) / 60;
    const s = total % 60;
    if (h > 0) return std.fmt.allocPrint(arena, "{d}:{d:0>2}:{d:0>2}", .{ h, m, s }) catch "";
    return std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}", .{ m, s }) catch "";
}

test "问题清单与散列" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p = Problems.init(arena.allocator());
    p.add("{s}：缺少字段", .{"scenes[0]"});
    try std.testing.expect(!p.ok());
    try std.testing.expectEqualStrings("scenes[0]：缺少字段", p.slice()[0]);
    const a = hashHex(arena.allocator(), &.{ "a", "b" });
    const b = hashHex(arena.allocator(), &.{ "ab", "" });
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expectEqualStrings("01:05", clock(arena.allocator(), 65.4));
}
