//! 配音工作进程的自检：按 docs/设计.md 第 4.2 节的协议走一遍，也用来测速与标定语速（J4）。
//! 原先是两个 Python 脚本：worker/selftest.py（Kokoro 工作进程）与 worker/ming/selftest.py（Ming 配音服务）。
//! 这里合成一个子命令，两种模式的参数、输出与各自的原版相同：
//!
//!   zzdev speech-selftest [--device cpu|cuda] [--host 主机 [--gpu auto|N]] [--worker 脚本] [--tts-home 目录]
//!       [--max-minutes 30] [--memory-fraction 0.5] [--voices zf_001,zm_010,zm_033] [--calibrate 句子.json]
//!       [--speed 1.0] [--out 目录] [--skip-basic] [--end quit|close|kill] [--ready-timeout 600] [--timeout 120]
//!       [-- 命令 参数…]
//!     在本机启动 worker/run.sh 自检（默认用处理器）。--host 经 ssh 在实验室 GPU 上启动，启动命令与
//!     examples/speech-ssh.sh 相同；--calibrate 标定各音色语速（字/秒，按 zz 的 utf8.spokenLen 计字）并测实时倍数，
//!     可用 --out 存下音频；--end close|kill 合成中途关标准输入或杀掉 ssh，检查工作进程随之退出（S6）；
//!     -- 后面用给定的命令启动工作进程。
//!
//!   zzdev speech-selftest --ming [--lines 句子.json] [--repeat N] [--voice 灵心恬_中性] [--seed 1234]
//!       [--out 目录] [--timeout 900] [--info] -- 命令 参数…
//!     Ming 配音服务，或任何讲同一协议、就绪行带 window 的进程：等就绪行，按 window 同时发请求，收齐后检查
//!     音频（WAV、采样率、时长）与拼音标注的替换（回复的 said、substitutions）。--out 存下每句的 WAV 与回复。
//!
//! 结果：标准输出一个 JSON 对象（passed、ready_seconds、checks……）；过程写标准错误。
//! 退出码：0 全部通过，1 有检查没通过，2 用法错误。

const std = @import("std");
const json = std.json;
const common = @import("../common.zig");
const config = @import("../config.zig");
const sys = @import("../sys.zig");
const utf8 = @import("../utf8.zig");
const wav = @import("../wav.zig");
const Ctx = @import("ctx.zig").Ctx;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// 角色音色（docs/配音选型.md 第 5 节）：anchor、narrator、quote
const role_voices = "zf_001,zm_010,zm_033";

const t_plain = "这家银行的行长表示，重新调整利率还需要长时间的观察。";
const t_pinyin = "这家银行的行长表示，重新调整利率还需要[长](chang2)时间的观察。";
const t_latin = "据NHK报道，国际货币基金组织（IMF）将今年全球经济增长预期上调至百分之三点一。";
const t_short = "日本政府十五日公布医疗费分担方案。";

/// Ming 的内置测试句：第一句每处多音字都带拼音标注，用来检查换成了同音字。
const ming_tests = [_]struct { id: []const u8, text: []const u8 }{
    .{ .id = "t1", .text = "这家银[行](hang2)的[行](hang2)长表示，[重](chong2)新[调](tiao2)整利率还需要[长](chang2)时间的观察。" },
    .{ .id = "t2", .text = "今天的新闻就到这里。" },
    .{ .id = "t3", .text = "据报道，两国外长在会谈中同意继续推进经贸合作，并就地区安全问题交换了意见。" },
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    // 单元测试里不写（测试的标准错误有输出会被当成出错）。
    if (@import("builtin").is_test) return;
    std.debug.print("[自检] " ++ fmt ++ "\n", args);
}

/// 写到标准输出（一行）。
fn emit(io: Io, text: []const u8) void {
    var buf: [1 << 16]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    w.interface.writeAll(text) catch {};
    w.interface.writeAll("\n") catch {};
    w.interface.flush() catch {};
}

fn cat(a: Allocator, parts: []const []const u8) []const u8 {
    return std.mem.concat(a, u8, parts) catch "";
}

// ───────────────────────────── 文字与数字 ─────────────────────────────

/// 浮点数四舍五入到 n 位小数（Python 的 round 用在时长、倍数上）。
fn roundTo(comptime digits: u8, x: f64) f64 {
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d:." ++ std.fmt.comptimePrint("{d}", .{digits}) ++ "}", .{x}) catch return x;
    return std.fmt.parseFloat(f64, text) catch x;
}

/// 浮点数写成 Python 的样子：整数值的数带“.0”。
fn floatText(a: Allocator, x: f64) []const u8 {
    const s = std.fmt.allocPrint(a, "{d}", .{x}) catch return "0";
    if (std.mem.indexOfAny(u8, s, ".e") == null) return cat(a, &.{ s, ".0" });
    return s;
}

/// Python 的 str()：没有值时是 None，真值是大写的 True、False。
fn valueText(a: Allocator, v: ?json.Value) []const u8 {
    return switch (v orelse return "None") {
        .null => "None",
        .bool => |b| if (b) "True" else "False",
        .integer => |i| std.fmt.allocPrint(a, "{d}", .{i}) catch "",
        .float => |f| floatText(a, f),
        .number_string, .string => |s| s,
        .array, .object => "",
    };
}

/// 回复里的说明（error）：没有或不是字符串时是空串。
fn errorText(r: json.ObjectMap) []const u8 {
    const v = r.get("error") orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// 最多留前 n 个字。
fn cut(s: []const u8, n: usize) []const u8 {
    var it = utf8.iter(s);
    var count: usize = 0;
    while (it.next()) |c| {
        count += 1;
        if (count == n) return s[0..c.end];
    }
    return s;
}

/// shlex.quote：没有特殊字符就原样，否则用单引号包起来。
fn shellQuote(a: Allocator, s: []const u8) []const u8 {
    var safe = s.len > 0;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '@' or c == '%' or c == '+' or c == '=' or c == ':' or c == ',' or c == '.' or c == '/' or c == '-')) safe = false;
    }
    if (safe) return s;
    var out: std.ArrayList(u8) = .empty;
    out.append(a, '\'') catch return s;
    for (s) |c| {
        if (c == '\'') out.appendSlice(a, "'\\''") catch return s else out.append(a, c) catch return s;
    }
    out.append(a, '\'') catch return s;
    return out.items;
}

fn put(a: Allocator, o: *json.ObjectMap, key: []const u8, v: json.Value) !void {
    try o.put(a, key, v);
}

// ───────────────────────────── 照 Python 的写法输出 JSON ─────────────────────────────

/// 与 json.dumps(…, ensure_ascii=False) 相同：indent 为 0 是紧凑写法（逗号后面有一个空格），
/// 大于 0 时每项一行、每层缩进这么多格（Kokoro 的结果用 1，存下的回复用 1）。
const Jw = struct {
    a: Allocator,
    w: *std.Io.Writer,
    indent: usize,
    depth: usize = 0,
    /// 这一层的容器里还没有写过东西。
    fresh: [32]bool = .{true} ** 32,
    /// 刚写完对象的键，接下来的值前面不用分隔。
    after_key: bool = false,

    fn newlineIndent(self: *Jw) !void {
        try self.w.writeByte('\n');
        try self.w.splatByteAll(' ', self.depth * self.indent);
    }

    /// 写下一项之前的分隔。紧凑写法：第一项前面没有东西，后面是逗号加一个空格；
    /// 缩进的写法：每项前面都换行并缩进（第一项也是），前面有东西时先写逗号。
    fn sep(self: *Jw) !void {
        if (self.after_key) {
            self.after_key = false;
            return;
        }
        if (self.depth == 0) return;
        const first = self.fresh[self.depth];
        self.fresh[self.depth] = false;
        if (!first) try self.w.writeAll(",");
        if (self.indent > 0) {
            try self.newlineIndent();
        } else if (!first) {
            try self.w.writeAll(" ");
        }
    }

    fn key(self: *Jw, name: []const u8) !void {
        try self.sep();
        try json.Stringify.encodeJsonString(name, .{}, self.w);
        try self.w.writeAll(": ");
        self.after_key = true;
    }
    fn str(self: *Jw, s: []const u8) !void {
        try self.sep();
        try json.Stringify.encodeJsonString(s, .{}, self.w);
    }
    fn num(self: *Jw, x: f64) !void {
        try self.sep();
        try self.w.writeAll(floatText(self.a, x));
    }
    fn int(self: *Jw, x: i64) !void {
        try self.sep();
        try self.w.print("{d}", .{x});
    }
    fn boolean(self: *Jw, b: bool) !void {
        try self.sep();
        try self.w.writeAll(if (b) "true" else "false");
    }
    fn nil(self: *Jw) !void {
        try self.sep();
        try self.w.writeAll("null");
    }
    fn openObject(self: *Jw) !void {
        try self.sep();
        try self.w.writeAll("{");
        self.depth += 1;
        self.fresh[self.depth] = true;
    }
    fn closeObject(self: *Jw) !void {
        const had_items = !self.fresh[self.depth];
        self.depth -= 1;
        if (had_items and self.indent > 0) try self.newlineIndent();
        try self.w.writeAll("}");
    }
    fn openArray(self: *Jw) !void {
        try self.sep();
        try self.w.writeAll("[");
        self.depth += 1;
        self.fresh[self.depth] = true;
    }
    fn closeArray(self: *Jw) !void {
        const had_items = !self.fresh[self.depth];
        self.depth -= 1;
        if (had_items and self.indent > 0) try self.newlineIndent();
        try self.w.writeAll("]");
    }
    fn val(self: *Jw, v: json.Value) anyerror!void {
        switch (v) {
            .null => try self.nil(),
            .bool => |b| try self.boolean(b),
            .integer => |i| try self.int(i),
            .float => |f| try self.num(f),
            .number_string => |s| {
                try self.sep();
                try self.w.writeAll(s);
            },
            .string => |s| try self.str(s),
            .array => |arr| {
                try self.openArray();
                for (arr.items) |item| try self.val(item);
                try self.closeArray();
            },
            .object => |o| {
                try self.openObject();
                var it = o.iterator();
                while (it.next()) |kv| {
                    try self.key(kv.key_ptr.*);
                    try self.val(kv.value_ptr.*);
                }
                try self.closeObject();
            },
        }
    }
};

