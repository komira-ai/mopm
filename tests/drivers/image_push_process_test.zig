//! //:image_push: the program tools/image_push.zig, as release.yml's image-push runs it, against a fake `skopeo` (registries in a
//! directory, tests/drivers/fake_skopeo.zig) and a fake `gh` (the release list). It runs the binary with the job's command line
//! and an environment that holds only what the test puts in it, so the command line, the token's variable and the push are
//! tested together. Nothing here reaches a registry.
//!
//! What it proves:
//!   - the push puts the image index under the version and latest, and GH_TOKEN reaches the registry only on standard input:
//!     it is not in a command line, the output, the summary or the authfile;
//!   - without GH_TOKEN the push is refused (exit 1) and nothing is run;
//!   - --auth and --same-as, whatever their value, are usage errors (exit 2): the push has one sign-in, to ghcr.io.

const std = @import("std");
const h = @import("harness.zig");
const Allocator = std.mem.Allocator;

const gh_token = "the-job-token-for-ghcr";

/// A ustar archive of (name, bytes) files.
fn tarOf(a: Allocator, files: []const [2][]const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(a);
    for (files) |f| {
        var hd = [_]u8{0} ** 512;
        @memcpy(hd[0..f[0].len], f[0]);
        _ = try std.fmt.bufPrint(hd[100..108], "0000644\x00", .{});
        _ = try std.fmt.bufPrint(hd[108..116], "0000000\x00", .{});
        _ = try std.fmt.bufPrint(hd[116..124], "0000000\x00", .{});
        _ = try std.fmt.bufPrint(hd[124..136], "{o:0>11}\x00", .{f[1].len});
        _ = try std.fmt.bufPrint(hd[136..148], "00000000000\x00", .{});
        @memset(hd[148..156], ' ');
        hd[156] = '0';
        @memcpy(hd[257..265], "ustar\x0000");
        var sum: u32 = 0;
        for (hd) |b| sum += b;
        _ = try std.fmt.bufPrint(hd[148..156], "{o:0>6}\x00 ", .{sum});
        try out.appendSlice(&hd);
        try out.appendSlice(f[1]);
        try out.appendNTimes(0, (512 - f[1].len % 512) % 512);
    }
    try out.appendNTimes(0, 1024);
    return out.items;
}

fn hex(a: Allocator, data: []const u8) ![]const u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
    return std.fmt.allocPrint(a, "{s}", .{std.fmt.fmtSliceHexLower(&d)});
}

/// The archive BuildKit's OCI exporter writes for one linux image of `arch`: its config, one layer, the manifest, index.json.
fn archive(a: Allocator, arch: []const u8) ![]const u8 {
    const config = if (std.mem.eql(u8, arch, "arm64"))
        "{\"architecture\":\"arm64\",\"os\":\"linux\",\"variant\":\"v8\"}"
    else
        "{\"architecture\":\"amd64\",\"os\":\"linux\"}";
    const layer = try std.fmt.allocPrint(a, "the layer of {s}", .{arch});
    const manifest = try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"config\":{{\"mediaType\":\"application/vnd.oci.image.config.v1+json\",\"digest\":\"sha256:{s}\",\"size\":{d}}},\"layers\":[{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"sha256:{s}\",\"size\":{d}}}]}}", .{ try hex(a, config), config.len, try hex(a, layer), layer.len });
    const index = try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"manifests\":[{{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"sha256:{s}\",\"size\":{d}}}]}}", .{ try hex(a, manifest), manifest.len });
    return tarOf(a, &.{
        .{ try std.fmt.allocPrint(a, "blobs/sha256/{s}", .{try hex(a, config)}), config },
        .{ try std.fmt.allocPrint(a, "blobs/sha256/{s}", .{try hex(a, layer)}), layer },
        .{ try std.fmt.allocPrint(a, "blobs/sha256/{s}", .{try hex(a, manifest)}), manifest },
        .{ "index.json", index },
        .{ "oci-layout", "{\"imageLayoutVersion\":\"1.0.0\"}" },
    });
}

