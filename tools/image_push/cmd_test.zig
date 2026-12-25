//! The command (cmd.zig) end to end over archives written to a scratch directory, against a registry stand-in that answers
//! skopeo's command lines from the layout the command wrote: the layout and the summary, and each way the command stops.

const std = @import("std");
const cmd = @import("cmd.zig");
const push = @import("push.zig");
const layout = @import("layout.zig");
const lt = @import("layout_test.zig");
const Allocator = std.mem.Allocator;

/// A registry that holds nothing until the copy, then serves the layout's blobs; `copy_fails` refuses the copy.
const Registry = struct {
    blobs: []const u8,
    copy_fails: bool = false,
    calls: std.ArrayList([]const u8),

    fn run(ctx: *anyopaque, a: Allocator, argv: []const []const u8, stdin: ?[]const u8) anyerror!push.Ran {
        _ = stdin;
        const r: *Registry = @ptrCast(@alignCast(ctx));
        try r.calls.append(try std.mem.join(a, " ", argv));
        const verb = argv[1];
        if (std.mem.eql(u8, argv[0], "gh")) return .{ .ok = true, .stdout = "[{\"tagName\":\"v1.2.3\"}]", .stderr = "" };
        if (std.mem.eql(u8, verb, "login")) return .{ .ok = true, .stdout = "", .stderr = "" };
        if (std.mem.eql(u8, verb, "copy")) return .{ .ok = !r.copy_fails, .stdout = "", .stderr = if (r.copy_fails) "denied: permission_denied: write_package" else "" };
        // inspect: the version tag is absent; a read back by digest is the blob; :latest is the index (the last copy).
        const ref = argv[argv.len - 1];
        if (std.mem.indexOf(u8, ref, "@sha256:")) |at| {
            return .{ .ok = true, .stdout = try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ r.blobs, ref[at + "@sha256:".len ..] }), 1 << 20), .stderr = "" };
        }
        if (std.mem.endsWith(u8, ref, ":latest")) {
            const idx = try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ r.blobs, "..", "..", "index.json" }), 1 << 20);
            const at = std.mem.indexOf(u8, idx, "sha256:").? + "sha256:".len;
            return .{ .ok = true, .stdout = try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ r.blobs, idx[at .. at + 64] }), 1 << 20), .stderr = "" };
        }
        return .{ .ok = false, .stdout = "", .stderr = "manifest unknown" };
    }

    fn wait(_: *anyopaque, _: u64, _: []const u8) void {}
};

const Scratch = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",

    fn init() !Scratch {
        var s = Scratch{ .tmp = std.testing.tmpDir(.{}), .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
        s.root = try s.tmp.dir.realpathAlloc(s.arena.allocator(), ".");
        return s;
    }

    fn deinit(s: *Scratch) void {
        s.tmp.cleanup();
        s.arena.deinit();
    }

    fn path(s: *Scratch, name: []const u8) ![]const u8 {
        return std.fs.path.join(s.arena.allocator(), &.{ s.root, name });
    }

    /// The archive of `arch` at `<root>/<arch>.tar`.
    fn archive(s: *Scratch, arch: []const u8) ![]const u8 {
        const a = s.arena.allocator();
        const name = try std.fmt.allocPrint(a, "{s}.tar", .{arch});
        try s.tmp.dir.writeFile(name, try lt.tarOf(a, try (try lt.Parts.of(a, arch, if (std.mem.eql(u8, arch, "arm64")) "v8" else null)).files(a)));
        return s.path(name);
    }

    fn cli(s: *Scratch, archives: []const []const u8) !cmd.Cli {
        return .{ .version = "1.2.3", .repository = "ghcr.io/komira-ai/mopm", .repo = "komira-ai/mopm", .username = "bot", .archives = archives, .work = try s.path("work"), .summary = try s.path("summary.md") };
    }

    fn registry(s: *Scratch) !Registry {
        return .{ .blobs = try s.path("work/layout/blobs/sha256"), .calls = std.ArrayList([]const u8).init(s.arena.allocator()) };
    }
};

fn runWith(s: *Scratch, r: *Registry, cli: cmd.Cli, token: []const u8) !layout.Result([]const u8) {
    return cmd.run(s.arena.allocator(), cli, token, .{ .ctx = r, .runFn = Registry.run }, .{ .ctx = r, .waitFn = Registry.wait });
}

test "the command: one layout of both archives named by the version, amd64 first, pushed from it, and the summary appended" {
    var s = try Scratch.init();
    defer s.deinit();
    const a = s.arena.allocator();
    // The arm64 archive first: the index and the summary still list amd64 first.
    const cli = try s.cli(&.{ try s.archive("arm64"), try s.archive("amd64") });
    try s.tmp.dir.writeFile("summary.md", "earlier steps\n");
    var r = try s.registry();
    const text = (try runWith(&s, &r, cli, "the-token")).ok;
    const summary = try s.tmp.dir.readFileAlloc(a, "summary.md", 1 << 20);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "earlier steps\n", text }), summary);
    const amd = try layout.sha256Hex(a, (try lt.Parts.of(a, "amd64", null)).manifest);
    const arm = try layout.sha256Hex(a, (try lt.Parts.of(a, "arm64", "v8")).manifest);
    const amd_at = std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "| linux/amd64 | `sha256:{s}` |", .{amd})).?;
    const arm_at = std.mem.indexOf(u8, text, try std.fmt.allocPrint(a, "| linux/arm64 | `sha256:{s}` |", .{arm})).?;
    try std.testing.expect(amd_at < arm_at);
    const index_json = try s.tmp.dir.readFileAlloc(a, "work/layout/index.json", 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, index_json, "\"org.opencontainers.image.ref.name\":\"1.2.3\"") != null);
    const want_copy = try std.fmt.allocPrint(a, "skopeo copy --all --preserve-digests --authfile {s}/work/auth.json oci:{s}/work/layout:1.2.3 docker://ghcr.io/komira-ai/mopm:1.2.3", .{ s.root, s.root });
    var copied = false;
    for (r.calls.items) |l| {
        if (std.mem.eql(u8, l, want_copy)) copied = true;
    }
    try std.testing.expect(copied);
}

