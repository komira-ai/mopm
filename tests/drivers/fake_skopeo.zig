//! A `skopeo` for image_push_test.zig: registries in the directory $FAKE_SKOPEO_DIR, never the network. It answers the
//! four command lines tools/image_push.zig runs, and `log` gets one line per call (the arguments, space-joined; the
//! standard input is never written there).
//!
//!   tokens/<host>    the token the registry <host> accepts; `login` reads its standard input and refuses any other
//!                    (`unauthorized`), and writes only the host's name into the authfile, never the token
//!   reg/<repo>/tags/<tag>        the digest the tag names (`<repo>` is `<host>/<path>` with each `/` a `_`)
//!   reg/<repo>/blobs/<hex>       a blob, a manifest or an image index by its sha256
//!
//!   login --authfile <f> --username <u> --password-stdin <host>
//!   inspect --raw (--no-creds | --authfile <f>) docker://<repo>(:<tag> | @sha256:<hex>)   the bytes, or `manifest unknown`
//!   copy --all --preserve-digests --authfile <f> oci:<layout>:<tag> docker://<repo>:<tag>
//!        every blob of the layout into the repository, then the tag on the index the layout's index.json names
//!        under <tag>; refused (`unauthorized`) when the authfile holds no sign-in to the host.

const std = @import("std");

fn fail(comptime msg: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("skopeo: " ++ msg ++ "\n", args) catch {};
    std.process.exit(1);
}

fn repoDir(a: std.mem.Allocator, repo: []const u8) ![]const u8 {
    const flat = try a.dupe(u8, repo);
    std.mem.replaceScalar(u8, flat, '/', '_');
    return std.fmt.allocPrint(a, "reg/{s}", .{flat});
}

fn hostOf(repo: []const u8) []const u8 {
    return repo[0 .. std.mem.indexOfScalar(u8, repo, '/') orelse repo.len];
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |x, i| {
        if (std.mem.eql(u8, x, flag) and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

/// The authfile holds a sign-in to `host`.
fn signedIn(a: std.mem.Allocator, authfile: ?[]const u8, host: []const u8) bool {
    const f = authfile orelse return false;
    const text = std.fs.cwd().readFileAlloc(a, f, 1 << 20) catch return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (std.mem.eql(u8, l, host)) return true;
    }
    return false;
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    const argv = try std.process.argsAlloc(a);
    const args = argv[1..];
    const root = std.process.getEnvVarOwned(a, "FAKE_SKOPEO_DIR") catch fail("FAKE_SKOPEO_DIR is not set", .{});
    var dir = try std.fs.cwd().openDir(root, .{});
    defer dir.close();
    {
        const line = try std.mem.join(a, " ", args);
        var log = try dir.createFile("log", .{ .truncate = false });
        defer log.close();
        try log.seekFromEnd(0);
        try log.writer().print("{s}\n", .{line});
    }
    if (args.len == 0) fail("no command", .{});
    const verb = args[0];
    const last = args[args.len - 1];

    if (std.mem.eql(u8, verb, "login")) {
        const token = try std.io.getStdIn().readToEndAlloc(a, 1 << 20);
        const want = dir.readFileAlloc(a, try std.fmt.allocPrint(a, "tokens/{s}", .{last}), 1 << 20) catch fail("logging into \"{s}\": unauthorized: no such registry", .{last});
        if (token.len == 0 or !std.mem.eql(u8, std.mem.trimRight(u8, token, "\n"), want)) fail("logging into \"{s}\": invalid username/password: unauthorized: incorrect username or password", .{last});
        const authfile = flagValue(args, "--authfile") orelse fail("login without --authfile", .{});
        var f = try std.fs.cwd().createFile(authfile, .{ .truncate = false });
        defer f.close();
        try f.seekFromEnd(0);
        try f.writer().print("{s}\n", .{last});
        try std.io.getStdOut().writeAll("Login Succeeded!\n");
        return;
    }

    if (!std.mem.startsWith(u8, last, "docker://")) fail("not a docker:// reference: {s}", .{last});
    const ref = last["docker://".len..];

    if (std.mem.eql(u8, verb, "inspect")) {
        const at = std.mem.indexOf(u8, ref, "@sha256:");
        const repo = if (at) |i| ref[0..i] else ref[0 .. std.mem.lastIndexOfScalar(u8, ref, ':') orelse fail("no tag in {s}", .{ref})];
        var anonymous = false;
        for (args) |x| {
            if (std.mem.eql(u8, x, "--no-creds")) anonymous = true;
        }
        if (!anonymous and !signedIn(a, flagValue(args, "--authfile"), hostOf(repo))) fail("reading manifest {s}: unauthorized: authentication required", .{ref});
        const rd = try repoDir(a, repo);
        const hex = if (at) |i| ref[i + "@sha256:".len ..] else blk: {
            const digest = dir.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/tags/{s}", .{ rd, ref[repo.len + 1 ..] }), 1 << 10) catch fail("reading manifest {s}: manifest unknown", .{ref});
            break :blk digest["sha256:".len..];
        };
        const bytes = dir.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/blobs/{s}", .{ rd, hex }), 1 << 24) catch fail("reading manifest {s}: manifest unknown", .{ref});
        try std.io.getStdOut().writeAll(bytes);
        return;
    }

    if (std.mem.eql(u8, verb, "copy")) {
        const colon = std.mem.lastIndexOfScalar(u8, ref, ':') orelse fail("no tag in {s}", .{ref});
        const repo = ref[0..colon];
        const tag = ref[colon + 1 ..];
        if (!signedIn(a, flagValue(args, "--authfile"), hostOf(repo))) fail("uploading to {s}: unauthorized: authentication required", .{ref});
        const src = args[args.len - 2];
        if (!std.mem.startsWith(u8, src, "oci:")) fail("not an oci: source: {s}", .{src});
        const src_colon = std.mem.lastIndexOfScalar(u8, src, ':').?;
        const layout = src["oci:".len..src_colon];
        const src_tag = src[src_colon + 1 ..];
        const rd = try repoDir(a, repo);
        try dir.makePath(try std.fmt.allocPrint(a, "{s}/blobs", .{rd}));
        try dir.makePath(try std.fmt.allocPrint(a, "{s}/tags", .{rd}));
        var blobs = try std.fs.cwd().openDir(try std.fs.path.join(a, &.{ layout, "blobs", "sha256" }), .{ .iterate = true });
        defer blobs.close();
        var it = blobs.iterate();
        while (try it.next()) |e| {
            try blobs.copyFile(e.name, dir, try std.fmt.allocPrint(a, "{s}/blobs/{s}", .{ rd, e.name }), .{});
        }
        const index_json = try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ layout, "index.json" }), 1 << 20);
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, index_json, .{});
        for (doc.object.get("manifests").?.array.items) |m| {
            const name = m.object.get("annotations").?.object.get("org.opencontainers.image.ref.name").?.string;
            if (!std.mem.eql(u8, name, src_tag)) continue;
            try dir.writeFile(try std.fmt.allocPrint(a, "{s}/tags/{s}", .{ rd, tag }), m.object.get("digest").?.string);
            return;
        }
        fail("{s} names no image {s}", .{ layout, src_tag });
    }
    fail("unknown command {s}", .{verb});
}
