//! pr_tier: the targets a pull request builds on the farm, the list farm.yml's build step builds.
//!
//!   pr_tier --base <rev> --compiler <label> --out <file>
//!
//! farm.yml runs it as `--base HEAD^1 --compiler <the MOJO_TOOLCHAIN of BUCK's _MOJO_TOOLS> --out "$RUNNER_TEMP/targets"`, from
//! the root of the pull request's merge commit. tools/pr_tier/tier.zig says what it selects and how. It writes the list to <file>
//! and says on standard output what it chose and why. Exit 0 written, 1 failed (nothing is written), 2 usage.
//!
//! This file is the program: it runs the processes (their standard error goes to the job's log) and writes the file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tier = @import("pr_tier/tier.zig");

const RealExec = struct {
    fn run(_: *anyopaque, a: Allocator, argv: []const []const u8) anyerror!tier.Ran {
        var child = std.process.Child.init(argv, a);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Inherit;
        try child.spawn();
        const out = try child.stdout.?.reader().readAllAlloc(a, 1 << 28);
        const term = try child.wait();
        return .{ .ok = term == .Exited and term.Exited == 0, .stdout = out };
    }
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const args = try std.process.argsAlloc(a);
    const cli = tier.parseArgs(args[1..]) orelse {
        std.debug.print(tier.usage, .{});
        std.process.exit(2);
    };
    var nothing: u8 = 0;
    switch (try tier.plan(a, .{ .ctx = &nothing, .runFn = RealExec.run }, cli.base, cli.compiler)) {
        .ok => |t| {
            try std.fs.cwd().writeFile(cli.out, try t.targets(a));
            try std.io.getStdOut().writeAll(try t.report(a));
        },
        .bad => |why| {
            std.debug.print("pr-tier: {s}\n", .{why});
            std.process.exit(1);
        },
    }
}