test "the command stops: no token, an archive missing or refused, not one image per architecture, a push refused; the summary is untouched" {
    var s = try Scratch.init();
    defer s.deinit();
    const a = s.arena.allocator();
    const amd = try s.archive("amd64");
    const arm = try s.archive("arm64");
    var r = try s.registry();
    try std.testing.expectEqualStrings("GH_TOKEN is not set: the registry credential (the job's own token)", (try runWith(&s, &r, try s.cli(&.{ amd, arm }), "")).bad);
    try std.testing.expectEqual(@as(usize, 0), r.calls.items.len);
    const gone = try s.path("gone.tar");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: FileNotFound", .{gone}), (try runWith(&s, &r, try s.cli(&.{ amd, gone }), "t")).bad);
    try s.tmp.dir.writeFile("empty.tar", try lt.tarOf(a, &.{}));
    const empty = try s.path("empty.tar");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: no index.json", .{empty}), (try runWith(&s, &r, try s.cli(&.{ amd, empty }), "t")).bad);
    try std.testing.expectEqualStrings("the images are not exactly one linux/amd64 and one linux/arm64", (try runWith(&s, &r, try s.cli(&.{amd}), "t")).bad);
    try std.testing.expectEqualStrings("two images for linux/amd64", (try runWith(&s, &r, try s.cli(&.{ amd, amd }), "t")).bad);
    try std.testing.expectEqual(@as(usize, 0), r.calls.items.len);
    r.copy_fails = true;
    try std.testing.expectEqualStrings("push ghcr.io/komira-ai/mopm:1.2.3: denied: permission_denied: write_package", (try runWith(&s, &r, try s.cli(&.{ amd, arm }), "t")).bad);
    try std.testing.expectError(error.FileNotFound, s.tmp.dir.access("summary.md", .{}));
}

test "parseArgs: every flag, --archive repeated, skopeo and gh defaulted; an unknown flag, a flag without its value and each missing flag refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = [_][]const u8{ "--version", "1.2.3", "--repository", "ghcr.io/o/r", "--repo", "o/r", "--username", "u", "--archive", "x.tar", "--archive", "y.tar", "--work", "w", "--summary", "s.md" };
    const cli = (try cmd.parseArgs(a, &full)).?;
    try std.testing.expectEqualStrings("1.2.3", cli.version);
    try std.testing.expectEqualStrings("ghcr.io/o/r", cli.repository);
    try std.testing.expectEqualStrings("o/r", cli.repo);
    try std.testing.expectEqualStrings("u", cli.username);
    try std.testing.expectEqual(@as(usize, 2), cli.archives.len);
    try std.testing.expectEqualStrings("y.tar", cli.archives[1]);
    try std.testing.expectEqualStrings("w", cli.work);
    try std.testing.expectEqualStrings("s.md", cli.summary);
    try std.testing.expectEqualStrings("skopeo", cli.skopeo);
    try std.testing.expectEqualStrings("gh", cli.gh);
    const tools = (try cmd.parseArgs(a, &(full ++ [_][]const u8{ "--skopeo", "/s", "--gh", "/g" }))).?;
    try std.testing.expectEqualStrings("/s", tools.skopeo);
    try std.testing.expectEqualStrings("/g", tools.gh);
    try std.testing.expect(try cmd.parseArgs(a, &(full ++ [_][]const u8{ "--token", "t" })) == null);
    try std.testing.expect(try cmd.parseArgs(a, &(full ++ [_][]const u8{"--gh"})) == null);
    var i: usize = 0;
    while (i < full.len) : (i += 2) {
        // Without one --archive the other remains; every other flag is required.
        const without = try std.mem.concat(a, []const u8, &.{ full[0..i], full[i + 2 ..] });
        if (i == 8 or i == 10) {
            try std.testing.expect(try cmd.parseArgs(a, without) != null);
            continue;
        }
        try std.testing.expect(try cmd.parseArgs(a, without) == null);
    }
    try std.testing.expect(try cmd.parseArgs(a, &.{ "--version", "1.2.3", "--repository", "r", "--repo", "o/r", "--username", "u", "--work", "w", "--summary", "s" }) == null);
}

test "parseArgs: --auth and --same-as are not flags of the push (it signs in to ghcr.io with GH_TOKEN only): refused, whatever their value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_][]const u8{ "--version", "1.2.3", "--repository", "ghcr.io/o/r", "--repo", "o/r", "--username", "u", "--archive", "x.tar", "--work", "w", "--summary", "s.md" };
    try std.testing.expect(try cmd.parseArgs(a, &base) != null);
    inline for ([_][2][]const u8{ .{ "--auth", "ghcr" }, .{ "--auth", "docker-hub" }, .{ "--same-as", "ghcr.io/o/r" } }) |extra| {
        try std.testing.expect(try cmd.parseArgs(a, &(base ++ extra)) == null);
    }
}
