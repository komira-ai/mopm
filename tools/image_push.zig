//! image_push: the push of the release's container image, the one command release.yml's `image-push` job runs, after the
//! release is published.
//!
//!   image_push --version <v> --repository <host>/<path> --repo <owner>/<name> --username <user> --archive <tar> --archive <tar>
//!              --work <dir> --summary <file> [--skopeo <path>] [--gh <path>]
//!
//! It reads the two image archives the `image` stage tested (artifacts image-amd64 and image-arm64) into one OCI layout under
//! <work>/layout with the image index of both (tools/image_push/layout.zig), then pushes it (tools/image_push/push.zig): the
//! version tag never with other bytes, the read back with no credential, `:latest` only for the highest release, and a token
//! refusal tried again whole. The token is GH_TOKEN (the job's own), given to skopeo on standard input; skopeo keeps the
//! sign-in in <work>/auth.json. The digests go to --summary ($GITHUB_STEP_SUMMARY) and to standard output. Exit 0 pushed (or
//! held already), 1 refused, 2 usage.

const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("image_push/layout.zig");
const push = @import("image_push/push.zig");

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("image_push: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn usage() noreturn {
    std.debug.print("usage: image_push --version <v> --repository <host>/<path> --repo <owner>/<name> --username <user> --archive <tar> --archive <tar> --work <dir> --summary <file> [--skopeo <path>] [--gh <path>]\n", .{});
    std.process.exit(2);
}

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
    var version: ?[]const u8 = null;
    var repository: ?[]const u8 = null;
    var repo: ?[]const u8 = null;
    var username: ?[]const u8 = null;
    var work: ?[]const u8 = null;
    var summary_path: ?[]const u8 = null;
    var skopeo: []const u8 = "skopeo";
    var gh: []const u8 = "gh";
    var archives = std.ArrayList([]const u8).init(a);
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) usage();
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--version")) version = v else if (std.mem.eql(u8, k, "--repository")) repository = v else if (std.mem.eql(u8, k, "--repo")) repo = v else if (std.mem.eql(u8, k, "--username")) username = v else if (std.mem.eql(u8, k, "--archive")) try archives.append(v) else if (std.mem.eql(u8, k, "--work")) work = v else if (std.mem.eql(u8, k, "--summary")) summary_path = v else if (std.mem.eql(u8, k, "--skopeo")) skopeo = v else if (std.mem.eql(u8, k, "--gh")) gh = v else usage();
    }
    if (version == null or repository == null or repo == null or username == null or work == null or summary_path == null or archives.items.len == 0) usage();
    const token = std.process.getEnvVarOwned(a, "GH_TOKEN") catch "";
    if (token.len == 0) die("GH_TOKEN is not set: the registry credential (the job's own token)", .{});

    const layout_path = try std.fs.path.join(a, &.{ work.?, "layout" });
    try std.fs.cwd().makePath(try std.fs.path.join(a, &.{ layout_path, "blobs", "sha256" }));
    var dir = try std.fs.cwd().openDir(layout_path, .{});
    defer dir.close();
    var blobs = try dir.openDir("blobs/sha256", .{});
    defer blobs.close();

    var images = std.ArrayList(layout.Image).init(a);
    for (archives.items) |path| {
        var file = try std.fs.cwd().openFile(path, .{});
        defer file.close();
        var br = std.io.bufferedReader(file.reader());
        switch (try layout.readArchive(a, br.reader(), blobs)) {
            .ok => |im| try images.append(im),
            .bad => |why| die("{s}: {s}", .{ path, why }),
        }
    }
    const index = switch (try layout.imageIndex(a, images.items)) {
        .ok => |x| x,
        .bad => |why| die("{s}", .{why}),
    };
    const index_digest = try layout.writeLayout(a, dir, index, version.?);
    var manifests = std.ArrayList(push.Manifest).init(a);
    for (images.items) |im| {
        try manifests.append(.{
            .platform = try std.fmt.allocPrint(a, "{s}/{s}", .{ im.os, im.architecture }),
            .digest = im.manifest.digest,
            .bytes = try blobs.readFileAlloc(a, im.manifest.digest["sha256:".len..], 1 << 24),
        });
    }
    const request = push.Request{
        .version = version.?,
        .repository = repository.?,
        .repo = repo.?,
        .username = username.?,
        .token = token,
        .layout = layout_path,
        .index = index,
        .index_digest = index_digest,
        .manifests = manifests.items,
        .authfile = try std.fs.path.join(a, &.{ work.?, "auth.json" }),
        .skopeo = skopeo,
        .gh = gh,
    };
    var nothing: u8 = 0;
    const pushed = switch (try push.push(a, .{ .ctx = &nothing, .runFn = RealExec.run }, .{ .ctx = &nothing, .waitFn = RealWait.wait }, request)) {
        .ok => |p| p,
        .bad => |why| die("{s}", .{why}),
    };
    const text = try push.summary(a, request, pushed);
    var out = try std.fs.cwd().createFile(summary_path.?, .{ .truncate = false });
    defer out.close();
    try out.seekFromEnd(0);
    try out.writeAll(text);
    try std.io.getStdOut().writeAll(text);
}
