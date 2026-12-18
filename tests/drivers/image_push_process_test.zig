//! //:image_push: the program tools/image_push.zig, as release.yml runs it, against a fake `skopeo` (registries in a directory,
//! tests/drivers/fake_skopeo.zig) and a fake `gh` (the release list). It runs the binary with the command line of each job and an
//! environment that holds only what the test puts in it, so the command line, the choice of the token's variable and the push
//! are tested together. Nothing here reaches a registry.
//!
//! What it proves:
//!   - --auth docker-hub with DOCKERHUB_TOKEN unset or empty (GH_TOKEN set beside it) exits 0, prints the notice, runs nothing and
//!     writes nothing: no layout, no summary, no registry call;
//!   - --auth ghcr then --auth docker-hub, each with its own token, put the same image index under the same tags on both registries
//!     (the version and latest), each token reaches its registry only on standard input, and neither is in a command line, the
//!     output or the authfile;
//!   - a copy whose version ghcr.io does not hold exits 1 before any sign-in, and Docker Hub gets nothing;
//!   - --auth ghcr with only DOCKERHUB_TOKEN set is refused (exit 1): each scheme reads its own variable;
//!   - --auth docker-hub without --same-as, or an unknown --auth, is a usage error (exit 2).

const std = @import("std");
const h = @import("harness.zig");
const Allocator = std.mem.Allocator;

const gh_token = "the-job-token-for-ghcr";
const hub_token = "the-organization-token-for-docker-hub";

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
        try tmp.dir.writeFile("skopeo/tokens/docker.io", hub_token);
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

    /// The command line of release.yml's image-push (`ghcr`) or image-push-dockerhub (`hub`), with its own work directory and summary.
    fn argv(w: World, comptime which: enum { ghcr, hub }, extra: []const []const u8) ![]const []const u8 {
        var l = std.ArrayList([]const u8).init(w.a);
        try l.append(w.push);
        if (which == .hub) try l.appendSlice(&.{ "--auth", "docker-hub" });
        try l.appendSlice(&.{ "--version", "1.2.3" });
        if (which == .hub) {
            try l.appendSlice(&.{ "--repository", "docker.io/komira/mopm", "--same-as", "ghcr.io/komira-ai/mopm", "--username", "komira" });
        } else {
            try l.appendSlice(&.{ "--repository", "ghcr.io/komira-ai/mopm", "--username", "bot" });
        }
        const name = if (which == .hub) "hub" else "ghcr";
        try l.appendSlice(&.{ "--repo", "komira-ai/mopm", "--archive", w.path("mopm-image-1.2.3-amd64.tar"), "--archive", w.path("mopm-image-1.2.3-arm64.tar"), "--work", w.path(try h.fmt(w.a, "work-{s}", .{name})), "--summary", w.path(try h.fmt(w.a, "summary-{s}.md", .{name})), "--skopeo", w.skopeo, "--gh", w.gh });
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

test "docker-hub with DOCKERHUB_TOKEN unset or empty: exit 0, the notice, and nothing run or written, even with GH_TOKEN set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = try World.init(arena.allocator());
    defer w.deinit();
    const notice = "::notice title=Docker Hub copy skipped::DOCKERHUB_TOKEN is empty (the organization secret is not set or not shared with this repository), so docker.io/komira/mopm:1.2.3 was not pushed; ghcr.io/komira-ai/mopm:1.2.3 is the release's image (RELEASING.md, \"The container image\")\n";
    for ([_][]const [2][]const u8{ &.{.{ "GH_TOKEN", gh_token }}, &.{ .{ "GH_TOKEN", gh_token }, .{ "DOCKERHUB_TOKEN", "" } } }) |tokens| {
        const r = try w.run(try w.argv(.hub, &.{}), tokens);
        try expectCode(r, 0);
        try std.testing.expectEqualStrings(notice, r.text);
        try std.testing.expect(!w.exists("work-hub"));
        try std.testing.expect(!w.exists("summary-hub.md"));
        try std.testing.expect(!w.exists("skopeo/log"));
        try std.testing.expect(!w.exists("gh/log"));
    }
}