// ───────────────────────────── 检查结果 ─────────────────────────────

const Check = struct { name: []const u8, passed: bool, detail: []const u8 };

const Report = struct {
    a: Allocator,
    checks: std.ArrayList(Check) = .empty,
    /// 没通过时日志里的说法：Kokoro 是“失败”，Ming 是“没通过”。
    fail_word: []const u8 = "失败",

    fn check(rep: *Report, name: []const u8, ok: bool, detail: []const u8) bool {
        rep.checks.append(rep.a, .{ .name = name, .passed = ok, .detail = detail }) catch {};
        if (detail.len > 0) {
            log("{s}：{s}（{s}）", .{ if (ok) "通过" else rep.fail_word, name, detail });
        } else {
            log("{s}：{s}", .{ if (ok) "通过" else rep.fail_word, name });
        }
        return ok;
    }

    fn passed(rep: *const Report) bool {
        for (rep.checks.items) |c| if (!c.passed) return false;
        return true;
    }

    fn failedNames(rep: *const Report, a: Allocator) []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (rep.checks.items) |c| {
            if (!c.passed) names.append(a, c.name) catch {};
        }
        var out: std.ArrayList([]const u8) = .empty;
        for (names.items) |n| out.append(a, n) catch {};
        return std.mem.join(a, "；", out.items) catch "";
    }
};

// ───────────────────────────── 工作进程 ─────────────────────────────

/// 启动起来的工作进程（或经 ssh 起的）：按行收发 JSON。
const Worker = struct {
    a: Allocator,
    io: Io,
    child: std.process.Child,
    t0: f64,
    buf: std.ArrayList(u8) = .empty,
    eof: bool = false,
    /// 进程的退出码：没退出时是 null；被信号结束的是负的信号号。
    code: ?i64 = null,
    /// 最近一次出错的说明（检查结果里用）。
    err: []const u8 = "",

    fn fail(w: *Worker, e: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
        w.err = std.fmt.allocPrint(w.a, fmt, args) catch "（内存不足，说明未能记录）";
        return e;
    }

    fn spawn(a: Allocator, io: Io, argv: []const []const u8, env: ?*const std.process.Environ.Map) !Worker {
        var quoted: std.ArrayList(u8) = .empty;
        for (argv, 0..) |arg, i| {
            if (i > 0) try quoted.append(a, ' ');
            try quoted.appendSlice(a, shellQuote(a, arg));
        }
        log("启动：{s}", .{quoted.items});
        const t0 = sys.now();
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = env,
        });
        return .{ .a = a, .io = io, .child = child, .t0 = t0 };
    }

    fn writeAll(w: *Worker, bytes: []const u8) !void {
        const fd = w.child.stdin.?.handle;
        var rem = bytes;
        while (rem.len > 0) {
            const n = std.c.write(fd, rem.ptr, rem.len);
            if (n <= 0) return w.fail(error.Closed, "OSError：写不进工作进程的标准输入（[Errno 32] Broken pipe）", .{});
            rem = rem[@intCast(n)..];
        }
    }

    fn sendRaw(w: *Worker, bytes: []const u8) !void {
        try w.writeAll(bytes);
        try w.writeAll("\n");
    }

    /// 发一个请求或控制消息（JSON 对象，一行）。
    fn sendObject(w: *Worker, o: json.ObjectMap) !void {
        const v: json.Value = .{ .object = o };
        try w.sendRaw(try common.stringify(w.a, v));
    }

    fn readLine(w: *Worker, timeout_s: f64) ![]const u8 {
        const fd = w.child.stdout.?.handle;
        const deadline = sys.now() + timeout_s;
        var scan_from: usize = 0;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, w.buf.items, scan_from, '\n')) |nl| {
                const line = try w.a.dupe(u8, w.buf.items[0..nl]);
                const rest = w.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, w.buf.items[0..rest], w.buf.items[nl + 1 ..]);
                w.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            scan_from = w.buf.items.len;
            if (w.eof) return w.fail(error.Closed, "EOFError：工作进程的输出已关闭（退出码 {s}）", .{exitText(w.a, w.code)});
            const left = deadline - sys.now();
            if (left <= 0) return w.fail(error.Timeout, "TimeoutError：{d} 秒内没有回复", .{timeout_s});
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, @intFromFloat(@min(left * 1000, 5000))) catch return w.fail(error.Closed, "OSError：读不了工作进程的输出", .{});
            if (n == 0) continue;
            try w.buf.ensureUnusedCapacity(w.a, 1 << 16);
            const got = std.posix.read(fd, w.buf.unusedCapacitySlice()) catch return w.fail(error.Closed, "OSError：读不了工作进程的输出", .{});
            if (got == 0) {
                w.eof = true;
                // 最后一行没有换行就结束了：也算一行（与 Python 按行读相同）。
                if (w.buf.items.len > 0) {
                    const line = try w.a.dupe(u8, w.buf.items);
                    w.buf.clearRetainingCapacity();
                    return line;
                }
                _ = w.poll();
                return w.fail(error.Closed, "EOFError：工作进程的输出已关闭（退出码 {s}）", .{exitText(w.a, w.code)});
            }
            w.buf.items.len += got;
        }
    }

    /// 读一行回复并解析成 JSON 对象；超时、对端关闭、不是 JSON 时报错并记下说明。
    fn recv(w: *Worker, timeout_s: f64) !json.ObjectMap {
        const line = try w.readLine(timeout_s);
        const v = common.parse(w.a, line) catch |e| {
            return w.fail(error.BadReply, "ValueError：回复不是 JSON：{s}（{s}）", .{ cut(line, 200), @errorName(e) });
        };
        return switch (v) {
            .object => |o| o,
            else => w.fail(error.BadReply, "ValueError：回复不是 JSON 对象：{s}", .{cut(line, 200)}),
        };
    }

    /// 收回已经退出的进程（不等）：退出码记在 code 里。还没退出时什么也不做。
    fn poll(w: *Worker) void {
        if (w.eof or w.code != null) {
            if (w.code == null) {
                const pid = w.child.id orelse return;
                var status: c_int = 0;
                const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                if (r != pid) return;
                w.code = exitCode(status);
                w.reaped();
            }
            return;
        }
    }

    /// 等进程退出，最多 timeout_s 秒；退出码（没退出时 null）。
    fn wait(w: *Worker, timeout_s: f64) ?i64 {
        const deadline = sys.now() + timeout_s;
        while (true) {
            if (w.code) |c| return c;
            const pid = w.child.id orelse return null;
            var status: c_int = 0;
            const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (r == pid) {
                w.code = exitCode(status);
                w.reaped();
                return w.code;
            }
            if (sys.now() >= deadline) return null;
            sys.sleepMs(100);
        }
    }

    fn reaped(w: *Worker) void {
        w.child.id = null;
        if (w.child.stdin) |f| {
            f.close(w.io);
            w.child.stdin = null;
        }
        if (w.child.stdout) |f| {
            f.close(w.io);
            w.child.stdout = null;
        }
    }

    fn closeStdin(w: *Worker) void {
        if (w.child.stdin) |f| {
            f.close(w.io);
            w.child.stdin = null;
        }
    }

    /// 还在运行就杀掉（SIGKILL，与 Python 的 kill 相同）并等它退出；然后关掉管道。
    fn kill(w: *Worker) void {
        if (w.child.id) |pid| {
            _ = std.c.kill(pid, .KILL);
            var status: c_int = 0;
            _ = std.c.waitpid(pid, &status, 0);
            w.reaped();
        }
        w.closeStdin();
        if (w.child.stdout) |f| {
            f.close(w.io);
            w.child.stdout = null;
        }
    }
};

fn exitCode(status: c_int) i64 {
    const st: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(st)) return std.c.W.EXITSTATUS(st);
    return -@as(i64, @intFromEnum(std.c.W.TERMSIG(st)));
}

fn exitText(a: Allocator, code: ?i64) []const u8 {
    const c = code orelse return "None";
    return std.fmt.allocPrint(a, "{d}", .{c}) catch "None";
}

// ───────────────────────────── 音频 ─────────────────────────────

const Decoded = struct { ch: u16, bits: u16, rate: u32, dur: f64, rms: f64 };

const DecodeError = error{ BadBase64, NotWav };

