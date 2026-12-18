//! 给每个视野出一张预览 PNG，并用一份独立实现的换算（只读 JSON 里的参数）核对核对点（原先的 preview.py）。
//!
//!   zzdev map-preview 视野目录 输出目录      要 typst 与字体目录（环境变量 ZZ_FONTS，默认 $ZZ_HOME/fonts；
//!                                           typst 的路径取环境变量 TYPST，默认 typst）

const std = @import("std");
const Ctx = @import("../ctx.zig").Ctx;
const sys = @import("../../sys.zig");
const compat = @import("compat.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Pin = struct { label: []const u8, lon: f64, lat: f64 };
const Demo = struct { suffix: []const u8, highlight: []const []const u8, pins: []const Pin };
const ViewDemos = struct { slug: []const u8, demos: []const Demo };

/// 演示：着色与标注。地点坐标只在预览里写死；正式出片时由 zz 查地名库。
const DEMOS = [_]ViewDemos{
    .{ .slug = "zhongguo", .demos = &.{
        .{ .suffix = "", .highlight = &.{"中国"}, .pins = &.{ .{ .label = "北京", .lon = 116.4074, .lat = 39.9042 }, .{ .label = "台北", .lon = 121.5654, .lat = 25.0330 } } },
        .{ .suffix = "-yinba", .highlight = &.{ "印度", "巴基斯坦" }, .pins = &.{ .{ .label = "新德里", .lon = 77.2090, .lat = 28.6139 }, .{ .label = "伊斯兰堡", .lon = 73.0479, .lat = 33.6844 } } },
    } },
    .{ .slug = "dongya", .demos = &.{
        .{ .suffix = "", .highlight = &.{"日本"}, .pins = &.{ .{ .label = "东京", .lon = 139.6917, .lat = 35.6895 }, .{ .label = "北京", .lon = 116.4074, .lat = 39.9042 } } },
        .{ .suffix = "-zhongguo", .highlight = &.{"中国"}, .pins = &.{ .{ .label = "台北", .lon = 121.5654, .lat = 25.0330 }, .{ .label = "香港", .lon = 114.1694, .lat = 22.3193 } } },
    } },
    .{ .slug = "riben", .demos = &.{.{ .suffix = "", .highlight = &.{"日本"}, .pins = &.{ .{ .label = "东京", .lon = 139.6917, .lat = 35.6895 }, .{ .label = "大阪", .lon = 135.5023, .lat = 34.6937 } } }} },
    .{ .slug = "chaoxian-bandao", .demos = &.{.{ .suffix = "", .highlight = &.{"韩国"}, .pins = &.{ .{ .label = "首尔", .lon = 126.9780, .lat = 37.5665 }, .{ .label = "平壤", .lon = 125.7625, .lat = 39.0392 } } }} },
    .{ .slug = "dongnanya", .demos = &.{.{ .suffix = "", .highlight = &.{"菲律宾"}, .pins = &.{ .{ .label = "马尼拉", .lon = 120.9842, .lat = 14.5995 }, .{ .label = "河内", .lon = 105.8342, .lat = 21.0278 } } }} },
    .{ .slug = "yatai", .demos = &.{.{ .suffix = "", .highlight = &.{ "澳大利亚", "中国" }, .pins = &.{ .{ .label = "悉尼", .lon = 151.2093, .lat = -33.8688 }, .{ .label = "北京", .lon = 116.4074, .lat = 39.9042 } } }} },
    .{ .slug = "shijie", .demos = &.{.{ .suffix = "", .highlight = &.{"美国"}, .pins = &.{ .{ .label = "华盛顿", .lon = -77.0369, .lat = 38.9072 }, .{ .label = "北京", .lon = 116.4074, .lat = 39.9042 } } }} },
    .{ .slug = "zhongya", .demos = &.{
        .{ .suffix = "", .highlight = &.{ "哈萨克斯坦", "乌兹别克斯坦", "吉尔吉斯斯坦", "塔吉克斯坦", "土库曼斯坦" }, .pins = &.{ .{ .label = "阿斯塔纳", .lon = 71.4704, .lat = 51.1605 }, .{ .label = "塔什干", .lon = 69.2401, .lat = 41.2995 }, .{ .label = "阿什哈巴德", .lon = 58.3261, .lat = 37.9601 } } },
        .{ .suffix = "-zhongguo", .highlight = &.{"中国"}, .pins = &.{ .{ .label = "乌鲁木齐", .lon = 87.6168, .lat = 43.8256 }, .{ .label = "喀什", .lon = 75.9898, .lat = 39.4677 } } },
    } },
};

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .float => |x| x,
        .integer => |x| @floatFromInt(x),
        else => 0,
    };
}

/// 只用 JSON 里的参数换算，与说明第 4 节的公式一致（与 proj.zig 分开写，互相核对）。
fn project(p: std.json.ObjectMap, lon: f64, lat: f64) [2]f64 {
    const lon0 = num(p.get("lon0").?);
    const d = lon - lon0 + 180.0;
    const dlon = d - 360.0 * @floor(d / 360.0) - 180.0;
    const lam = dlon * std.math.pi / 180.0;
    const phi = lat * std.math.pi / 180.0;
    var X: f64 = undefined;
    var Y: f64 = undefined;
    if (std.mem.eql(u8, p.get("kind").?.string, "lcc")) {
        const n = num(p.get("n").?);
        const rho = num(p.get("F").?) / std.math.pow(f64, @tan(std.math.pi / 4.0 + phi / 2.0), n);
        X = rho * @sin(n * lam);
        Y = num(p.get("rho0").?) - rho * @cos(n * lam);
    } else {
        const A1 = 1.340264;
        const A2 = -0.081106;
        const A3 = 0.000893;
        const A4 = 0.003796;
        const th = std.math.asin(@sqrt(3.0) / 2.0 * @sin(phi));
        X = 2 * @sqrt(3.0) * lam * @cos(th) / (3 * (9 * A4 * std.math.pow(f64, th, 8) + 7 * A3 * std.math.pow(f64, th, 6) + 3 * A2 * th * th + A1));
        Y = A4 * std.math.pow(f64, th, 9) + A3 * std.math.pow(f64, th, 7) + A2 * th * th * th + A1 * th;
    }
    return .{ num(p.get("x0").?) + num(p.get("k").?) * X, num(p.get("y0").?) - num(p.get("k").?) * Y };
}

