//! 系统小件：读写文件、建目录、跑子进程、计时与日志。

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// 日志一律写标准错误，标准输出只留给 JSON 结果。单元测试里不写（测试的标准错误有输出会被当成出错）。
pub fn log(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    std.debug.print("[真真·" ++ scope ++ "] " ++ fmt ++ "\n", args);
}

pub fn warn(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (@import("builtin").is_test) return;
    std.debug.print("[真真·" ++ scope ++ "] 警告：" ++ fmt ++ "\n", args);
}

pub fn readFile(io: Io, arena: Allocator, p: []const u8, limit: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(limit));
}

pub fn exists(io: Io, p: []const u8) bool {
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

pub fn mkdirp(io: Io, p: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, p);
}

/// 先写临时文件再改名，避免中途断掉留下半个文件。
pub fn writeAtomic(io: Io, arena: Allocator, p: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(p)) |d| try mkdirp(io, d);
    var rnd: [4]u8 = undefined;
    _ = std.os.linux.getrandom(&rnd, rnd.len, 0);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp{x}", .{ p, std.mem.readInt(u32, &rnd, .little) });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data });
    try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), p, io);
}

pub fn rename(io: Io, from: []const u8, to: []const u8) !void {
    try Io.Dir.cwd().rename(from, Io.Dir.cwd(), to, io);
}

pub fn deleteFile(io: Io, p: []const u8) void {
    Io.Dir.cwd().deleteFile(io, p) catch {};
}

pub fn fileSize(io: Io, p: []const u8) ?u64 {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return null;
    return st.size;
}

pub fn absolute(io: Io, arena: Allocator, p: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    const here = std.process.currentPathAlloc(io, arena) catch return p;
    return std.fs.path.resolve(arena, &.{ here, p }) catch p;
}

pub fn cwd(io: Io, arena: Allocator) []const u8 {
    return std.process.currentPathAlloc(io, arena) catch ".";
}

/// 当前的 Unix 时间（秒）。
pub fn unixTime() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// 今天的日期（UTC），写成 2026-12-16。
pub fn today(arena: Allocator) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, unixTime())) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch "2026-01-01";
}

/// 单调时钟的秒数。
pub fn now() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

pub fn sleepMs(ms: u64) void {
    const ts = std.c.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}

pub const RunResult = struct {
    ok: bool,
    code: ?u8,
    stdout: []u8,
    stderr: []u8,
    /// 程序没能启动（找不到、没有权限等）。
    spawn_failed: bool = false,

    /// 出错时给人看的一句话：退出码与标准错误的最后几行。
    pub fn describe(r: RunResult, arena: Allocator) []const u8 {
        const tail = lastLines(r.stderr, 6);
        if (r.spawn_failed) return tail;
        if (r.code) |c| return std.fmt.allocPrint(arena, "退出码 {d}：{s}", .{ c, tail }) catch tail;
        return std.fmt.allocPrint(arena, "被信号终止：{s}", .{tail}) catch tail;
    }
};

pub fn lastLines(s: []const u8, n: usize) []const u8 {
    const t = std.mem.trimEnd(u8, s, " \r\n\t");
    var count: usize = 0;
    var i: usize = t.len;
    while (i > 0) : (i -= 1) {
        if (t[i - 1] == '\n') {
            count += 1;
            if (count == n) return t[i..];
        }
    }
    return t;
}

pub const RunOptions = struct {
    timeout_s: ?u32 = null,
    cwd: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    stdout_limit: usize = 256 << 20,
};

/// 跑一个子进程，收集输出。启动失败也当作失败返回（不抛错），便于统一报告。
pub fn run(arena: Allocator, io: Io, argv: []const []const u8, opts: RunOptions) RunResult {
    const res = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = opts.environ,
        .stdout_limit = .limited(opts.stdout_limit),
        .stderr_limit = .limited(16 << 20),
        .timeout = if (opts.timeout_s) |t| .{ .duration = .{ .raw = .fromSeconds(t), .clock = .awake } } else .none,
    }) catch |e| {
        const msg = std.fmt.allocPrint(arena, "无法运行 {s}：{s}", .{ argv[0], @errorName(e) }) catch "无法运行";
        return .{ .ok = false, .code = null, .stdout = &.{}, .stderr = @constCast(msg), .spawn_failed = true };
    };
    const code: ?u8 = switch (res.term) {
        .exited => |c| c,
        else => null,
    };
    return .{ .ok = code != null and code.? == 0, .code = code, .stdout = res.stdout, .stderr = res.stderr };
}

/// 简单的并行：用 n 个线程处理 0..count 的任务，任务函数自己负责记录结果。
pub fn parallelFor(n_threads: usize, count: usize, ctx: anytype, comptime work: fn (@TypeOf(ctx), usize) void) void {
    const Ctx = @TypeOf(ctx);
    const Shared = struct {
        next: std.atomic.Value(usize) = .init(0),
        count: usize,
        ctx: Ctx,
        fn loop(s: *@This()) void {
            while (true) {
                const i = s.next.fetchAdd(1, .monotonic);
                if (i >= s.count) return;
                work(s.ctx, i);
            }
        }
    };
    var shared: Shared = .{ .count = count, .ctx = ctx };
    const n = @max(1, @min(n_threads, count));
    var threads: [64]?std.Thread = .{null} ** 64;
    var i: usize = 1;
    while (i < @min(n, 64)) : (i += 1) {
        threads[i] = std.Thread.spawn(.{}, Shared.loop, .{&shared}) catch null;
    }
    Shared.loop(&shared);
    for (threads) |t| if (t) |th| th.join();
}

/// 线程安全的分配器包装（std.heap 的 ArenaAllocator 不是线程安全的）。
pub const Locked = struct {
    inner: Allocator,
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

    pub fn allocator(self: *Locked) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Locked = @ptrCast(@alignCast(ctx));
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        return self.inner.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Locked = @ptrCast(@alignCast(ctx));
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        return self.inner.rawResize(mem, a, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Locked = @ptrCast(@alignCast(ctx));
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        return self.inner.rawRemap(mem, a, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Locked = @ptrCast(@alignCast(ctx));
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        self.inner.rawFree(mem, a, ra);
    }
};

pub const Mutex = struct {
    inner: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    pub fn lock(m: *Mutex) void {
        _ = std.c.pthread_mutex_lock(&m.inner);
    }
    pub fn unlock(m: *Mutex) void {
        _ = std.c.pthread_mutex_unlock(&m.inner);
    }
};

test "最后几行" {
    try std.testing.expectEqualStrings("c\nd", lastLines("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("x", lastLines("x", 3));
}

test "并行任务" {
    const Ctx = struct {
        hits: *[100]std.atomic.Value(u32),
        fn work(self: @This(), i: usize) void {
            _ = self.hits[i].fetchAdd(1, .monotonic);
        }
    };
    var hits: [100]std.atomic.Value(u32) = undefined;
    for (&hits) |*h| h.* = .init(0);
    parallelFor(8, 100, Ctx{ .hits = &hits }, Ctx.work);
    for (hits) |h| try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
}