/// 解开回复里的音频：base64 的 WAV（16 位单声道）。顺便量出时长与均方根。
fn decodeWav(a: Allocator, b64: []const u8) DecodeError!Decoded {
    const dec = std.base64.standard.Decoder;
    const size = dec.calcSizeForSlice(b64) catch return error.BadBase64;
    const raw = a.alloc(u8, size) catch return error.BadBase64;
    dec.decode(raw, b64) catch return error.BadBase64;
    const info = wav.parse(raw) catch return error.NotWav;
    return .{ .ch = info.channels, .bits = info.bits, .rate = info.sample_rate, .dur = info.duration(), .rms = rmsLevel(info, raw) };
}

/// 整段 16 位采样的均方根，按满幅 1 计。
fn rmsLevel(info: wav.Info, raw: []const u8) f64 {
    if (info.bits != 16 or info.data_len == 0) return 0;
    const frames = raw[info.data_offset..][0..info.data_len];
    var sum: u64 = 0;
    var i: usize = 0;
    while (i + 1 < frames.len) : (i += 2) {
        const x: i16 = @bitCast(std.mem.readInt(u16, frames[i..][0..2], .little));
        sum += @as(u64, @intCast(@as(i64, x) * @as(i64, x)));
    }
    const n = frames.len / 2;
    return @sqrt(@as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n))) / 32768.0;
}

// ───────────────────────────── Kokoro 工作进程 ─────────────────────────────

const CalRow = struct {
    voice: []const u8,
    speed: f64,
    sentences: usize,
    chars: f64,
    audio_seconds: f64,
    chars_per_second: ?f64,
    per_sentence_sd: f64,
    rtf: ?f64,
};

const Summary = struct {
    argv: []const []const u8,
    got_ready: bool = false,
    ready_seconds: f64 = 0,
    ready: json.ObjectMap = .empty,
    calibration: ?[]const CalRow = null,
    memory_mb_set: bool = false,
    memory_mb: ?json.Value = null,
    has_rtf: bool = false,
    audio_seconds: f64 = 0,
    rtf: f64 = 0,
    rtf_wall: f64 = 0,
};

const Session = struct {
    a: Allocator,
    w: *Worker,
    rep: *Report,
    ready: json.ObjectMap,
    timeout: f64,
    n: usize = 0,
    audio_seconds: f64 = 0,
    synth_seconds: f64 = 0,
    wall_seconds: f64 = 0,

    /// 合成一句，等回复。成功的（ok 为真）把时长记进统计。
    fn synth(s: *Session, text: []const u8, voice: []const u8, speed: f64, seed: ?i64, chars: bool, rid: ?[]const u8) !json.ObjectMap {
        s.n += 1;
        const a = s.a;
        const id = rid orelse try std.fmt.allocPrint(a, "t{d}", .{s.n});
        var o: json.ObjectMap = .empty;
        try put(a, &o, "id", .{ .string = id });
        try put(a, &o, "op", .{ .string = "synth" });
        try put(a, &o, "text", .{ .string = text });
        try put(a, &o, "voice", .{ .string = voice });
        try put(a, &o, "speed", .{ .float = speed });
        if (seed) |sd| try put(a, &o, "seed", .{ .integer = sd });
        if (!chars) try put(a, &o, "chars", .{ .bool = false });
        const t = sys.now();
        try s.w.sendObject(o);
        const r = try s.w.recv(s.timeout);
        const got = r.get("id");
        const same = got != null and got.? == .string and eql(got.?.string, id);
        if (!same) return s.w.fail(error.BadReply, "ValueError：回复的编号 {s} 与请求 '{s}' 不符", .{ valueText(a, got), id });
        if (common.boolean(r, "ok") == true) {
            s.wall_seconds += sys.now() - t;
            s.audio_seconds += common.num(r, "duration") orelse 0;
            s.synth_seconds += common.num(r, "seconds") orelse 0;
        }
        return r;
    }

    /// 合成成功的回复里，音频的各项检查。返回是否全部通过。
    fn checkAudio(s: *Session, name: []const u8, text: []const u8, r: json.ObjectMap) !bool {
        const rep = s.rep;
        const a = s.a;
        const p = cat(a, &.{ name, "：" });
        if (!rep.check(cat(a, &.{ p, "合成成功" }), common.boolean(r, "ok") == true, errorText(r))) return false;
        const label = cat(a, &.{ p, "音频是 base64 的 WAV" });
        const b64 = common.str(r, "audio") orelse return rep.check(label, false, "回复里没有 audio");
        const d = decodeWav(a, b64) catch |e| {
            const why: []const u8 = switch (e) {
                error.BadBase64 => "audio 不是合法的 base64",
                error.NotWav => "不是 WAV，或者不是 16 位 PCM",
            };
            return rep.check(label, false, why);
        };
        const reply_rate: i64 = common.int(r, "sample_rate") orelse -1;
        const ready_rate: i64 = common.int(s.ready, "sample_rate") orelse -2;
        var ok = rep.check(cat(a, &.{ p, "16 位单声道，采样率与回复一致" }), d.ch == 1 and d.bits == 16 and reply_rate >= 0 and reply_rate == d.rate and ready_rate == d.rate, try std.fmt.allocPrint(a, "{d} 声道，{d} 位，{d} Hz", .{ d.ch, d.bits, d.rate }));
        const said_dur = common.num(r, "duration") orelse -1;
        ok = rep.check(cat(a, &.{ p, "时长与音频相符" }), @abs(d.dur - said_dur) <= 0.002 and d.dur > 0.5, try std.fmt.allocPrint(a, "回复 {s} 秒，实际 {d:.3} 秒", .{ valueText(a, r.get("duration")), d.dur })) and ok;
        ok = rep.check(cat(a, &.{ p, "不是静音" }), d.rms > 0.01, try std.fmt.allocPrint(a, "均方根 {d:.4}", .{d.rms})) and ok;
        const chars_label = cat(a, &.{ p, "逐字时间戳与非空白字符一一对应且递增" });
        if (common.array(r, "chars")) |cs| {
            var mono = true;
            var prev_start: f64 = 0;
            for (cs) |cv| {
                const co = common.getObject(cv) orelse {
                    mono = false;
                    continue;
                };
                const st = common.num(co, "start") orelse {
                    mono = false;
                    continue;
                };
                const en = common.num(co, "end") orelse {
                    mono = false;
                    continue;
                };
                if (!(0 <= st and st <= en and en <= d.dur + 0.05 and st >= prev_start)) mono = false;
                prev_start = st;
            }
            ok = rep.check(chars_label, cs.len == utf8.nonSpaceCount(text) and mono, try std.fmt.allocPrint(a, "{d} 个，应为 {d} 个", .{ cs.len, utf8.nonSpaceCount(text) })) and ok;
        } else {
            ok = rep.check(cat(a, &.{ p, "有逐字时间戳" }), false, "回复里没有 chars") and ok;
        }
        return ok;
    }
};

fn basicChecks(s: *Session, voices: []const []const u8) !void {
    const rep = s.rep;
    const a = s.a;
    const w = s.w;
    const v0 = voices[0];
    const r1 = try s.synth(t_plain, v0, 1.0, null, true, null);
    _ = try s.checkAudio("普通句", t_plain, r1);
    const r2 = try s.synth(t_plain, v0, 1.0, null, true, null);
    _ = rep.check("同一句、同一音色、同一种子重复合成，音频逐字节相同（S1）", common.boolean(r1, "ok") == true and common.boolean(r2, "ok") == true and sameAudio(a, r1, r2), "");
    const r3 = try s.synth(t_plain, v0, 1.0, 99, true, null);
    _ = rep.check("换种子也能合成", common.boolean(r3, "ok") == true, errorText(r3));
    const r4 = try s.synth(t_pinyin, v0, 1.0, null, true, null);
    _ = try s.checkAudio("拼音标注", t_pinyin, r4);
    _ = rep.check("拼音标注起作用（与不标注的读法不同）", common.boolean(r4, "ok") == true and !sameAudio(a, r4, r1), "");
    const r5 = try s.synth(t_latin, v0, 1.0, null, true, null);
    _ = try s.checkAudio("英文缩写", t_latin, r5);
    for (voices[1..]) |v| {
        const r = try s.synth(t_short, v, 1.0, null, true, null);
        _ = try s.checkAudio(cat(a, &.{ "音色 ", v }), t_short, r);
    }
    // 出错的请求：回 ok=false 与中文说明，进程不退出
    const bad = [_]struct { name: []const u8, text: []const u8, voice: []const u8, speed: ?f64 }{
        .{ .name = "不存在的音色", .text = t_short, .voice = "zz_000", .speed = null },
        .{ .name = "写错的拼音", .text = "[行](hangx)长", .voice = v0, .speed = null },
        .{ .name = "音节数与字数不符", .text = "[银行](yin2)", .voice = v0, .speed = null },
        .{ .name = "语速越界", .text = t_short, .voice = v0, .speed = 5 },
        .{ .name = "空文字", .text = "  ", .voice = v0, .speed = null },
    };
    for (bad) |b| {
        const rid = try std.fmt.allocPrint(a, "bad{d}", .{rep.checks.items.len});
        var o: json.ObjectMap = .empty;
        try put(a, &o, "id", .{ .string = rid });
        try put(a, &o, "op", .{ .string = "synth" });
        try put(a, &o, "text", .{ .string = b.text });
        try put(a, &o, "voice", .{ .string = b.voice });
        if (b.speed) |sp| try put(a, &o, "speed", .{ .float = sp });
        try w.sendObject(o);
        const r = try w.recv(s.timeout);
        const said = common.str(r, "error");
        _ = rep.check(cat(a, &.{ "出错请求（", b.name, "）回 ok=false 与说明" }), eql(common.str(r, "id") orelse "", rid) and common.boolean(r, "ok") == false and said != null and said.?.len > 0, errorText(r));
    }
    try w.sendRaw("{not json");
    var r = try w.recv(s.timeout);
    _ = rep.check("不是 JSON 的请求回 ok=false", common.boolean(r, "ok") == false, errorText(r));
    try w.sendRaw("{\"id\": \"x\", \"op\": \"dance\"}");
    r = try w.recv(s.timeout);
    _ = rep.check("不认识的请求类型回 ok=false", eql(common.str(r, "id") orelse "", "x") and common.boolean(r, "ok") == false, errorText(r));
}

