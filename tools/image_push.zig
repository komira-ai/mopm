//! image_push: the push of the release's container image, the one command release.yml's `image-push` job (ghcr.io) and
//! `image-push-dockerhub` job (the copy on Docker Hub) run, after the release is published.
//!
//!   image_push --version <v> --repository <host>/<path> --repo <owner>/<name> --username <user> --archive <tar> --archive <tar>
//!              --work <dir> --summary <file> [--auth ghcr | --auth docker-hub --same-as <host>/<path>] [--skopeo <path>] [--gh <path>]
//!
//! It reads the two image archives the `image` stage tested (artifacts image-amd64 and image-arm64) into one OCI layout under
//! <work>/layout with the image index of both (tools/image_push/layout.zig), then pushes it (tools/image_push/push.zig): the
//! version tag never with other bytes, the read back with no credential, `:latest` only for the highest release, and a token
//! refusal tried again whole. The token is GH_TOKEN (the job's own) with --auth ghcr, the default, and DOCKERHUB_TOKEN (Docker
//! Hub's organization access token) with --auth docker-hub, given to skopeo on standard input; skopeo keeps the sign-in in
//! <work>/auth.json. A copy (--same-as) first reads the copied repository's version tag with no credential and refuses unless it
//! is this image index. Without DOCKERHUB_TOKEN, --auth docker-hub prints a workflow notice, does nothing else and exits 0. The
//! digests go to --summary ($GITHUB_STEP_SUMMARY) and to standard output. Exit 0 pushed (or held already, or the copy skipped),
//! 1 refused, 2 usage.
//!
//! This file is the program: it runs the processes, waits, and reads the token. The command itself is tools/image_push/cmd.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cmd = @import("image_push/cmd.zig");
const push = @import("image_push/push.zig");

const RealExec = struct {
    fn run(_: *anyopaque, a: Allocator, argv: []const []const u8, stdin: ?[]const u8) anyerror!push.Ran {
        var child = std.process.Child.init(argv, a);
        child.stdin_behavior = if (stdin == null) .Ignore else .Pipe;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();
        if (stdin) |s| {
            try child.stdin.?.writeAll(s);
            child.stdin.?.close();
            child.stdin = null;
        }
        var out = std.ArrayList(u8).init(a);
        var err = std.ArrayList(u8).init(a);
        try child.collectOutput(&out, &err, 1 << 26);
        const term = try child.wait();
        // skopeo's errors go to the job log (the token is never on a command line nor in its output).
        if (err.items.len != 0) std.debug.print("{s}", .{err.items});
        return .{ .ok = term == .Exited and term.Exited == 0, .stdout = out.items, .stderr = err.items };
    }
};

const RealWait = struct {
    fn wait(_: *anyopaque, seconds: u64, why: []const u8) void {
        std.debug.print("image_push: {s}; trying again in {d} seconds\n", .{ why, seconds });
        std.time.sleep(seconds * std.time.ns_per_s);
    }
};

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const args = try std.process.argsAlloc(a);
    const cli = (try cmd.parseArgs(a, args[1..])) orelse {
        std.debug.print(cmd.usage, .{});
        std.process.exit(2);
    };
    const token = std.process.getEnvVarOwned(a, cli.auth.tokenEnv()) catch "";
    var nothing: u8 = 0;
    switch (try cmd.run(a, cli, token, .{ .ctx = &nothing, .runFn = RealExec.run }, .{ .ctx = &nothing, .waitFn = RealWait.wait })) {
        .ok => |text| try std.io.getStdOut().writeAll(text),
        .bad => |why| {
            std.debug.print("image_push: {s}\n", .{why});
            std.process.exit(1);
        },
    }
}