fn check(name: []const u8, p: std.json.ObjectMap, pts: []const std.json.Value) !f64 {
    var worst: f64 = 0;
    for (pts) |t| {
        const o = t.object;
        const q = project(p, num(o.get("lon").?), num(o.get("lat").?));
        worst = @max(worst, @max(@abs(q[0] - num(o.get("x").?)), @abs(q[1] - num(o.get("y").?))));
    }
    if (!(worst < 1e-3)) {
        std.debug.print("{s}：核对点对不上（最大偏差 {e} 像素）\n", .{ name, worst });
        return error.TestPointMismatch;
    }
    return worst;
}

pub fn run(ctx: *Ctx) !u8 {
    const a = ctx.arena;
    if (ctx.args.len != 2) {
        std.debug.print("用法：zzdev map-preview 视野目录 输出目录\n", .{});
        return 2;
    }
    const views = ctx.args[0];
    const out = ctx.args[1];
    try sys.mkdirp(ctx.io, out);
    const root = ctx.env("ZZ_ROOT") orelse ".";
    const zz_home = ctx.env("ZZ_HOME") orelse ".";
    const fonts = ctx.env("ZZ_FONTS") orelse try std.fs.path.join(a, &.{ zz_home, "fonts" });
    const typst = ctx.env("TYPST") orelse "typst";
    var cwd_buf: [4096]u8 = undefined;
    const cwd = try a.dupe(u8, std.mem.sliceTo(std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd, 0));
    const abs = struct {
        fn f(al: Allocator, base: []const u8, p: []const u8) ![]const u8 {
            return if (std.fs.path.isAbsolute(p)) p else std.fs.path.join(al, &.{ base, p });
        }
    }.f;
    const tpl = try abs(a, cwd, try std.fs.path.join(a, &.{ root, "data/map/preview.typ" }));

    var names: std.ArrayList([]const u8) = .empty;
    {
        var dir = try Io.Dir.cwd().openDir(ctx.io, views, .{ .iterate = true });
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (try it.next(ctx.io)) |e| {
            if (std.mem.endsWith(u8, e.name, ".json")) try names.append(a, try a.dupe(u8, e.name));
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    for (names.items) |fname| {
        const path = try abs(a, cwd, try std.fs.path.join(a, &.{ views, fname }));
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try sys.readFile(ctx.io, a, path, 64 << 20), .{});
        const vo = v.object;
        const name = vo.get("name").?.string;
        const pj = vo.get("projection").?.object;
        const w = try check(name, pj, vo.get("test_points").?.array.items);
        if (vo.get("inset")) |ins| {
            _ = try check(try std.fmt.allocPrint(a, "{s}附图", .{name}), ins.object.get("projection").?.object, ins.object.get("test_points").?.array.items);
        }
        std.debug.print("{s}：核对点核对通过（最大偏差 {e:.2} 像素）\n", .{ name, w });
        const stem = fname[0 .. fname.len - 5];
        for (DEMOS) |vd| {
            if (!std.mem.eql(u8, vd.slug, stem)) continue;
            for (vd.demos) |d| {
                var buf: std.Io.Writer.Allocating = .init(a);
                const jw = &buf.writer;
                try jw.writeAll("{\"highlight\": [");
                for (d.highlight, 0..) |h, i| {
                    if (i > 0) try jw.writeAll(", ");
                    try compat.jsonString(jw, h);
                }
                try jw.writeAll("], \"pins\": [");
                for (d.pins, 0..) |pin, i| {
                    if (i > 0) try jw.writeAll(", ");
                    const q = project(pj, pin.lon, pin.lat);
                    try jw.writeAll("{\"x\": ");
                    try compat.jsonFloat(a, jw, try compat.round(a, q[0], 1));
                    try jw.writeAll(", \"y\": ");
                    try compat.jsonFloat(a, jw, try compat.round(a, q[1], 1));
                    try jw.writeAll(", \"label\": ");
                    try compat.jsonString(jw, pin.label);
                    try jw.writeByte('}');
                }
                try jw.writeAll("]}");
                const dpath = try abs(a, cwd, try std.fmt.allocPrint(a, "{s}/{s}{s}.demo.json", .{ out, stem, d.suffix }));
                try sys.writeAtomic(ctx.io, a, dpath, buf.written());
                const png = try std.fmt.allocPrint(a, "{s}/{s}{s}.png", .{ out, stem, d.suffix });
                const argv = [_][]const u8{ typst, "compile", "--root", "/", "--font-path", fonts, "--ignore-system-fonts", "--ppi", "72", "--input", try std.fmt.allocPrint(a, "view={s}", .{path}), "--input", try std.fmt.allocPrint(a, "demo={s}", .{dpath}), tpl, png };
                const r = sys.run(a, ctx.io, &argv, .{ .timeout_s = 600 });
                if (!r.ok) {
                    std.debug.print("typst 失败：{s}{s}：{s}\n", .{ stem, d.suffix, r.describe(a) });
                    return 1;
                }
                std.debug.print("  → {s}{s}.png\n", .{ stem, d.suffix });
            }
        }
    }
    return 0;
}