/// 两个成功回复里的音频是否逐字节相同。
fn sameAudio(a: Allocator, x: json.ObjectMap, y: json.ObjectMap) bool {
    const p = common.str(x, "audio") orelse return false;
    const q = common.str(y, "audio") orelse return false;
    _ = a;
    return eql(p, q);
}

/// 标定各音色的语速：逐句合成（不要逐字时间戳），字数除以音频时长。
fn calibrate(s: *Session, items: []const []const u8, voices: []const []const u8, speeds: []const f64, out: ?[]const u8) ![]CalRow {
    const a = s.a;
    var rows: std.ArrayList(CalRow) = .empty;
    for (voices) |v| {
        for (speeds) |sp| {
            var chars: f64 = 0;
            var dur: f64 = 0;
            var synth: f64 = 0;
            var per: std.ArrayList(f64) = .empty;
            for (items, 0..) |text, i| {
                const rid = try std.fmt.allocPrint(a, "cal{d:0>2}-{s}-{d}", .{ i, v, sp });
                const r = try s.synth(text, v, sp, null, false, rid);
                if (common.boolean(r, "ok") != true) {
                    _ = s.rep.check(try std.fmt.allocPrint(a, "标定句 {d} 用 {s} 合成", .{ i, v }), false, errorText(r));
                    continue;
                }
                const n = utf8.spokenLen(text);
                const d = common.num(r, "duration") orelse 0;
                chars += n;
                dur += d;
                synth += common.num(r, "seconds") orelse 0;
                if (d > 0) try per.append(a, n / d);
                if (out) |dir| {
                    const b64 = common.str(r, "audio") orelse return error.BadReply;
                    const dec = std.base64.standard.Decoder;
                    const size = try dec.calcSizeForSlice(b64);
                    const raw = try a.alloc(u8, size);
                    try dec.decode(raw, b64);
                    const path = try std.fmt.allocPrint(a, "{s}/cal{d:0>2}-{s}-{d}.wav", .{ dir, i, v, sp });
                    try Io.Dir.cwd().writeFile(s.w.io, .{ .sub_path = path, .data = raw });
                }
            }
            var mean: f64 = 0;
            for (per.items) |x| mean += x;
            mean = if (per.items.len > 0) mean / @as(f64, @floatFromInt(per.items.len)) else 0;
            var var_sum: f64 = 0;
            for (per.items) |x| var_sum += (x - mean) * (x - mean);
            const sd = if (per.items.len > 0) @sqrt(var_sum / @as(f64, @floatFromInt(per.items.len))) else 0;
            const row = CalRow{
                .voice = v,
                .speed = sp,
                .sentences = per.items.len,
                .chars = chars,
                .audio_seconds = roundTo(2, dur),
                .chars_per_second = if (dur > 0) roundTo(3, chars / dur) else null,
                .per_sentence_sd = roundTo(3, sd),
                .rtf = if (synth > 0) roundTo(1, dur / synth) else null,
            };
            log("标定 {s}（语速 {d}）：{d} 字，{d:.2} 秒，{s} 字/秒（逐句标准差 {d:.3}）", .{ v, sp, chars, dur, if (row.chars_per_second) |x| floatText(a, x) else "None", sd });
            try rows.append(a, row);
        }
    }
    return rows.items;
}

fn kokoroChecks(ctx: *Ctx, opts: *const Options, w: *Worker, rep: *Report, sm: *Summary, voices: []const []const u8, items: []const []const u8, speeds: []const f64) !void {
    const a = ctx.arena;
    // 就绪
    const ready = w.recv(opts.ready_timeout) catch {
        _ = rep.check("工作进程就绪", false, w.err);
        return error.ReadyFailed;
    };
    sm.got_ready = true;
    sm.ready_seconds = roundTo(2, sys.now() - w.t0);
    sm.ready = ready;
    const voices_ok = common.array(ready, "voices") != null;
    const rate_ok = if (ready.get("sample_rate")) |v| v == .integer else false;
    const model_ok = if (ready.get("model")) |v| v == .string else false;
    const detail = if (ready.get("error")) |e| valueText(a, e) else try std.fmt.allocPrint(a, "{s}，{s}，加载 {s} 秒，连同启动共 {s} 秒", .{ valueText(a, ready.get("model")), valueText(a, ready.get("device")), valueText(a, ready.get("load_seconds")), floatText(a, sm.ready_seconds) });
    if (!rep.check("就绪行", common.boolean(ready, "ready") == true and voices_ok and rate_ok and model_ok, detail)) return error.NotReady;
    var missing: std.ArrayList([]const u8) = .empty;
    const ready_voices = common.array(ready, "voices") orelse &[_]json.Value{};
    for (voices) |v| {
        var found = false;
        for (ready_voices) |rv| {
            if (rv == .string and eql(rv.string, v)) found = true;
        }
        if (!found) try missing.append(a, v);
    }
    const voices_detail = if (missing.items.len > 0) cat(a, &.{ "缺：", try std.mem.join(a, "、", missing.items) }) else try std.mem.join(a, "、", voices);
    if (!rep.check("要用的音色都在", missing.items.len == 0, voices_detail)) return error.MissingVoice;
    _ = rep.check("支持拼音标注", common.boolean(ready, "pinyin") == true, "");

    var s = Session{ .a = a, .w = w, .rep = rep, .ready = ready, .timeout = opts.timeout };
    if (!opts.skip_basic) try basicChecks(&s, voices);
    if (items.len > 0) sm.calibration = try calibrate(&s, items, voices, speeds, opts.out);

    try w.sendRaw("{\"op\": \"info\"}\n");
    const info = try w.recv(opts.timeout);
    const served_ok = if (info.get("served")) |v| v == .integer else false;
    const mem = if (info.get("memory_mb") != null) cat(a, &.{ "，显存峰值 ", cat(a, &.{ valueText(a, info.get("memory_mb")), " MiB" }) }) else "";
    _ = rep.check("info 请求", common.boolean(info, "ok") == true and eql(common.str(info, "op") orelse "", "info") and served_ok, cat(a, &.{ "已合成 ", cat(a, &.{ valueText(a, info.get("served")), " 条，运行 " }), cat(a, &.{ valueText(a, info.get("uptime")), " 秒" }), mem }));
    sm.memory_mb_set = true;
    sm.memory_mb = info.get("memory_mb");
    if (s.synth_seconds > 0) {
        sm.has_rtf = true;
        sm.audio_seconds = roundTo(2, s.audio_seconds);
        sm.rtf = roundTo(2, s.audio_seconds / s.synth_seconds);
        sm.rtf_wall = roundTo(2, s.audio_seconds / s.wall_seconds);
        log("共合成 {d:.1} 秒音频；实时倍数 {s}（模型），{s}（含传输）", .{ s.audio_seconds, floatText(a, sm.rtf), floatText(a, sm.rtf_wall) });
    }

    // 结束
    const t = sys.now();
    if (eql(opts.end, "quit")) {
        try w.sendRaw("{\"op\": \"quit\"}\n");
        const code = w.wait(30);
        _ = rep.check("收到 quit 后退出，退出码 0", code != null and code.? == 0, try std.fmt.allocPrint(a, "退出码 {s}，用时 {d:.1} 秒", .{ exitText(a, code), sys.now() - t }));
    } else {
        // 先发一条长句不等回复，检验合成中途也能退出
        const busy = try std.mem.concat(a, u8, &.{ t_latin, t_latin, t_latin, t_latin, t_latin, t_latin });
        var o: json.ObjectMap = .empty;
        try put(a, &o, "id", .{ .string = "busy" });
        try put(a, &o, "op", .{ .string = "synth" });
        try put(a, &o, "text", .{ .string = busy });
        try put(a, &o, "voice", .{ .string = voices[0] });
        try w.sendObject(o);
        sys.sleepMs(300);
        if (eql(opts.end, "close")) {
            w.closeStdin();
            const code = w.wait(30);
            _ = rep.check("合成中途关闭标准输入后退出，退出码 0", code != null and code.? == 0, try std.fmt.allocPrint(a, "退出码 {s}，用时 {d:.1} 秒", .{ exitText(a, code), sys.now() - t }));
        } else {
            w.kill();
            _ = rep.check("合成中途杀掉启动的进程", true, "");
        }
    }
    if (opts.host != null or !eql(opts.end, "quit")) {
        sys.sleepMs(3000);
        const rest = leftover(ctx, opts.host);
        _ = rep.check(cat(a, &.{ opts.host orelse "本机", "上没有残留的工作进程（S6）" }), rest.len == 0, std.mem.join(a, "；", rest) catch "");
    }
}