const World = struct {
    a: Allocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    push: []const u8,
    skopeo: []const u8,
    gh: []const u8,

    fn init(a: Allocator) !World {
        var tmp = std.testing.tmpDir(.{});
        const root = try h.tmpPath(a, &tmp);
        const w = World{ .a = a, .tmp = tmp, .root = root, .push = try h.toolPath(a, "MOPM_IMAGE_PUSH"), .skopeo = try h.toolPath(a, "MOPM_FAKE_SKOPEO"), .gh = try h.toolPath(a, "MOPM_FAKE_GH") };
        try tmp.dir.makePath("skopeo/tokens");
        try tmp.dir.makePath("gh");
        try tmp.dir.writeFile("skopeo/tokens/ghcr.io", gh_token);
        try tmp.dir.writeFile("gh/release_list", "[{\"tagName\":\"v1.2.2\"},{\"tagName\":\"v1.2.3\"}]");
        try tmp.dir.writeFile("mopm-image-1.2.3-amd64.tar", try archive(a, "amd64"));
        try tmp.dir.writeFile("mopm-image-1.2.3-arm64.tar", try archive(a, "arm64"));
        return w;
    }

    fn deinit(w: *World) void {
        w.tmp.cleanup();
    }

    fn path(w: World, name: []const u8) []const u8 {
        return h.join(w.a, &.{ w.root, name }) catch @panic("oom");
    }

    fn read(w: World, name: []const u8) []const u8 {
        return h.readFile(w.a, w.path(name)) catch "";
    }

    fn exists(w: World, name: []const u8) bool {
        std.fs.cwd().access(w.path(name), .{}) catch return false;
        return true;
    }

    /// The command line of release.yml's image-push, then `extra`.
    fn argv(w: World, extra: []const []const u8) ![]const []const u8 {
        var l = std.ArrayList([]const u8).init(w.a);
        try l.appendSlice(&.{ w.push, "--version", "1.2.3", "--repository", "ghcr.io/komira-ai/mopm", "--username", "bot", "--repo", "komira-ai/mopm", "--archive", w.path("mopm-image-1.2.3-amd64.tar"), "--archive", w.path("mopm-image-1.2.3-arm64.tar"), "--work", w.path("work"), "--summary", w.path("summary.md"), "--skopeo", w.skopeo, "--gh", w.gh });
        try l.appendSlice(extra);
        return l.items;
    }

    /// Runs `args` with an environment of the fakes' directories and `tokens` (name, value) alone.
    fn run(w: World, args: []const []const u8, tokens: []const [2][]const u8) !h.Ran {
        var env = std.process.EnvMap.init(w.a);
        try env.put("FAKE_SKOPEO_DIR", w.path("skopeo"));
        try env.put("FAKE_GH_DIR", w.path("gh"));
        for (tokens) |t| try env.put(t[0], t[1]);
        return h.run(w.a, args, &env, .{});
    }
};

fn expectCode(r: h.Ran, code: u8) !void {
    if (r.signaled or r.code != code) std.debug.print("exit {d} (signaled {any}), wanted {d}:\n{s}\n", .{ r.code, r.signaled, code, r.text });
    try std.testing.expect(!r.signaled);
    try std.testing.expectEqual(code, r.code);
}

test "the push: the same image index under the version and latest, GH_TOKEN only on standard input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try World.init(a);
    defer w.deinit();
    const r = try w.run(try w.argv(&.{}), &.{.{ "GH_TOKEN", gh_token }});
    try expectCode(r, 0);

    const index_digest = w.read("skopeo/reg/ghcr.io_komira-ai_mopm/tags/1.2.3");
    try std.testing.expect(std.mem.startsWith(u8, index_digest, "sha256:"));
    try std.testing.expectEqualStrings(index_digest, w.read("skopeo/reg/ghcr.io_komira-ai_mopm/tags/latest"));

    const log = w.read("skopeo/log");
    try std.testing.expect(h.contains(log, try h.fmt(a, "login --authfile {s} --username bot --password-stdin ghcr.io\n", .{w.path("work/auth.json")})));
    try std.testing.expect(h.contains(log, try h.fmt(a, "inspect --raw --no-creds docker://ghcr.io/komira-ai/mopm@{s}\n", .{index_digest})));
    // No token in a command line, the output, the summary or the authfile.
    for ([_][]const u8{ log, w.read("gh/log"), r.text, w.read("summary.md"), w.read("work/auth.json") }) |text| {
        try std.testing.expect(!h.contains(text, gh_token));
    }
    try std.testing.expect(h.contains(w.read("summary.md"), try h.fmt(a, "`ghcr.io/komira-ai/mopm:1.2.3` is `{s}` (pushed by this run)", .{index_digest})));
}

test "without GH_TOKEN the push is refused, and nothing is run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = try World.init(arena.allocator());
    defer w.deinit();
    for ([_][]const [2][]const u8{ &.{}, &.{.{ "GH_TOKEN", "" }} }) |tokens| {
        const r = try w.run(try w.argv(&.{}), tokens);
        try expectCode(r, 1);
        try std.testing.expectEqualStrings("image_push: GH_TOKEN is not set: the registry credential (the job's own token)\n", r.text);
    }
    try std.testing.expect(!w.exists("skopeo/log"));
    try std.testing.expect(!w.exists("summary.md"));
}

test "usage: --auth or --same-as, whatever the value, exits 2 and runs nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = try World.init(arena.allocator());
    defer w.deinit();
    for ([_][]const []const u8{ &.{ "--auth", "ghcr" }, &.{ "--auth", "docker-hub" }, &.{ "--same-as", "ghcr.io/komira-ai/mopm" } }) |extra| {
        const r = try w.run(try w.argv(extra), &.{.{ "GH_TOKEN", gh_token }});
        try expectCode(r, 2);
        try std.testing.expect(std.mem.startsWith(u8, r.text, "usage: image_push "));
    }
    try std.testing.expect(!w.exists("skopeo/log"));
}
