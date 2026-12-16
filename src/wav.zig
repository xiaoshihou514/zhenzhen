//! WAV（16 位 PCM）的读写：校验配音、生成静音、拼接整条声音。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Info = struct {
    sample_rate: u32,
    channels: u16,
    bits: u16,
    /// 采样数据在文件里的位置与长度（字节）。
    data_offset: usize,
    data_len: usize,

    pub fn frames(i: Info) usize {
        return i.data_len / (@as(usize, i.channels) * (i.bits / 8));
    }

    pub fn duration(i: Info) f64 {
        return @as(f64, @floatFromInt(i.frames())) / @as(f64, @floatFromInt(i.sample_rate));
    }
};

pub const ParseError = error{ NotWav, Unsupported, Truncated };

pub fn parse(bytes: []const u8) ParseError!Info {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var pos: usize = 12;
    var fmt: ?struct { rate: u32, ch: u16, bits: u16, tag: u16 } = null;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos .. pos + 4];
        var size: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const body = pos + 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body + 16 > bytes.len) return error.Truncated;
            fmt = .{
                .tag = std.mem.readInt(u16, bytes[body..][0..2], .little),
                .ch = std.mem.readInt(u16, bytes[body + 2 ..][0..2], .little),
                .rate = std.mem.readInt(u32, bytes[body + 4 ..][0..4], .little),
                .bits = std.mem.readInt(u16, bytes[body + 14 ..][0..2], .little),
            };
        } else if (std.mem.eql(u8, id, "data")) {
            const f = fmt orelse return error.NotWav;
            if (f.tag != 1 and f.tag != 0xFFFE) return error.Unsupported;
            if (f.bits != 16) return error.Unsupported;
            // 流式写出的 WAV 的长度字段可能是 0 或 0xFFFFFFFF。
            if (size == 0 or size == 0xFFFFFFFF or body + size > bytes.len) size = bytes.len - body;
            return .{ .sample_rate = f.rate, .channels = f.ch, .bits = f.bits, .data_offset = body, .data_len = size - size % (@as(usize, f.ch) * 2) };
        }
        pos = body + size + (size & 1);
    }
    return error.NotWav;
}

pub fn writeHeader(w: *std.Io.Writer, sample_rate: u32, channels: u16, data_len: u32) !void {
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_len, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little);
    try w.writeInt(u16, channels, .little);
    try w.writeInt(u32, sample_rate, .little);
    try w.writeInt(u32, sample_rate * channels * 2, .little);
    try w.writeInt(u16, channels * 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_len, .little);
}

/// 生成一段静音 WAV（单声道 16 位）。
pub fn silence(arena: Allocator, sample_rate: u32, seconds: f64) ![]u8 {
    const n: usize = @intFromFloat(@round(seconds * @as(f64, @floatFromInt(sample_rate))));
    const out = try arena.alloc(u8, 44 + n * 2);
    var w: std.Io.Writer = .fixed(out[0..44]);
    try writeHeader(&w, sample_rate, 1, @intCast(n * 2));
    @memset(out[44..], 0);
    return out;
}

test "静音的读写" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const s = try silence(arena_state.allocator(), 24000, 1.5);
    const info = try parse(s);
    try std.testing.expectEqual(@as(u32, 24000), info.sample_rate);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), info.duration(), 1e-9);
}
