//! 命令行入口：`zz <命令> [--in 文件] [--out 文件] [--pretty]`。
//! 请求是一个 JSON 对象（标准输入或 --in），结果也是一个 JSON 对象（标准输出或 --out）；日志写标准错误。
//! 成功时退出码 0；`ok` 为假时 1；用法错误 2。

const std = @import("std");
const json = std.json;
const common = @import("common.zig");
const config = @import("config.zig");
const sys = @import("sys.zig");
const app_mod = @import("app.zig");
const commands = @import("commands.zig");
const render = @import("render.zig");
const images = @import("images.zig");
const sheet = @import("sheet.zig");
const mapreview = @import("mapreview.zig");
const App = app_mod.App;
const Reply = app_mod.Reply;
const Io = std.Io;

const Command = struct {
    name: []const u8,
    run: *const fn (*App) anyerror!Reply,
    help: []const u8,
};

const command_list = [_]Command{
    .{ .name = "catalog", .run = commands.catalogCmd, .help = "模板目录（json 或 markdown）" },
    .{ .name = "schema", .run = commands.schemaCmd, .help = "给智能体的工具：中文说明与参数模式" },
    .{ .name = "validate", .run = commands.validateCmd, .help = "校验分镜" },
    .{ .name = "check-speech", .run = commands.checkSpeechCmd, .help = "播音稿检查与秒数估计" },
    .{ .name = "reading", .run = commands.readingCmd, .help = "显示文字 → 配音文字" },
    .{ .name = "numbers", .run = commands.numbersCmd, .help = "文中数字换算（调试用）" },
    .{ .name = "locate", .run = commands.locateCmd, .help = "查地名库" },
    .{ .name = "map-review", .run = mapreview.mapReviewCmd, .help = "地图比对材料：每个视野一张图与比对清单（人确认用）" },
    .{ .name = "find-images", .run = images.findImagesCmd, .help = "从网页里找图" },
    .{ .name = "make-chart", .run = commands.makeChartCmd, .help = "做图表并核对出处" },
    .{ .name = "evidence", .run = commands.evidenceCmd, .help = "出处检查" },
    .{ .name = "preview", .run = render.previewCmd, .help = "预览一个画面" },
    .{ .name = "speak", .run = render.speakCmd, .help = "合成一句配音" },
    .{ .name = "health", .run = render.healthCmd, .help = "配音健康检查" },
    .{ .name = "import-speech", .run = render.importSpeechCmd, .help = "收下调用方合成的配音（external 后端）" },
    .{ .name = "render", .run = render.renderCmd, .help = "出片" },
    .{ .name = "check", .run = render.checkCmd, .help = "成片检查" },
    .{ .name = "sheet", .run = sheet.sheetCmd, .help = "联络表：每个画面每一步一张缩略图" },
};

fn usage() void {
    std.debug.print("用法：zz <命令> [--in 请求.json] [--out 结果.json] [--pretty]\n请求从标准输入读（JSON 对象），结果写到标准输出。\n\n命令：\n", .{});
    for (command_list) |c| std.debug.print("  {s: <14}{s}\n", .{ c.name, c.help });
    std.debug.print("\n详见 docs/设计.md 第 3 节。\n", .{});
}

fn readAll(io: Io, arena: std.mem.Allocator, in_path: ?[]const u8) ![]u8 {
    if (in_path) |p| return sys.readFile(io, arena, p, 256 << 20);
    var buf: [1 << 16]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    return r.interface.allocRemaining(arena, .limited(256 << 20));
}