/// 列出本用户残留的工作进程（本机或远端）。同一用户别处在跑的工作进程也会列出来。
fn leftover(ctx: *Ctx, host: ?[]const u8) []const []const u8 {
    const a = ctx.arena;
    const q = "pgrep -u \"$(id -un)\" -af 'worker/worker[.]py' || true";
    const r = if (host) |h|
        sys.run(a, ctx.io, &.{ "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", h, q }, .{ .timeout_s = 60 })
    else
        sys.run(a, ctx.io, &.{ "sh", "-c", q }, .{ .timeout_s = 60 });
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) out.append(a, t) catch {};
    }
    return out.items;
}

/// 按就绪行之前的那一步：用 nvidia-smi 找一块空闲的卡（空闲显存不少于 3000 MiB、利用率不高于 50%）。
fn pickGpu(ctx: *Ctx, host: []const u8) !u32 {
    const a = ctx.arena;
    const r = sys.run(a, ctx.io, &.{ "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, "nvidia-smi --query-gpu=index,memory.free,utilization.gpu --format=csv,noheader,nounits" }, .{ .timeout_s = 60 });
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    while (lines.next()) |line| {
        const joined = try std.mem.replaceOwned(u8, a, line, " ", "");
        var parts = std.mem.splitScalar(u8, joined, ',');
        const idx = std.fmt.parseInt(i64, std.mem.trim(u8, parts.next() orelse continue, "\r"), 10) catch continue;
        const free = std.fmt.parseInt(i64, parts.next() orelse continue, 10) catch continue;
        const util = std.fmt.parseInt(i64, parts.next() orelse continue, 10) catch continue;
        if (free >= 3000 and util <= 50) {
            log("{s} 用第 {d} 块卡（空闲 {d} MiB，利用率 {d}%）", .{ host, idx, free, util });
            return @intCast(idx);
        }
    }
    const why = if (std.mem.trim(u8, r.stdout, " \t\r\n").len > 0) r.stdout else r.stderr;
    std.debug.print("[自检] {s} 上没有空闲的卡：{s}\n", .{ host, std.mem.trim(u8, why, " \t\r\n") });
    return error.NoFreeGpu;
}

/// 结果的 JSON（与原版 json.dumps(summary, ensure_ascii=False, indent=1) 相同）。
fn writeSummary(a: Allocator, w: *std.Io.Writer, sm: *const Summary, rep: *const Report) !void {
    var j = Jw{ .a = a, .w = w, .indent = 1 };
    try j.openObject();
    try j.key("command");
    try j.openArray();
    for (sm.argv) |x| try j.str(x);
    try j.closeArray();
    if (sm.got_ready) {
        try j.key("ready_seconds");
        try j.num(sm.ready_seconds);
        for ([_][]const u8{ "model", "device", "load_seconds", "sample_rate" }) |k| {
            try j.key(k);
            try j.val(sm.ready.get(k) orelse .null);
        }
    }
    if (sm.calibration) |rows| {
        try j.key("calibration");
        try j.openArray();
        for (rows) |row| {
            try j.openObject();
            try j.key("voice");
            try j.str(row.voice);
            try j.key("speed");
            try j.num(row.speed);
            try j.key("sentences");
            try j.int(@intCast(row.sentences));
            try j.key("chars");
            try j.num(row.chars);
            try j.key("audio_seconds");
            try j.num(row.audio_seconds);
            try j.key("chars_per_second");
            if (row.chars_per_second) |x| try j.num(x) else try j.nil();
            try j.key("per_sentence_sd");
            try j.num(row.per_sentence_sd);
            try j.key("rtf");
            if (row.rtf) |x| try j.num(x) else try j.nil();
            try j.closeObject();
        }
        try j.closeArray();
    }
    if (sm.memory_mb_set) {
        try j.key("memory_mb");
        try j.val(sm.memory_mb orelse .null);
    }
    if (sm.has_rtf) {
        try j.key("audio_seconds");
        try j.num(sm.audio_seconds);
        try j.key("rtf");
        try j.num(sm.rtf);
        try j.key("rtf_wall");
        try j.num(sm.rtf_wall);
    }
    try j.key("passed");
    try j.boolean(rep.passed());
    try j.key("checks");
    try j.openArray();
    for (rep.checks.items) |c| {
        try j.openObject();
        try j.key("name");
        try j.str(c.name);
        try j.key("passed");
        try j.boolean(c.passed);
        try j.key("detail");
        try j.str(c.detail);
        try j.closeObject();
    }
    try j.closeArray();
    try j.closeObject();
}

// ───────────────────────────── 参数 ─────────────────────────────

const Options = struct {
    ming: bool = false,
    host: ?[]const u8 = null,
    gpu: []const u8 = "auto",
    device: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    tts_home: ?[]const u8 = null,
    max_minutes: f64 = 30,
    memory_fraction: f64 = 0.5,
    voices: []const u8 = role_voices,
    calibrate: ?[]const u8 = null,
    speed: []const u8 = "1.0",
    out: ?[]const u8 = null,
    skip_basic: bool = false,
    end: []const u8 = "quit",
    ready_timeout: f64 = 600,
    timeout: f64 = 120,
    // 以下只用于 Ming
    lines: ?[]const u8 = null,
    repeat: i64 = 1,
    voice: []const u8 = "灵心恬_中性",
    seed: i64 = 1234,
    info: bool = false,
    /// -- 之后（或第一个不是选项的参数起）的启动命令。
    cmd: ?[]const []const u8 = null,
};

const Parsed = enum { ok, help, usage };

fn usage(ming: bool) void {
    if (ming) {
        std.debug.print(
            \\用法：zzdev speech-selftest --ming [--lines 句子.json] [--repeat 1] [--voice 灵心恬_中性] [--seed 1234]
            \\       [--out 目录] [--timeout 900] [--info] -- 启动命令 参数…
            \\
            \\Ming 配音服务的自检与测速。启动命令是任何讲 worker 协议的进程：worker/ming/run.sh stdio …、
            \\经 ssh 的 run.sh connect --gpu N 等。按就绪行的 window 同时发请求（默认用几句自带的测试句；
            \\--lines 给 [{{"id","text"}}…]），收齐后检查音频与拼音标注的替换。--out 存下每句的 WAV 与回复（不含音频）。
            \\
        , .{});
        return;
    }
    std.debug.print(
        \\用法：zzdev speech-selftest [--device cpu|cuda] [--host 主机 [--gpu auto|N]] [--worker 脚本] [--tts-home 目录]
        \\       [--max-minutes 30] [--memory-fraction 0.5] [--voices zf_001,zm_010,zm_033] [--calibrate 句子.json]
        \\       [--speed 1.0] [--out 目录] [--skip-basic] [--end quit|close|kill] [--ready-timeout 600] [--timeout 120]
        \\       [-- 命令 参数…]
        \\
        \\配音工作进程的自检、测速与语速标定。
        \\  --host 主机          经 ssh 在这台机器上启动（~/.ssh/config 里的别名或机房短名）；默认在本机启动 worker/run.sh
        \\  --gpu auto|N         ssh 时用第几块卡（默认 auto：按 nvidia-smi 选空闲的）
        \\  --device cpu|cuda    默认：有 --host 时 cuda，否则 cpu
        \\  --worker 脚本        工作进程启动脚本（ssh 时是远端路径）
        \\  --tts-home 目录      部署目录（默认 $ZZ_TTS_HOME 或 $ZZ_HOME/tts）
        \\  --voices 音色,…      要检查（或标定）的音色，逗号分开
        \\  --calibrate 句子.json 标定语速：字符串数组，或带 speech（或 text）字段的对象数组
        \\  --speed 1.0,1.1      标定用的语速，可写几个，逗号分开（默认 1.0）
        \\  --out 目录          把标定音频存到这个目录
        \\  --skip-basic         只做标定，不做协议检查
        \\  --end quit|close|kill 怎样结束：发 quit、关标准输入、或直接杀掉启动的进程（ssh 时即模拟断线）
        \\  -- 命令 参数…        用给定的命令启动工作进程
        \\
    , .{});
}

/// 取选项的值：`--名字 值` 或 `--名字=值`；没有值时打印用法。
fn optionValue(args: []const []const u8, i: *usize, name: []const u8, arg: []const u8) ?[]const u8 {
    if (arg.len > name.len + 1 and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') return arg[name.len + 1 ..];
    if (i.* + 1 >= args.len) {
        std.debug.print("{s} 后面要跟一个值\n\n", .{name});
        return null;
    }
    i.* += 1;
    return args[i.*];
}

fn parseFloat(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseFloat(T, s) catch null;
}

/// 读参数。与 argparse 相同：-- 之后、或第一个不是选项的参数起，都算启动命令。
fn parseOptions(args: []const []const u8, opts: *Options) u8 {
    for (args) |arg| {
        if (eql(arg, "--")) break;
        if (eql(arg, "--ming")) {
            opts.ming = true;
            opts.timeout = 900;
        }
    }
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--")) {
            opts.cmd = args[i + 1 ..];
            break;
        }
        if (arg.len == 0 or arg[0] != '-') {
            opts.cmd = args[i..];
            break;
        }
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |e| arg[0..e] else arg;
        if (eql(name, "-h") or eql(name, "--help")) return 255;
        if (eql(name, "--ming")) continue;
        if (eql(name, "--skip-basic")) {
            opts.skip_basic = true;
            continue;
        }
        if (eql(name, "--info")) {
            opts.info = true;
            continue;
        }
        const is_value = isOneOf(name, &.{
            "--host",        "--gpu",             "--device",        "--worker",    "--tts-home",
            "--max-minutes", "--memory-fraction", "--voices",        "--calibrate", "--speed",
            "--out",         "--end",             "--ready-timeout", "--timeout",   "--lines",
            "--repeat",      "--voice",           "--seed",
        });
        if (!is_value) {
            std.debug.print("speech-selftest：不认识的参数“{s}”\n\n", .{arg});
            return 2;
        }
        const value = optionValue(args, &i, name, arg) orelse return 2;
        if (eql(name, "--host")) {
            opts.host = value;
        } else if (eql(name, "--gpu")) {
            opts.gpu = value;
        } else if (eql(name, "--device")) {
            opts.device = value;
        } else if (eql(name, "--worker")) {
            opts.worker = value;
        } else if (eql(name, "--tts-home")) {
            opts.tts_home = value;
        } else if (eql(name, "--voices")) {
            opts.voices = value;
        } else if (eql(name, "--calibrate")) {
            opts.calibrate = value;
        } else if (eql(name, "--speed")) {
            opts.speed = value;
        } else if (eql(name, "--out")) {
            opts.out = value;
        } else if (eql(name, "--end")) {
            opts.end = value;
        } else if (eql(name, "--lines")) {
            opts.lines = value;
        } else if (eql(name, "--voice")) {
            opts.voice = value;
        } else if (eql(name, "--max-minutes")) {
            opts.max_minutes = parseFloat(f64, value) orelse return badValue(value, "--max-minutes", "数字");
        } else if (eql(name, "--memory-fraction")) {
            opts.memory_fraction = parseFloat(f64, value) orelse return badValue(value, "--memory-fraction", "数字");
        } else if (eql(name, "--ready-timeout")) {
            opts.ready_timeout = parseFloat(f64, value) orelse return badValue(value, "--ready-timeout", "数字");
        } else if (eql(name, "--timeout")) {
            opts.timeout = parseFloat(f64, value) orelse return badValue(value, "--timeout", "数字");
        } else if (eql(name, "--repeat")) {
            opts.repeat = std.fmt.parseInt(i64, value, 10) catch return badValue(value, "--repeat", "整数");
        } else if (eql(name, "--seed")) {
            opts.seed = std.fmt.parseInt(i64, value, 10) catch return badValue(value, "--seed", "整数");
        }
    }
    if (opts.device) |d| {
        if (!eql(d, "cpu") and !eql(d, "cuda")) {
            std.debug.print("speech-selftest：--device 只能是 cpu 或 cuda，实际是“{s}”\n\n", .{d});
            usage(false);
            return 2;
        }
    }
    if (!eql(opts.end, "quit") and !eql(opts.end, "close") and !eql(opts.end, "kill")) {
        std.debug.print("speech-selftest：--end 只能是 quit、close 或 kill，实际是“{s}”\n\n", .{opts.end});
        usage(false);
        return 2;
    }
    if (!eql(opts.gpu, "auto")) {
        _ = std.fmt.parseInt(u32, opts.gpu, 10) catch {
            std.debug.print("speech-selftest：--gpu 只能是 auto 或卡号，实际是“{s}”\n\n", .{opts.gpu});
            usage(false);
            return 2;
        };
    }
    return 0;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        if (eql(n, name)) return true;
    }
    return false;
}

