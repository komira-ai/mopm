//! The command of tools/image_push.zig, everything but the processes, the clock and the environment (the program passes
//! those in): the command line, the OCI layout of the archives (layout.zig), the push (push.zig) and the job summary.

const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("layout.zig");
const push = @import("push.zig");

pub const usage = "usage: image_push --version <v> --repository <host>/<path> --repo <owner>/<name> --username <user> --archive <tar> --archive <tar> --work <dir> --summary <file> [--skopeo <path>] [--gh <path>]\n";

pub const Cli = struct {
    version: []const u8 = "",
    repository: []const u8 = "",
    repo: []const u8 = "",
    username: []const u8 = "",
    /// The image archives of the image stage, one per architecture.
    archives: []const []const u8 = &.{},
    /// Where the layout (`<work>/layout`) and skopeo's sign-in (`<work>/auth.json`) are kept.
    work: []const u8 = "",
    /// The job summary ($GITHUB_STEP_SUMMARY); the digests are appended to it.
    summary: []const u8 = "",
    skopeo: []const u8 = "skopeo",
    gh: []const u8 = "gh",
};

/// The command line `args` (without the program's name), or null when a flag is unknown, lacks its value, or a required one
/// is missing. --archive may be given more than once; the layout refuses any set that is not one linux/amd64 and one linux/arm64.
pub fn parseArgs(a: Allocator, args: []const []const u8) !?Cli {
    var cli = Cli{};
    var archives = std.ArrayList([]const u8).init(a);
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return null;
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--version")) {
            cli.version = v;
        } else if (std.mem.eql(u8, k, "--repository")) {
            cli.repository = v;
        } else if (std.mem.eql(u8, k, "--repo")) {
            cli.repo = v;
        } else if (std.mem.eql(u8, k, "--username")) {
            cli.username = v;
        } else if (std.mem.eql(u8, k, "--archive")) {
            try archives.append(v);
        } else if (std.mem.eql(u8, k, "--work")) {
            cli.work = v;
        } else if (std.mem.eql(u8, k, "--summary")) {
            cli.summary = v;
        } else if (std.mem.eql(u8, k, "--skopeo")) {
            cli.skopeo = v;
        } else if (std.mem.eql(u8, k, "--gh")) {
            cli.gh = v;
        } else return null;
    }
    cli.archives = archives.items;
    for ([_][]const u8{ cli.version, cli.repository, cli.repo, cli.username, cli.work, cli.summary }) |required| {
        if (required.len == 0) return null;
    }
    if (cli.archives.len == 0) return null;
    return cli;
}

/// The whole command: the layout of `cli.archives` under `<work>/layout`, the push with `token` (the registry credential, the
/// job token), and the summary appended to `cli.summary`. The summary's text, or why nothing (more) was done.
pub fn run(a: Allocator, cli: Cli, token: []const u8, exec: push.Exec, wait: push.Wait) !layout.Result([]const u8) {
    if (token.len == 0) return .{ .bad = "GH_TOKEN is not set: the registry credential (the job's own token)" };
    const cwd = std.fs.cwd();
    const layout_path = try std.fs.path.join(a, &.{ cli.work, "layout" });
    try cwd.makePath(try std.fs.path.join(a, &.{ layout_path, "blobs", "sha256" }));
    var dir = try cwd.openDir(layout_path, .{});
    defer dir.close();
    var blobs = try dir.openDir("blobs/sha256", .{});
    defer blobs.close();

    var images = std.ArrayList(layout.Image).init(a);
    for (cli.archives) |path| {
        var file = cwd.openFile(path, .{}) catch |err| return .{ .bad = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, @errorName(err) }) };
        defer file.close();
        var br = std.io.bufferedReader(file.reader());
        switch (try layout.readArchive(a, br.reader(), blobs)) {
            .ok => |im| try images.append(im),
            .bad => |why| return .{ .bad = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, why }) },
        }
    }
    const index = switch (try layout.imageIndex(a, images.items)) {
        .ok => |x| x,
        .bad => |why| return .{ .bad = why },
    };
    const index_digest = try layout.writeLayout(a, dir, index, cli.version);
    // In the order of the index: amd64, then arm64.
    var manifests = std.ArrayList(push.Manifest).init(a);
    for ([_][]const u8{ "amd64", "arm64" }) |arch| {
        for (images.items) |im| {
            if (!std.mem.eql(u8, im.architecture, arch)) continue;
            try manifests.append(.{
                .platform = try std.fmt.allocPrint(a, "linux/{s}", .{arch}),
                .digest = im.manifest.digest,
                .bytes = try blobs.readFileAlloc(a, im.manifest.digest["sha256:".len..], 1 << 24),
            });
        }
    }
    const request = push.Request{
        .version = cli.version,
        .repository = cli.repository,
        .repo = cli.repo,
        .username = cli.username,
        .token = token,
        .layout = layout_path,
        .index = index,
        .index_digest = index_digest,
        .manifests = manifests.items,
        .authfile = try std.fs.path.join(a, &.{ cli.work, "auth.json" }),
        .skopeo = cli.skopeo,
        .gh = cli.gh,
    };
    const pushed = switch (try push.push(a, exec, wait, request)) {
        .ok => |p| p,
        .bad => |why| return .{ .bad = why },
    };
    const text = try push.summary(a, request, pushed);
    var out = try cwd.createFile(cli.summary, .{ .truncate = false });
    defer out.close();
    try out.seekFromEnd(0);
    try out.writeAll(text);
    return .{ .ok = text };
}