test "ghcr, then the copy on docker-hub: the same image index under the version and latest on both, each token only on standard input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try World.init(a);
    defer w.deinit();
    const ghcr = try w.run(try w.argv(.ghcr, &.{}), &.{.{ "GH_TOKEN", gh_token }});
    try expectCode(ghcr, 0);
    // Both tokens set, as in the job: the copy signs in to docker.io with DOCKERHUB_TOKEN; GH_TOKEN is for gh alone.
    const hub = try w.run(try w.argv(.hub, &.{}), &.{ .{ "GH_TOKEN", gh_token }, .{ "DOCKERHUB_TOKEN", hub_token } });
    try expectCode(hub, 0);

    const index_digest = w.read("skopeo/reg/ghcr.io_komira-ai_mopm/tags/1.2.3");
    try std.testing.expect(std.mem.startsWith(u8, index_digest, "sha256:"));
    try std.testing.expectEqualStrings(index_digest, w.read("skopeo/reg/docker.io_komira_mopm/tags/1.2.3"));
    try std.testing.expectEqualStrings(index_digest, w.read("skopeo/reg/ghcr.io_komira-ai_mopm/tags/latest"));
    try std.testing.expectEqualStrings(index_digest, w.read("skopeo/reg/docker.io_komira_mopm/tags/latest"));

    const log = w.read("skopeo/log");
    // The copy read ghcr.io's tag with no credential before it signed in to docker.io as the organization.
    const same_at = std.mem.indexOf(u8, log, "inspect --raw --no-creds docker://ghcr.io/komira-ai/mopm:1.2.3\n").?;
    const login_at = std.mem.indexOf(u8, log, try h.fmt(a, "login --authfile {s} --username komira --password-stdin docker.io\n", .{w.path("work-hub/auth.json")})).?;
    try std.testing.expect(same_at < login_at);
    try std.testing.expect(h.contains(log, try h.fmt(a, "inspect --raw --no-creds docker://docker.io/komira/mopm@{s}\n", .{index_digest})));
    // No token in a command line, the output, the summary or the authfile.
    for ([_][]const u8{ log, w.read("gh/log"), ghcr.text, hub.text, w.read("summary-hub.md"), w.read("work-hub/auth.json"), w.read("work-ghcr/auth.json") }) |text| {
        try std.testing.expect(!h.contains(text, gh_token));
        try std.testing.expect(!h.contains(text, hub_token));
    }
    try std.testing.expect(h.contains(w.read("summary-hub.md"), try h.fmt(a, "`docker.io/komira/mopm:1.2.3` is `{s}` (pushed by this run)", .{index_digest})));
    try std.testing.expect(h.contains(hub.text, "`ghcr.io/komira-ai/mopm:1.2.3` serves the same image index: these digests are the same on both registries.\n"));
}

test "a copy whose version ghcr.io does not hold exits 1 before any sign-in, and Docker Hub gets nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = try World.init(arena.allocator());
    defer w.deinit();
    const r = try w.run(try w.argv(.hub, &.{}), &.{ .{ "GH_TOKEN", gh_token }, .{ "DOCKERHUB_TOKEN", hub_token } });
    try expectCode(r, 1);
    try std.testing.expect(h.contains(r.text, "image_push: read ghcr.io/komira-ai/mopm:1.2.3 with no credential: skopeo: reading manifest ghcr.io/komira-ai/mopm:1.2.3: manifest unknown\n"));
    try std.testing.expect(!h.contains(w.read("skopeo/log"), "login"));
    try std.testing.expect(!w.exists("skopeo/reg/docker.io_komira_mopm"));
    try std.testing.expect(!w.exists("summary-hub.md"));
}

test "each scheme reads its own variable: ghcr with only DOCKERHUB_TOKEN set is refused, and nothing is run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = try World.init(arena.allocator());
    defer w.deinit();
    const r = try w.run(try w.argv(.ghcr, &.{}), &.{.{ "DOCKERHUB_TOKEN", hub_token }});
    try expectCode(r, 1);
    try std.testing.expectEqualStrings("image_push: GH_TOKEN is not set: the registry credential (the job's own token)\n", r.text);
    try std.testing.expect(!w.exists("skopeo/log"));
}

test "usage: docker-hub without --same-as, or an --auth the tool does not know, exits 2 and runs nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try World.init(a);
    defer w.deinit();
    const full = try w.argv(.hub, &.{});
    var without = std.ArrayList([]const u8).init(a);
    var i: usize = 0;
    while (i < full.len) : (i += 1) {
        if (std.mem.eql(u8, full[i], "--same-as")) {
            i += 1;
            continue;
        }
        try without.append(full[i]);
    }
    for ([_][]const []const u8{ without.items, try w.argv(.ghcr, &.{ "--auth", "quay" }) }) |args| {
        const r = try w.run(args, &.{ .{ "GH_TOKEN", gh_token }, .{ "DOCKERHUB_TOKEN", hub_token } });
        try expectCode(r, 2);
        try std.testing.expect(std.mem.startsWith(u8, r.text, "usage: image_push "));
    }
    try std.testing.expect(!w.exists("skopeo/log"));
}
