//! The program of tests/drivers/image_smoke.zig (the smoke tests of the container image): the docker process and the exit status.
//! Everything else is in image_smoke.zig, which image_smoke_test.zig drives against a fake docker.

const std = @import("std");
const h = @import("harness.zig");
const smoke = @import("image_smoke.zig");
const Allocator = std.mem.Allocator;

/// Docker, run as a process; a container killed by a signal answers 255.
const RealDocker = struct {
    exe: []const u8,

    fn run(ctx: *anyopaque, a: Allocator, argv: []const []const u8, capture: smoke.Capture) anyerror!smoke.Ran {
        const self: *RealDocker = @ptrCast(@alignCast(ctx));
        var full = std.ArrayList([]const u8).init(a);
        try full.append(self.exe);
        try full.appendSlice(argv);
        var env = try h.environ(a);
        const r = try h.run(a, full.items, &env, .{ .capture = if (capture == .both) .both else .stdout });
        return .{ .code = if (r.signaled) 255 else r.code, .text = r.text };
    }
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const args = try std.process.argsAlloc(a);
    const cli = smoke.parseArgs(args[1..]) orelse {
        std.debug.print(smoke.usage, .{});
        std.process.exit(2);
    };
    var docker = RealDocker{ .exe = cli.docker };
    const v = try smoke.verdict(a, try smoke.smoke(a, .{ .ctx = &docker, .runFn = RealDocker.run }, cli.opts));
    std.debug.print("{s}", .{v.line});
    std.process.exit(v.code);
}