/// 参数的值不对：打印说明与用法，返回用法错误的退出码。
fn badValue(value: []const u8, name: []const u8, kind: []const u8) u8 {
    std.debug.print("speech-selftest：{s} 应当是{s}，实际是“{s}”\n\n", .{ name, kind, value });
    usage(false);
    return 2;
}

// ───────────────────────────── Kokoro：主流程 ─────────────────────────────

fn runKokoro(ctx: *Ctx, opts: *Options) !u8 {
    const a = ctx.arena;
    const io = ctx.io;
    const device = opts.device orelse (if (opts.host != null) "cuda" else "cpu");
    var voices: std.ArrayList([]const u8) = .empty;
    var vit = std.mem.splitScalar(u8, opts.voices, ',');
    while (vit.next()) |v| {
        if (v.len > 0) try voices.append(a, v);
    }
    if (voices.items.len == 0) {
        std.debug.print("speech-selftest：--voices 里没有音色\n\n", .{});
        return 2;
    }
    const mins = try std.fmt.allocPrint(a, "{d}", .{opts.max_minutes});
    const frac = try std.fmt.allocPrint(a, "{d:.2}", .{opts.memory_fraction});
    var tts_home: ?[]const u8 = opts.tts_home;
    if (tts_home == null) {
        if (ctx.env("ZZ_TTS_HOME")) |h| {
            tts_home = h;
        } else if (ctx.env("ZZ_HOME")) |h| {
            tts_home = try std.fs.path.join(a, &.{ h, "tts" });
        }
    }
    const worker = opts.worker orelse try std.fs.path.join(a, &.{ (try config.detectEnv(a, io, ctx.environ)).root, "worker/run.sh" });

    // 启动命令
    var argv: []const []const u8 = undefined;
    var env: ?*const std.process.Environ.Map = null;
    if (opts.cmd) |cmd| {
        argv = cmd;
    } else if (opts.host) |host| {
        const cuda = eql(device, "cuda");
        const gpu: u32 = if (eql(opts.gpu, "auto")) (if (cuda) pickGpu(ctx, host) catch return 1 else 0) else try std.fmt.parseInt(u32, opts.gpu, 10);
        var aw: std.Io.Writer.Allocating = .init(a);
        try aw.writer.print("CUDA_VISIBLE_DEVICES={d} ", .{gpu});
        if (tts_home) |h| try aw.writer.print("ZZ_TTS_HOME={s} ", .{shellQuote(a, h)});
        try aw.writer.print("exec timeout --kill-after=30 {d}m {s} --device {s} --max-minutes {s} --memory-fraction {s}", .{ @as(i64, @intFromFloat(@ceil(opts.max_minutes))) + 1, shellQuote(a, worker), device, mins, frac });
        argv = try a.dupe([]const u8, &.{ "ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4", host, aw.written() });
    } else {
        if (tts_home) |h| {
            const m = try a.create(std.process.Environ.Map);
            m.* = try ctx.environ.clone(a);
            try m.put("ZZ_TTS_HOME", h);
            env = m;
        }
        argv = try a.dupe([]const u8, &.{ worker, "--device", device, "--max-minutes", mins, "--memory-fraction", frac });
    }

    // 标定句子与语速
    var items: std.ArrayList([]const u8) = .empty;
    if (opts.calibrate) |path| {
        const bytes = sys.readFile(io, a, path, 256 << 20) catch |e| {
            std.debug.print("[自检] 读不了标定文件 {s}：{s}\n", .{ path, @errorName(e) });
            return 1;
        };
        const v = common.parse(a, bytes) catch {
            std.debug.print("[自检] 标定文件 {s} 不是合法的 JSON\n", .{path});
            return 1;
        };
        if (v != .array) {
            std.debug.print("[自检] 标定文件 {s} 应当是字符串数组，或带 speech（或 text）字段的对象数组\n", .{path});
            return 1;
        }
        for (v.array.items) |x| {
            const text: []const u8 = switch (x) {
                .string => |st| st,
                .object => |o| common.str(o, "speech") orelse (common.str(o, "text") orelse {
                    std.debug.print("[自检] 标定文件 {s} 里有对象既没有 speech 也没有 text\n", .{path});
                    return 1;
                }),
                else => {
                    std.debug.print("[自检] 标定文件 {s} 里只能是字符串或对象\n", .{path});
                    return 1;
                },
            };
            try items.append(a, text);
        }
        if (opts.out) |dir| sys.mkdirp(io, dir) catch |e| {
            std.debug.print("[自检] 建不了目录 {s}：{s}\n", .{ dir, @errorName(e) });
            return 1;
        };
    }
    var speeds: std.ArrayList(f64) = .empty;
    var sit = std.mem.splitScalar(u8, opts.speed, ',');
    while (sit.next()) |x| {
        const sp = parseFloat(f64, x) orelse {
            std.debug.print("speech-selftest：--speed 应当是数字，实际是“{s}”\n\n", .{x});
            usage(false);
            return 2;
        };
        try speeds.append(a, sp);
    }

    var rep = Report{ .a = a };
    var sm = Summary{ .argv = argv };
    var w = Worker.spawn(a, io, argv, env) catch |e| {
        std.debug.print("[自检] 起不了 {s}：{s}\n", .{ argv[0], @errorName(e) });
        return 1;
    };
    kokoroChecks(ctx, opts, &w, &rep, &sm, voices.items, items.items, speeds.items) catch |e| {
        if (e != error.NotReady and e != error.MissingVoice) _ = rep.check("自检过程", false, w.err);
    };
    w.kill();

    var aw: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &aw.writer, &sm, &rep);
    try aw.writer.writeAll("\n");
    emit(io, aw.written());
    if (rep.passed()) {
        log("全部通过", .{});
    } else {
        log("有检查没通过：{s}", .{rep.failedNames(a)});
    }
    return if (rep.passed()) 0 else 1;
}

// ───────────────────────────── Ming：主流程 ─────────────────────────────

const MingReq = struct { id: []const u8, text: []const u8 };

const MingResult = struct {
    ready_seconds: ?f64 = null,
    /// 就绪行（不带 voices）。
    ready: ?json.ObjectMap = null,
    info: ?json.ObjectMap = null,
    /// 收齐回复之后才有下面几项。
    done: bool = false,
    audio_seconds: f64 = 0,
    wall_seconds: f64 = 0,
    rtf: ?f64 = null,
    items: std.ArrayList(json.Value) = .empty,
};

