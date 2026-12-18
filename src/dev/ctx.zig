//! zzdev 各子命令共用的上下文。

const std = @import("std");

pub const Ctx = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    /// 子命令之后的参数。
    args: []const []const u8,

    /// 取环境变量（没有时 null）。
    pub fn env(self: *const Ctx, name: []const u8) ?[]const u8 {
        return self.environ.get(name);
    }
};
