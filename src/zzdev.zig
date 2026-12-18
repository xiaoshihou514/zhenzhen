//! 维护工具：`zzdev <子命令> [参数…]`。原先的 Python 脚本都迁到这里（示例曲库、地图预处理、
//! 三维风格样张、配音工作进程自检、同音字表等）。与 zz 不同，这里是普通的命令行参数，不走 JSON 请求；
//! 过程写标准错误，结果按各子命令的约定写文件或标准输出。退出码：0 成功，1 失败，2 用法错误。
//!
//! 加子命令：在 src/dev/ 下写一个文件，导出 `pub fn run(ctx: *Ctx) !u8`，再在下面的表里加一行，
//! 并在文件末尾的 test 块里引用它（让 zig build test 跑到它的单元测试）。可以直接引用 src/ 下 zz 的模块
//! （wav.zig、sys.zig、utf8.zig、common.zig 等）。

const std = @import("std");
pub const Ctx = @import("dev/ctx.zig").Ctx;

const Sub = struct {
    name: []const u8,
    run: *const fn (*Ctx) anyerror!u8,
    help: []const u8,
};

/// 每个子命令一行，按名字排，例如：
/// .{ .name = "make-music", .run = @import("dev/music.zig").run, .help = "合成示例曲库" },
const subs = [_]Sub{
    .{ .name = "diorama-samples", .run = @import("dev/diorama.zig").run, .help = "生成纸模沙盘风格的样张（docs/三维风格/ 的 SVG 与 index.html）" },
    .{ .name = "e2e-check", .run = @import("dev/e2e.zig").run, .help = "核对端到端测试的结果（scripts/e2e.sh 用）" },
    .{ .name = "homophones", .run = @import("dev/homophones.zig").run, .help = "生成同音字表 native/ming/homophones.json（拼音标注 → 读音唯一的常用字）" },
    .{ .name = "json", .run = @import("dev/json.zig").run, .help = "拼、比、查 JSON（给 shell 脚本用）" },
    .{ .name = "map-preview", .run = @import("dev/map/preview.zig").run, .help = "地图视野的预览图，并独立核对核对点" },
    .{ .name = "map-views", .run = @import("dev/map/views.zig").run, .help = "生成地图视野 data/map/views/<视野>.json（Natural Earth 中国视角数据）" },
    .{ .name = "map-places", .run = @import("dev/map/places.zig").run, .help = "生成地名库 data/places.json（Natural Earth 居民点与人工核对的中文名）" },
    .{ .name = "make-music", .run = @import("dev/music.zig").run, .help = "合成示例曲库（片头曲、转场音效、铺底、片尾曲）" },
    .{ .name = "speech-selftest", .run = @import("dev/selftest.zig").run, .help = "配音工作进程与 Ming 服务的自检、测速与语速标定" },
};

fn usage() void {
    std.debug.print("用法：zzdev <子命令> [参数…]（zzdev <子命令> --help 看各自的参数）\n\n子命令：\n", .{});
    for (subs) |s| std.debug.print("  {s: <16}{s}\n", .{ s.name, s.help });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or std.mem.eql(u8, args[1], "help") or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        usage();
        std.process.exit(if (args.len < 2) 2 else 0);
    }
    const sub = for (subs) |s| {
        if (std.mem.eql(u8, s.name, args[1])) break s;
    } else {
        std.debug.print("不认识的子命令：{s}\n\n", .{args[1]});
        usage();
        std.process.exit(2);
    };
    var ctx: Ctx = .{ .arena = arena, .io = init.io, .environ = init.environ_map, .args = args[2..] };
    const code = sub.run(&ctx) catch |e| {
        std.debug.print("{s} 出错：{s}\n", .{ sub.name, @errorName(e) });
        std.process.exit(1);
    };
    std.process.exit(code);
}

test {
    _ = @import("dev/ctx.zig");
    // 各子命令的文件在这里各引用一次：_ = @import("dev/music.zig");
    _ = @import("dev/map/places.zig");
    _ = @import("dev/map/views.zig");
    _ = @import("dev/map/preview.zig");
    _ = @import("dev/e2e.zig");
    _ = @import("dev/json.zig");
    _ = @import("dev/music.zig");
    _ = @import("dev/homophones.zig");
    _ = @import("dev/selftest.zig");
    _ = @import("dev/diorama.zig");
}
