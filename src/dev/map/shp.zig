//! shapefile（.shp 与 .dbf）的读取，只读地图预处理用到的部分：点、折线、多边形与属性记录。
//!
//! 属性值的读法与原先 Python 版用的 pyshp 一致（data/places.json 要与原来逐字节相同）：
//! 文字去掉首尾空白再去掉末尾的 \0；数值去掉 \0 之后的部分与星号，有小数位的按浮点、没有的按整数，
//! 空值记作 none。记录按文件顺序；带删除标记的记录连同图形一起跳过。

const std = @import("std");
const compat = @import("compat.zig");
const Allocator = std.mem.Allocator;

pub const Pt = [2]f64;

pub const ShapeKind = enum { null_, point, polyline, polygon };

pub const Shape = struct {
    kind: ShapeKind,
    /// 折线的各段、多边形的各环（照文件原样，环的首尾是同一个点）；点是一段两个坐标。
    parts: []const []const Pt,
};

pub const Value = union(enum) {
    text: []const u8,
    int: i64,
    float: f64,
    none,

    /// 文字（不是文字或是空值时是空串）。
    pub fn str(v: Value) []const u8 {
        return switch (v) {
            .text => |s| s,
            else => "",
        };
    }

    /// 数值（不是数值或是空值时为 null）。
    pub fn num(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    pub fn isNone(v: Value) bool {
        return v == .none;
    }
};

pub const Field = struct { name: []const u8, kind: u8, len: usize, dec: u8 };

/// 一个记录：每个字段一项。
pub const Record = []const Value;

pub const Table = struct {
    fields: []const Field,
    shapes: []const Shape,
    records: []const Record,

    /// 字段序号（没有时 null）。
    pub fn col(t: *const Table, name: []const u8) ?usize {
        for (t.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return i;
        return null;
    }

    pub fn get(t: *const Table, rec: usize, c: usize) Value {
        if (rec >= t.records.len or c >= t.fields.len) return .none;
        return t.records[rec][c];
    }

    pub fn text(t: *const Table, rec: usize, name: []const u8) []const u8 {
        return t.get(rec, t.col(name) orelse return "").str();
    }

    pub fn number(t: *const Table, rec: usize, name: []const u8) ?f64 {
        return t.get(rec, t.col(name) orelse return null).num();
    }
};

/// 读 `.shp` 与 `.dbf` 两个文件的内容。带删除标记的记录连同它的图形一起跳过。
pub fn parse(arena: Allocator, shp: []const u8, dbf: []const u8) !Table {
    const shapes = try readShapes(arena, shp);
    const fields = try readFields(arena, dbf);
    const records = try readRecords(arena, dbf, fields);
    if (records.len != shapes.len) return error.RecordCountMismatch;
    var n: usize = 0;
    for (records) |r| {
        if (r.len > 0) n += 1;
    }
    const shapes2 = try arena.alloc(Shape, n);
    const records2 = try arena.alloc(Record, n);
    var i: usize = 0;
    for (shapes, records) |s, r| {
        if (r.len == 0) continue;
        shapes2[i] = s;
        records2[i] = r;
        i += 1;
    }
    return .{ .fields = fields, .shapes = shapes2, .records = records2 };
}

// ───────────────────────────── .shp ─────────────────────────────

fn be32(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}

fn f64at(b: []const u8, off: usize) f64 {
    return @bitCast(std.mem.readInt(u64, b[off..][0..8], .little));
}

fn i32at(b: []const u8, off: usize) i32 {
    return std.mem.readInt(i32, b[off..][0..4], .little);
}

fn readShapes(arena: Allocator, b: []const u8) ![]const Shape {
    if (b.len < 100) return error.BadShp;
    var out: std.ArrayList(Shape) = .empty;
    var off: usize = 100;
    while (off + 8 <= b.len) {
        const words = be32(b, off + 4);
        const content = off + 8;
        const end = content + words * 2;
        if (words < 2 or end > b.len) return error.BadShp;
        const kind: ShapeKind = switch (i32at(b, content)) {
            0 => .null_,
            1 => .point,
            3 => .polyline,
            5 => .polygon,
            else => return error.UnsupportedShape,
        };
        var parts: std.ArrayList([]const Pt) = .empty;
        switch (kind) {
            .null_ => {},
            .point => {
                if (words * 2 < 20) return error.BadShp;
                const pts = try arena.alloc(Pt, 1);
                pts[0] = .{ f64at(b, content + 4), f64at(b, content + 12) };
                try parts.append(arena, pts);
            },
            .polyline, .polygon => {
                const n_parts: usize = @intCast(i32at(b, content + 36));
                const n_points: usize = @intCast(i32at(b, content + 40));
                const parts_off = content + 44;
                const points_off = parts_off + n_parts * 4;
                if (points_off + n_points * 16 > end) return error.BadShp;
                const flat = try arena.alloc(Pt, n_points);
                for (0..n_points) |i| flat[i] = .{ f64at(b, points_off + i * 16), f64at(b, points_off + i * 16 + 8) };
                for (0..n_parts) |i| {
                    const from: usize = @intCast(i32at(b, parts_off + i * 4));
                    const to: usize = if (i + 1 < n_parts) @intCast(i32at(b, parts_off + (i + 1) * 4)) else n_points;
                    if (from > to or to > n_points) return error.BadShp;
                    try parts.append(arena, flat[from..to]);
                }
            },
        }
        try out.append(arena, .{ .kind = kind, .parts = parts.items });
        off = end;
    }
    return out.items;
}

// ───────────────────────────── .dbf ─────────────────────────────

fn readFields(arena: Allocator, b: []const u8) ![]const Field {
    if (b.len < 33) return error.BadDbf;
    const header_len = std.mem.readInt(u16, b[8..10], .little);
    if (header_len < 33 or header_len > b.len) return error.BadDbf;
    var out: std.ArrayList(Field) = .empty;
    var off: usize = 32;
    while (off + 32 <= header_len - 1) : (off += 32) {
        const d = b[off .. off + 32];
        var name_len: usize = 0;
        while (name_len < 11 and d[name_len] != 0) name_len += 1;
        // pyshp：名字遇到 \0 截断，再去掉开头的空白。
        const raw_name = d[0..name_len];
        const name = compat.stripUnicode(raw_name, true);
        try out.append(arena, .{ .name = try arena.dupe(u8, name), .kind = d[11], .len = d[16], .dec = d[17] });
    }
    return out.items;
}

fn readRecords(arena: Allocator, b: []const u8, fields: []const Field) ![]const Record {
    if (b.len < 33) return error.BadDbf;
    const header_len = std.mem.readInt(u16, b[8..10], .little);
    const rec_len: usize = std.mem.readInt(u16, b[10..12], .little);
    if (rec_len == 0) return error.BadDbf;
    var out: std.ArrayList(Record) = .empty;
    var off: usize = header_len;
    while (off + rec_len <= b.len) {
        const rec = b[off .. off + rec_len];
        off += rec_len;
        // 删除标记不是空格：这条记录连同它的图形一起跳过（记一个空记录）。
        if (rec[0] != ' ') {
            try out.append(arena, &.{});
            continue;
        }
        const values = try arena.alloc(Value, fields.len);
        var p: usize = 1;
        for (fields, 0..) |f, i| {
            const raw = rec[p .. p + f.len];
            p += f.len;
            values[i] = parseValue(raw, f);
        }
        try out.append(arena, values);
    }
    return out.items;
}

fn parseValue(raw: []const u8, f: Field) Value {
    switch (f.kind) {
        'N', 'F' => {
            // 去掉 \0 之后的部分与星号（QGIS 的空值）。
            var s = raw;
            if (std.mem.indexOfScalar(u8, s, 0)) |z| s = s[0..z];
            var buf: [64]u8 = undefined;
            var n: usize = 0;
            for (s) |c| {
                if (c == '*') continue;
                if (n >= buf.len) return .none;
                buf[n] = c;
                n += 1;
            }
            const t = std.mem.trim(u8, buf[0..n], " \t\r\n\x0b\x0c");
            if (t.len == 0) return .none;
            if (f.dec > 0) {
                const v = std.fmt.parseFloat(f64, t) catch return .none;
                return .{ .float = v };
            }
            if (std.fmt.parseInt(i64, t, 10)) |v| {
                return .{ .int = v };
            } else |_| {
                // pyshp：整数读不了就按浮点读再截断。
                const v = std.fmt.parseFloat(f64, t) catch return .none;
                if (!std.math.isFinite(v) or @abs(v) >= 9.2e18) return .none;
                return .{ .int = @intFromFloat(@trunc(v)) };
            }
        },
        'L' => {
            if (raw.len == 0 or raw[0] == ' ') return .none;
            return .{ .text = raw[0..1] };
        },
        else => {
            // 文字：去掉首尾空白，再去掉末尾的 \0（与 pyshp 的顺序相同）。
            const s = compat.stripUnicode(raw, false);
            var end = s.len;
            while (end > 0 and s[end - 1] == 0) end -= 1;
            var t = s[0..end];
            // 不是合法的 UTF-8 时原样保留（Natural Earth 的文件都是合法的）。
            if (!std.unicode.utf8ValidateSlice(t)) t = t;
            return .{ .text = t };
        },
    }
}

test "属性值的读法" {
    const f1 = Field{ .name = "A", .kind = 'C', .len = 5, .dec = 0 };
    try std.testing.expectEqualStrings("x", parseValue("x    ", f1).str());
    try std.testing.expectEqualStrings("", parseValue("   \x00", f1).str());
    try std.testing.expectEqualStrings("ab", parseValue(" ab\x00\x00", f1).str());
    const f2 = Field{ .name = "N", .kind = 'N', .len = 11, .dec = 6 };
    try std.testing.expectEqual(@as(f64, 116.977), parseValue("  116.97700", f2).num().?);
    try std.testing.expect(parseValue("***********", f2).isNone());
    const f3 = Field{ .name = "M", .kind = 'N', .len = 12, .dec = 0 };
    try std.testing.expectEqual(@as(i64, 1234), parseValue("        1234", f3).int);
    try std.testing.expectEqual(@as(i64, 12), parseValue("12.7       ", f3).int);
}