fn withoutKey(a: Allocator, o: json.ObjectMap, drop: []const u8) !json.ObjectMap {
    var out: json.ObjectMap = .empty;
    var it = o.iterator();
    while (it.next()) |kv| {
        if (!eql(kv.key_ptr.*, drop)) try out.put(a, kv.key_ptr.*, kv.value_ptr.*);
    }
    return out;
}

/// 在截止时间之前读一行回复；超时先杀掉进程再报错（原版用定时器杀进程，随后读到关闭）。
fn recvUntil(w: *Worker, deadline: f64, timeout_s: f64) !json.ObjectMap {
    const left = deadline - sys.now();
    if (left <= 0) {
        w.kill();
        return w.fail(error.Timeout, "TimeoutError：{d} 秒内没有结束", .{timeout_s});
    }
    return w.recv(left);
}

fn mingChecks(ctx: *Ctx, opts: *const Options, w: *Worker, rep: *Report, res: *MingResult, reqs: []const MingReq) !void {
    const a = ctx.arena;
    const deadline = w.t0 + opts.timeout;
    const ready = try recvUntil(w, deadline, opts.timeout);
    res.ready_seconds = roundTo(2, sys.now() - w.t0);
    res.ready = try withoutKey(a, ready, "voices");
    const is_ready = common.boolean(ready, "ready") == true;
    _ = rep.check("就绪", is_ready, if (ready.get("error")) |e| valueText(a, e) else "");
    if (!is_ready) return error.Exit;

    var has_voice = false;
    if (common.array(ready, "voices")) |vs| {
        for (vs) |v| {
            if (v == .string and eql(v.string, opts.voice)) has_voice = true;
        }
    }
    _ = rep.check("音色表里有所用音色", has_voice, "");

    // 就绪行里的 window（可以同时在途的请求数）、speed:false、pinyin:false
    const window: i64 = @max(1, common.int(ready, "window") orelse 0);
    const speed_flag = common.boolean(ready, "speed");
    const pinyin_flag = common.boolean(ready, "pinyin");
    const window_ok = (common.int(ready, "window") orelse 0) >= 1;
    _ = rep.check("就绪行声明 window、speed:false、pinyin:false", window_ok and speed_flag == false and pinyin_flag == false, try std.fmt.allocPrint(a, "window {s}，speed {s}，pinyin {s}", .{ valueText(a, ready.get("window")), valueText(a, ready.get("speed")), valueText(a, ready.get("pinyin")) }));
    const rate: i64 = common.int(ready, "sample_rate") orelse -1;

    // 按 window 同时发请求，回复按完成的先后到达（带 id）
    const t1 = sys.now();
    var sent: usize = 0;
    var got: std.StringArrayHashMapUnmanaged(json.ObjectMap) = .empty;
    while (got.count() < reqs.len) {
        while (sent < reqs.len and sent - got.count() < @as(usize, @intCast(window))) : (sent += 1) {
            var o: json.ObjectMap = .empty;
            try put(a, &o, "id", .{ .string = reqs[sent].id });
            try put(a, &o, "op", .{ .string = "synth" });
            try put(a, &o, "text", .{ .string = reqs[sent].text });
            try put(a, &o, "voice", .{ .string = opts.voice });
            try put(a, &o, "speed", .{ .float = 1.0 });
            try put(a, &o, "seed", .{ .integer = opts.seed });
            try w.sendObject(o);
        }
        var r = try recvUntil(w, deadline, opts.timeout);
        const rid = common.str(r, "id");
        if (rid == null) {
            var aw: std.Io.Writer.Allocating = .init(a);
            var j = Jw{ .a = a, .w = &aw.writer, .indent = 0 };
            try j.val(.{ .object = r });
            _ = rep.check("回复带 id", false, cut(aw.written(), 200));
            break;
        }
        try put(a, &r, "_t", .{ .float = roundTo(3, sys.now() - t1) });
        try got.put(a, rid.?, r);
    }
    const wall = sys.now() - t1;

    var audio: f64 = 0;
    for (reqs) |q| {
        var item: json.ObjectMap = .empty;
        if (got.get(q.id)) |r| {
            item = try withoutKey(a, r, "audio");
            if (common.boolean(r, "ok") == true) {
                const b64 = common.str(r, "audio") orelse return w.fail(error.BadReply, "KeyError：'audio'", .{});
                const dec = std.base64.standard.Decoder;
                const size = try dec.calcSizeForSlice(b64);
                const raw = try a.alloc(u8, size);
                try dec.decode(raw, b64);
                const info = wav.parse(raw) catch return w.fail(error.BadAudio, "wave.Error：{s} 的音频不是 WAV", .{q.id});
                const dur = info.duration();
                const said = common.num(r, "duration") orelse return w.fail(error.BadReply, "KeyError：'duration'", .{});
                const good = info.sample_rate == rate and info.channels == 1 and @abs(dur - said) < 0.05;
                if (!good) _ = rep.check(cat(a, &.{ q.id, " 的音频与回复相符" }), false, "");
                audio += dur;
                if (opts.out) |dir| {
                    const path = try std.fmt.allocPrint(a, "{s}/{s}.wav", .{ dir, q.id });
                    try Io.Dir.cwd().writeFile(w.io, .{ .sub_path = path, .data = raw });
                }
            }
        }
        try res.items.append(a, .{ .object = item });
    }
    var bad: std.ArrayList([]const u8) = .empty;
    for (res.items.items) |item| {
        if (item.object.get("ok")) |v| {
            if (v == .bool and v.bool) continue;
        }
        try bad.append(a, cat(a, &.{ valueText(a, item.object.get("id")), ": ", valueText(a, item.object.get("error")) }));
    }
    _ = rep.check("每句都合成成功", bad.items.len == 0, cut(try std.mem.join(a, "; ", bad.items), 500));
    res.done = true;
    res.audio_seconds = roundTo(2, audio);
    res.wall_seconds = roundTo(2, wall);
    res.rtf = if (wall > 0) roundTo(2, audio / wall) else null;

    // 自带的测试句里，[行](hang2) 应当换成另一个读音唯一的同音字
    const t1r = got.get("t1") orelse got.get("t1-1");
    if (t1r != null and common.boolean(t1r.?, "ok") == true and opts.lines == null) {
        var replaced = false;
        if (common.array(t1r.?, "substitutions")) |subs| {
            for (subs) |sv| {
                const so = common.getObject(sv) orelse continue;
                const ch = common.str(so, "char") orelse continue;
                const py = common.str(so, "pinyin") orelse continue;
                const said = common.str(so, "said") orelse continue;
                if (eql(ch, "行") and eql(py, "hang2") and utf8.count(said) == 1 and !eql(said, ch)) replaced = true;
            }
        }
        const said = common.str(t1r.?, "said") orelse "[";
        _ = rep.check("拼音标注换成同音字", replaced and std.mem.indexOfScalar(u8, said, '[') == null, said);
    }

    if (opts.info) {
        var o: json.ObjectMap = .empty;
        try put(a, &o, "op", .{ .string = "info" });
        try put(a, &o, "id", .{ .string = "info" });
        try w.sendObject(o);
        res.info = try recvUntil(w, deadline, opts.timeout);
    }
    if (opts.out) |dir| {
        var aw: std.Io.Writer.Allocating = .init(a);
        var j = Jw{ .a = a, .w = &aw.writer, .indent = 1 };
        try j.openArray();
        for (res.items.items) |item| try j.val(item);
        try j.closeArray();
        try Io.Dir.cwd().writeFile(w.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/replies.json", .{dir}), .data = aw.written() });
    }

    // 结束：发 quit、关标准输入，等它退出
    w.sendRaw("{\"op\": \"quit\"}\n") catch {};
    w.closeStdin();
    if (w.wait(60) == null) return w.fail(error.Timeout, "TimeoutError：60 秒内没有退出", .{});
}

fn writeMingResult(a: Allocator, w: *std.Io.Writer, res: *const MingResult, rep: *const Report) !void {
    const passed = rep.checks.items.len > 0 and rep.passed();
    var j = Jw{ .a = a, .w = w, .indent = 0 };
    try j.openObject();
    try j.key("passed");
    try j.boolean(passed);
    if (res.ready_seconds) |x| {
        try j.key("ready_seconds");
        try j.num(x);
    }
    if (res.ready) |r| {
        try j.key("ready");
        try j.val(.{ .object = r });
    }
    if (res.info) |v| {
        try j.key("info");
        try j.val(.{ .object = v });
    }
    if (res.done) {
        try j.key("audio_seconds");
        try j.num(res.audio_seconds);
        try j.key("wall_seconds");
        try j.num(res.wall_seconds);
        try j.key("rtf");
        if (res.rtf) |x| try j.num(x) else try j.nil();
        try j.key("items");
        try j.openArray();
        for (res.items.items) |item| try j.val(item);
        try j.closeArray();
    }
    try j.key("checks");
    try j.openArray();
    for (rep.checks.items) |c| {
        try j.openObject();
        try j.key("check");
        try j.str(c.name);
        try j.key("ok");
        try j.boolean(c.passed);
        try j.key("detail");
        try j.str(c.detail);
        try j.closeObject();
    }
    try j.closeArray();
    try j.closeObject();
}

fn runMing(ctx: *Ctx, opts: *Options) !u8 {
    const a = ctx.arena;
    const cmd = opts.cmd orelse {
        std.debug.print("speech-selftest --ming：要在 -- 后面给启动命令\n\n", .{});
        usage(true);
        return 2;
    };
    var reqs: std.ArrayList(MingReq) = .empty;
    var texts: std.ArrayList(MingReq) = .empty;
    if (opts.lines) |path| {
        const bytes = sys.readFile(ctx.io, a, path, 256 << 20) catch |e| {
            std.debug.print("[自检] 读不了 {s}：{s}\n", .{ path, @errorName(e) });
            return 1;
        };
        const v = common.parse(a, bytes) catch {
            std.debug.print("[自检] {s} 不是合法的 JSON\n", .{path});
            return 1;
        };
        if (v == .array) {
            for (v.array.items) |x| {
                const o = common.getObject(x) orelse continue;
                try texts.append(a, .{ .id = common.str(o, "id") orelse continue, .text = common.str(o, "text") orelse continue });
            }
        }
    } else {
        for (ming_tests) |t| try texts.append(a, .{ .id = t.id, .text = t.text });
    }
    var r: i64 = 0;
    while (r < opts.repeat) : (r += 1) {
        for (texts.items) |t| {
            const id = if (opts.repeat == 1) t.id else try std.fmt.allocPrint(a, "{s}-{d}", .{ t.id, r + 1 });
            try reqs.append(a, .{ .id = id, .text = t.text });
        }
    }
    if (opts.out) |dir| sys.mkdirp(ctx.io, dir) catch |e| {
        std.debug.print("[自检] 建不了目录 {s}：{s}\n", .{ dir, @errorName(e) });
        return 1;
    };

    var rep = Report{ .a = a, .fail_word = "没通过" };
    var res = MingResult{};
    var w = Worker.spawn(a, ctx.io, cmd, null) catch |e| {
        std.debug.print("[自检] 起不了 {s}：{s}\n", .{ cmd[0], @errorName(e) });
        return 1;
    };
    mingChecks(ctx, opts, &w, &rep, &res, reqs.items) catch |e| {
        if (e != error.Exit) _ = rep.check("会话正常", false, w.err);
        w.kill();
    };

    var aw: std.Io.Writer.Allocating = .init(a);
    try writeMingResult(a, &aw.writer, &res, &rep);
    try aw.writer.writeAll("\n");
    emit(ctx.io, aw.written());
    const passed = rep.checks.items.len > 0 and rep.passed();
    return if (passed) 0 else 1;
}

pub fn run(ctx: *Ctx) !u8 {
    var opts = Options{};
    switch (parseOptions(ctx.args, &opts)) {
        0 => {},
        255 => {
            usage(opts.ming);
            return 0;
        },
        else => return 2,
    }
    if (opts.ming) return runMing(ctx, &opts);
    return runKokoro(ctx, &opts);
}

// ───────────────────────────── 测试 ─────────────────────────────

test "数字的写法与 Python 相同" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqual(@as(f64, 12.34), roundTo(2, 12.3377));
    try std.testing.expectEqual(@as(f64, 0.3), roundTo(2, 0.1 + 0.2));
    try std.testing.expectEqualStrings("12.34", floatText(a, roundTo(2, 12.3377)));
    try std.testing.expectEqualStrings("1.0", floatText(a, 1.0));
    try std.testing.expectEqualStrings("0.0", floatText(a, 0.0));
    try std.testing.expectEqualStrings("24000.0", floatText(a, 24000));
    try std.testing.expectEqualStrings("0.41", floatText(a, 0.41));
    try std.testing.expectEqualStrings("None", valueText(a, null));
    try std.testing.expectEqualStrings("None", valueText(a, .null));
    try std.testing.expectEqualStrings("True", valueText(a, .{ .bool = true }));
    try std.testing.expectEqualStrings("7", valueText(a, .{ .integer = 7 }));
    try std.testing.expectEqualStrings("8.2", valueText(a, .{ .float = 8.2 }));
    try std.testing.expectEqualStrings("中", valueText(a, .{ .string = "中" }));
}