fn emit(io: Io, arena: std.mem.Allocator, out_path: ?[]const u8, body: []const u8, pretty: bool) void {
    var text = body;
    if (pretty) {
        if (common.parse(arena, body)) |v| {
            text = common.stringifyPretty(arena, v) catch body;
        } else |_| {}
    }
    if (out_path) |p| {
        sys.writeAtomic(io, arena, p, text) catch |e| std.debug.print("写不了结果文件 {s}：{s}\n", .{ p, @errorName(e) });
        return;
    }
    var buf: [1 << 16]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    w.interface.writeAll(text) catch {};
    w.interface.writeAll("\n") catch {};
    w.interface.flush() catch {};
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or std.mem.eql(u8, args[1], "help") or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        usage();
        std.process.exit(if (args.len < 2) 2 else 0);
    }
    const name = args[1];
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var pretty = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--in") and i + 1 < args.len) {
            i += 1;
            in_path = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, a, "--pretty")) {
            pretty = true;
        } else {
            std.debug.print("不认识的参数：{s}\n", .{a});
            usage();
            std.process.exit(2);
        }
    }
    const cmd = for (command_list) |c| {
        if (std.mem.eql(u8, c.name, name)) break c;
    } else {
        std.debug.print("不认识的命令：{s}\n\n", .{name});
        usage();
        std.process.exit(2);
    };

    var problems = common.Problems.init(arena);
    const bytes = readAll(io, arena, in_path) catch |e| {
        problems.add("读不了请求：{s}", .{@errorName(e)});
        emit(io, arena, out_path, common.stringify(arena, .{ .ok = false, .problems = problems.slice() }) catch "{\"ok\":false}", pretty);
        std.process.exit(2);
    };
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    const value: json.Value = if (trimmed.len == 0) .{ .object = .empty } else common.parse(arena, trimmed) catch |e| {
        problems.add("请求不是合法的 JSON：{s}", .{@errorName(e)});
        emit(io, arena, out_path, common.stringify(arena, .{ .ok = false, .problems = problems.slice() }) catch "{\"ok\":false}", pretty);
        std.process.exit(2);
    };
    const req = common.getObject(value) orelse {
        problems.add("请求应当是 JSON 对象，实际是{s}", .{common.typeName(value)});
        emit(io, arena, out_path, common.stringify(arena, .{ .ok = false, .problems = problems.slice() }) catch "{\"ok\":false}", pretty);
        std.process.exit(2);
    };

    const env = try config.detectEnv(arena, io, init.environ_map);
    const cfg = config.load(arena, io, env, init.environ_map, common.field(req, "config"), &problems) catch {
        emit(io, arena, out_path, try common.stringify(arena, .{ .ok = false, .problems = problems.slice() }), pretty);
        std.process.exit(1);
    };
    var app: App = .{
        .arena = arena,
        .io = io,
        .environ = init.environ_map,
        .env = env,
        .cfg = cfg,
        .req = req,
        .in_path = in_path,
        .problems = problems,
    };
    const reply = cmd.run(&app) catch |e| blk: {
        if (e != error.Failed) app.problems.add("{s} 出错：{s}", .{ name, @errorName(e) });
        if (app.problems.ok()) app.problems.add("{s} 失败（没有说明）", .{name});
        break :blk Reply{ .ok = false, .body = try common.stringify(arena, .{ .ok = false, .problems = app.problems.slice() }) };
    };
    emit(io, arena, out_path, reply.body, pretty);
    std.process.exit(if (reply.ok) 0 else 1);
}

test {
    _ = @import("utf8.zig");
    _ = @import("common.zig");
    _ = @import("catalog.zig");
    _ = @import("config.zig");
    _ = @import("storyboard.zig");
    _ = @import("timeline.zig");
    _ = @import("subtitle.zig");
    _ = @import("sys.zig");
    _ = @import("wav.zig");
    _ = @import("speech.zig");
    _ = @import("numbers.zig");
    _ = @import("evidence.zig");
    _ = @import("reading.zig");
    _ = @import("mapview.zig");
    _ = @import("mapreview.zig");
    _ = @import("frames.zig");
    _ = @import("compose.zig");
    _ = @import("shots.zig");
    _ = @import("follow.zig");
    _ = @import("encode.zig");
    _ = @import("audio.zig");
    _ = @import("check.zig");
    _ = @import("images.zig");
    _ = @import("tools.zig");
    _ = @import("commands.zig");
    _ = @import("render.zig");
    _ = @import("app.zig");
    _ = @import("lint.zig");
    _ = @import("metrics.zig");
    _ = @import("sheet.zig");
}