test "照 Python 的写法输出 JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var o: json.ObjectMap = .empty;
    try o.put(a, "ready", .{ .bool = true });
    try o.put(a, "load_seconds", .{ .float = 8.2 });
    try o.put(a, "model", .{ .string = "Kokoro-82M-v1.1-zh\"一\"" });
    var arr: json.Array = json.Array.init(a);
    try arr.append(.{ .integer = 1 });
    try arr.append(.{ .float = 2.5 });
    try arr.append(.null);
    try arr.append(.{ .string = "中\n" });
    try o.put(a, "chars", .{ .array = arr });
    try o.put(a, "none", .null);
    const v = json.Value{ .object = o };

    var aw: std.Io.Writer.Allocating = .init(a);
    var j0 = Jw{ .a = a, .w = &aw.writer, .indent = 0 };
    try j0.val(v);
    try std.testing.expectEqualStrings(
        "{\"ready\": true, \"load_seconds\": 8.2, \"model\": \"Kokoro-82M-v1.1-zh\\\"一\\\"\", \"chars\": [1, 2.5, null, \"中\\n\"], \"none\": null}",
        aw.written(),
    );

    var aw1: std.Io.Writer.Allocating = .init(a);
    var j1 = Jw{ .a = a, .w = &aw1.writer, .indent = 1 };
    try j1.val(v);
    try std.testing.expectEqualStrings(
        "{\n \"ready\": true,\n \"load_seconds\": 8.2,\n \"model\": \"Kokoro-82M-v1.1-zh\\\"一\\\"\",\n \"chars\": [\n  1,\n  2.5,\n  null,\n  \"中\\n\"\n ],\n \"none\": null\n}",
        aw1.written(),
    );

    var aw2: std.Io.Writer.Allocating = .init(a);
    var j2 = Jw{ .a = a, .w = &aw2.writer, .indent = 2 };
    try j2.val(.{ .object = .empty });
    try j2.val(.{ .array = json.Array.init(a) });
    try std.testing.expectEqualStrings("{}[]", aw2.written());
}

test "shell 引用与截断" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("worker/run.sh", shellQuote(a, "worker/run.sh"));
    try std.testing.expectEqualStrings("''", shellQuote(a, ""));
    try std.testing.expectEqualStrings("'/a b/it'\\''s'", shellQuote(a, "/a b/it's"));
    try std.testing.expectEqualStrings("银行", cut("银行行长", 2));
    try std.testing.expectEqualStrings("银行", cut("银行", 5));
}

test "音频：解开 WAV 并量均方根" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // 24000 Hz，八个采样：满幅的正负各两个，其余是静音，均方根是 1/√2 的一半再开方……按定义算就是 0.5
    const samples = [_]i16{ 32767, -32768, 32767, -32768, 0, 0, 0, 0 };
    var raw: std.ArrayList(u8) = .empty;
    var header: [44]u8 = undefined;
    var hw: std.Io.Writer = .fixed(&header);
    try wav.writeHeader(&hw, 24000, 1, samples.len * 2);
    try raw.appendSlice(a, &header);
    for (samples) |x| {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @bitCast(x), .little);
        try raw.appendSlice(a, &b);
    }
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(raw.items.len));
    _ = enc.encode(b64, raw.items);
    const d = try decodeWav(a, b64);
    try std.testing.expectEqual(@as(u16, 1), d.ch);
    try std.testing.expectEqual(@as(u16, 16), d.bits);
    try std.testing.expectEqual(@as(u32, 24000), d.rate);
    try std.testing.expectApproxEqAbs(@as(f64, 8.0 / 24000.0), d.dur, 1e-12);
    try std.testing.expectApproxEqAbs(@sqrt(0.5), d.rms, 1e-4);
    try std.testing.expectError(error.BadBase64, decodeWav(a, "!!!!"));
    try std.testing.expectError(error.NotWav, decodeWav(a, "aGVsbG8="));
}

test "参数：-- 之后是启动命令，选项的值要对" {
    var opts = Options{};
    try std.testing.expectEqual(@as(u8, 0), parseOptions(&.{ "--host", "机器甲", "--gpu=2", "--", "ssh", "-T", "x" }, &opts));
    try std.testing.expectEqualStrings("机器甲", opts.host.?);
    try std.testing.expectEqualStrings("2", opts.gpu);
    try std.testing.expectEqual(@as(usize, 3), opts.cmd.?.len);
    try std.testing.expectEqualStrings("-T", opts.cmd.?[1]);
    try std.testing.expect(!opts.ming);

    var m = Options{};
    try std.testing.expectEqual(@as(u8, 0), parseOptions(&.{ "--ming", "--repeat", "3", "ssh", "甲" }, &m));
    try std.testing.expect(m.ming);
    try std.testing.expectEqual(@as(i64, 3), m.repeat);
    try std.testing.expectEqual(@as(f64, 900), m.timeout);
    try std.testing.expectEqual(@as(usize, 2), m.cmd.?.len);

    var bad1 = Options{};
    try std.testing.expectEqual(@as(u8, 2), parseOptions(&.{ "--device", "gpu" }, &bad1));
    var bad2 = Options{};
    try std.testing.expectEqual(@as(u8, 2), parseOptions(&.{"--voices"}, &bad2));
    var bad3 = Options{};
    try std.testing.expectEqual(@as(u8, 2), parseOptions(&.{"--no-such"}, &bad3));
}
