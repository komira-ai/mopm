//! The previous release (v0.0.104, d0b9020) and this code, each way. Publishing runs in one process: no socket, no child process.
//! Signing in, the previous release's side (three of the last four tests), runs its `login` as a program, because that function is private to its file and
//! reaches only the real network and the real standard streams: `:prev_mopm_account` (tests/compat/prev_account.zig) calls the
//! release's `main` unchanged, against the fake registry or a stand-in on a loopback port picked by the system.
//!
//! The previous release's command line and registry are its own code, byte for byte: the files that the live tree still holds
//! unchanged are read from there, the others are vendored under tests/compat/v0.0.104 (README.md there), and BUCK lays both out as
//! the release did. They are built as the modules `prev_cli` (the `Publisher` of src/cli/group_publish.zig at the tag, with the files it needs) and `prev_fake` (the
//! fake registry's handler, registry/fake at the tag). The current ones are `cli_publish` and `fake_fixture`. Every test first
//! checks that each of these files still hashes to its line of SHA256SUMS, so a run that passes ran the released bytes.
//!
//! What the two clients send is also written down: the bodies of the create and commit requests of one set, for each client, are
//! files under service/api/test/fixtures (released-client-v0.0.104/ and new-client/) that this test holds byte for byte to what the
//! clients send, and that the registry's TypeScript tests replay, so both registries are held to the same requests.
//!
//! The set: three packages at 1.0.0, `alpha` with a readme of quotes, backslashes and non-ASCII text, `beta` with an empty readme,
//! `gamma` with none. The previous release knows only flat names (`alpha`, plan.json version 1, `/api/v1`); the current client
//! and registry know full names (`example/alpha`, plan.json version 2, `/api/v2`). The previous client therefore publishes to the
//! current registry's version 1 routes, which still serve flat names; the current client sends everything to `/api/v2`, which the
//! previous registry does not have (it answers `route_not_found`), so the current client cannot publish to it, and says so.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const gp = @import("cli_publish");
const old = @import("prev_cli");
const fixture = @import("fake_fixture");
const prev = @import("prev_fake");
const inproc = @import("inproc_world.zig");
const h = @import("harness.zig");
const v2 = core.registry_v2;

/// The current client and registry; the current client and the previous registry; the previous client and the current registry.
const NewNew = inproc.Wire(gp.Net, fixture.Fx, fixture.Reply);
const NewOld = inproc.Wire(gp.Net, prev.Fx, prev.Reply);
const OldNew = inproc.Wire(old.Net, fixture.Fx, fixture.Reply);

const NewClient = inproc.Client(gp);
const contains = inproc.contains;
const expectContains = inproc.expectContains;

/// The names of the previous release, and the full names of the current one.
const names: []const []const u8 = &.{ "alpha", "beta", "gamma" };
const full_names: []const []const u8 = &.{ inproc.namespace ++ "/alpha", inproc.namespace ++ "/beta", inproc.namespace ++ "/gamma" };
const readmes: []const ?[]const u8 = &.{ "# Alpha \"quoted\"\nline \u{e9} \u{65e5}\u{672c} \u{1f600} \\ end\n", "", null };
/// The previous fake registry refuses an empty readme (a text of 0 bytes is "empty or too long" to it, registry/fake/groups.zig at the
/// tag; the hosted registry took it), so the set it is given has none: `beta` has no readme and `gamma` a short one.
const readmes_nonempty: []const ?[]const u8 = &.{ readmes[0], null, "# gamma\nshort\n" };
const big_count = 100;
const big_readme_len = 65536;

const snapshot = "tests/compat/v0.0.104";
const goldens = "service/api/test/fixtures";

/// The repository root: BUILDRULES_TEST_WORK (the target's `data`) in the Buck2 build, else the current directory (the repository
/// root, `zig test` as lint.yml runs it).
fn rootDir() !std.fs.Dir {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.process.getEnvVarOwned(std.testing.allocator, "BUILDRULES_TEST_WORK") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return std.fs.cwd().openDir(".", .{}),
        else => return err,
    };
    defer std.testing.allocator.free(path);
    @memcpy(buf[0..path.len], path);
    return std.fs.cwd().openDir(buf[0..path.len], .{});
}

fn readRooted(a: Allocator, rel: []const u8) ![]u8 {
    var root = try rootDir();
    defer root.close();
    return root.readFileAlloc(a, rel, 1 << 24);
}

fn sha256Of(a: Allocator, bytes: []const u8) ![]const u8 {
    return inproc.sha256Hex(a, bytes);
}

/// Every line of `dir`'s `sums` ("<sha256>  <path relative to dir>") names a file that hashes to it, and every file under
/// `dir/<vendored>/fake` and `dir/<vendored>/cli` has a line: the code the modules are built from is the released code, unedited.
/// A path outside `vendored` is a file of the live tree that the release had byte for byte; if it changes, the first problem
/// names it, and that is the moment to vendor the released copy. Null when all of this holds; otherwise the first problem.
fn snapshotProblem(a: Allocator, dir: std.fs.Dir, sums: []const u8, vendored: []const u8) !?[]const u8 {
    const text = dir.readFileAlloc(a, sums, 1 << 20) catch |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ sums, @errorName(e) });
    var lines = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line.len <= 66 or !std.mem.eql(u8, line[64..66], "  ")) return try std.fmt.allocPrint(a, "not a SHA256SUMS line: {s}", .{line});
        const rel = line[66..];
        const bytes = dir.readFileAlloc(a, rel, 1 << 24) catch |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, @errorName(e) });
        if (!std.mem.eql(u8, line[0..64], try sha256Of(a, bytes))) return try std.fmt.allocPrint(a, "{s} does not hash to its line", .{rel});
        try lines.append(rel);
    }
    for ([_][]const u8{ "fake", "cli" }) |sub| {
        const sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ vendored, sub });
        var sub_dir = dir.openDir(sub_path, .{ .iterate = true }) catch |e| return try std.fmt.allocPrint(a, "{s}/: {s}", .{ sub_path, @errorName(e) });
        defer sub_dir.close();
        var walk = sub_dir.iterate();
        while (try walk.next()) |entry| {
            const rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ sub_path, entry.name });
            var listed = false;
            for (lines.items) |l| listed = listed or std.mem.eql(u8, l, rel);
            if (!listed) return try std.fmt.allocPrint(a, "not in SHA256SUMS: {s}", .{rel});
        }
    }
    return null;
}

/// The files of the previous release pass `snapshotProblem`; the test fails with the problem otherwise.
fn verifySnapshot(a: Allocator) !void {
    var root = try rootDir();
    defer root.close();
    const problem = try snapshotProblem(a, root, snapshot ++ "/SHA256SUMS", snapshot);
    try std.testing.expectEqual(@as(?[]const u8, null), problem);
}

test "a snapshot with an edited, an unlisted or a missing file is refused, naming it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = "pub const x = 1;\n";
    const sums = try std.fmt.allocPrint(a, "{s}  v/fake/x.zig\n{s}  live/y.zig\n", .{ try sha256Of(a, body), try sha256Of(a, body) });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("v/fake");
    try tmp.dir.makePath("v/cli");
    try tmp.dir.makePath("live");
    try tmp.dir.writeFile("SHA256SUMS", sums);
    try tmp.dir.writeFile("v/fake/x.zig", body);
    try tmp.dir.writeFile("live/y.zig", body);
    try std.testing.expectEqual(@as(?[]const u8, null), try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v"));
    try tmp.dir.writeFile("v/fake/x.zig", "pub const x = 2;\n");
    try std.testing.expectEqualStrings("v/fake/x.zig does not hash to its line", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v")).?);
    try tmp.dir.writeFile("v/fake/x.zig", body);
    try tmp.dir.writeFile("live/y.zig", "pub const y = 2;\n");
    try std.testing.expectEqualStrings("live/y.zig does not hash to its line", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v")).?);
    try tmp.dir.writeFile("live/y.zig", body);
    try tmp.dir.writeFile("v/cli/extra.zig", body);
    try std.testing.expectEqualStrings("not in SHA256SUMS: v/cli/extra.zig", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v")).?);
    try tmp.dir.deleteFile("v/cli/extra.zig");
    try tmp.dir.deleteFile("v/fake/x.zig");
    try std.testing.expectEqualStrings("v/fake/x.zig: FileNotFound", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v")).?);
}

fn golden(a: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return readRooted(a, try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ goldens, dir, name }));
}

/// The first create request (`POST <api>/groups`, `api` being `/api/v1` or `/api/v2`) and the last commit request a run sent.
fn createOf(seen: []const inproc.Seen, api: []const u8) ?inproc.Seen {
    for (seen) |s| {
        if (s.method == .POST and std.mem.startsWith(u8, s.path, api) and std.mem.eql(u8, s.path[api.len..], "/groups")) return s;
    }
    return null;
}

fn commitOf(seen: []const inproc.Seen) ?inproc.Seen {
    var i = seen.len;
    while (i > 0) {
        i -= 1;
        const s = seen[i];
        if (s.method == .POST and std.mem.endsWith(u8, s.path, "/commit")) return s;
    }
    return null;
}

/// What a run of the previous client did.
const OldRan = struct { result: ?old.Result, err: []const u8, from: usize };

/// The previous release's command between the check of the plan and the end (its `command` of src/cli/group_publish.zig): the
/// plan is checked, then the `Publisher` runs. A plan refused by the check ends the run with a null result before any request.
fn runOld(w: *OldNew, dir: std.fs.Dir) !OldRan {
    const a = w.a;
    const from = w.seen.items.len;
    const planned = try old.checkedPlan(a, dir, "staged", false);
    const console = try a.create(old.Console);
    console.* = old.Console.init(a, null);
    const checked = switch (planned) {
        .ok => |c| c,
        .bad => |why| return .{ .result = null, .err = why, .from = from },
    };
    var p = old.Publisher{
        .arena = a,
        .net = w.net(),
        .console = console,
        .dir = dir,
        .plan = checked.plan,
        .commit_body = checked.commit_body.?,
        .api_url = inproc.api_url,
        .token = w.token,
        .wait_secs = 120,
        .state = .{ .registry = inproc.api_url, .plan_sha256 = checked.plan.sha256 },
    };
    const result = p.run();
    return .{ .result = result, .err = console.err.items, .from = from };
}

/// Every member of `members` is published at 1.0.0.
fn expectPublished(w: anytype, members: []const []const u8) !void {
    for (members) |name| {
        const r = try w.get(try std.fmt.allocPrint(w.a, "{s}/packages/{s}/1.0.0", .{ w.apiPath(), name }));
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expectEqualStrings("published", inproc.stringKey(r.value, "state") orelse "(none)");
    }
}

test "the vendored snapshot of the previous release hashes to its SHA256SUMS" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try verifySnapshot(arena_state.allocator());
}

test "the previous client publishes to this registry what the current client publishes there as objects, and sends the bodies written in the fixtures" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try inproc.stageNamed(a, dir.dir, names, "1.0.0", readmes);

    // The previous client, inline as it always sent them, to this registry's version 1 routes.
    var from_old: OldNew = undefined;
    try OldNew.open(a, &from_old, names);
    defer from_old.close();
    const r_old = try runOld(&from_old, dir.dir);
    try std.testing.expectEqual(@as(?old.Result, .published), r_old.result);
    try expectPublished(&from_old, names);
    try std.testing.expectEqualStrings(readmes[0].?, (try from_old.versionReadme("alpha", "1.0.0")).?);
    try std.testing.expectEqualStrings("", (try from_old.versionReadme("beta", "1.0.0")).?);
    try std.testing.expect((try from_old.versionReadme("gamma", "1.0.0")) == null);
    try std.testing.expectEqualStrings(readmes[0].?, (try from_old.packageReadme("alpha")).?);

    // The current client, full names and readmes as objects, to another instance of this registry (it lists the capability).
    var dir2 = std.testing.tmpDir(.{});
    defer dir2.cleanup();
    try inproc.stageNamed(a, dir2.dir, full_names, "1.0.0", readmes);
    var from_new: NewNew = undefined;
    try NewNew.open(a, &from_new, full_names);
    defer from_new.close();
    const r_new = try NewClient.run(&from_new, dir2.dir, false);
    try std.testing.expectEqual(@as(?gp.Result, .published), r_new.result);
    try expectPublished(&from_new, full_names);
    // The objects form: the alpha readme travels as an object, the empty one inline.
    try expectContains(commitOf(from_new.seen.items).?.body, "\"readme\":{\"sha256\":\"");
    try expectContains(commitOf(from_new.seen.items).?.body, "\"readme\":\"\"");

    // The two registries serve the same readmes for every member. The index record and the channel file differ by design (a flat name in
    // index version 1 and the flat channel, a full name in index version 2 and the channel of its namespace), and so do the bytes each
    // client staged (they carry the member's name): each record names its member and the sha256 of the bytes its client uploaded, and
    // each channel serves those bytes.
    for (names, full_names) |name, full| {
        const x = try inproc.servedFacts(&from_old, name, "1.0.0");
        const y = try inproc.servedFacts(&from_new, full, "1.0.0");
        try std.testing.expectEqualStrings(x[0], y[0]);
        try std.testing.expectEqualStrings(x[1], y[1]);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "the bytes of {s} 1.0.0", .{name}), x[3]);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "the bytes of {s} 1.0.0", .{full}), y[3]);
        try expectContains(x[2], try std.fmt.allocPrint(a, "\"name\":\"{s}\"", .{name}));
        try expectContains(y[2], try std.fmt.allocPrint(a, "\"name\":\"{s}\"", .{full}));
        try expectContains(x[2], try sha256Of(a, x[3]));
        try expectContains(y[2], try sha256Of(a, y[3]));
        try expectContains(x[2], "\"v\":1");
        try expectContains(y[2], "\"v\":2");
    }

    // The requests of each client are the ones the fixtures hold (which the TypeScript registry replays).
    try std.testing.expectEqualStrings(try golden(a, "released-client-v0.0.104", "create.json"), createOf(from_old.seen.items, "/api/v1").?.body);
    try std.testing.expectEqualStrings(try golden(a, "released-client-v0.0.104", "commit.json"), commitOf(from_old.seen.items).?.body);
    try std.testing.expectEqualStrings(try golden(a, "new-client", "create.json"), createOf(from_new.seen.items, "/api/v2").?.body);
    try std.testing.expectEqualStrings(try golden(a, "new-client", "commit.json"), commitOf(from_new.seen.items).?.body);
}

test "the previous client refuses an oversized set before any request, as it always did, whatever this registry takes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    var w: OldNew = undefined;
    try OldNew.open(a, &w, try inproc.namesOf(a, "rdb", big_count));
    defer w.close();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try inproc.stageSet(a, dir.dir, "rdb", "1.0.0", try inproc.bigTexts(a, "rdb", big_count, big_readme_len));

    const r = try runOld(&w, dir.dir);
    try std.testing.expectEqual(@as(?old.Result, null), r.result);
    try expectContains(r.err, "the commit request of the 100 members to upload is ");
    try expectContains(r.err, "Shorten them or publish fewer packages in one group");
    try expectContains(r.err, "nothing was sent");
    try std.testing.expectEqual(@as(usize, 0), w.seen.items.len);
}

test "the current client cannot publish to the previous registry: it sends everything to /api/v2, which that registry does not serve, and nothing is uploaded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    // The previous registry holds the flat packages of the same names; the current client asks for full names.
    var w: NewOld = undefined;
    try NewOld.open(a, &w, names);
    defer w.close();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try inproc.stageNamed(a, dir.dir, full_names, "1.0.0", readmes_nonempty);

    const r = try NewClient.run(&w, dir.dir, false);
    try std.testing.expectEqual(@as(?gp.Result, .no_group_publish), r.result);
    try expectContains(r.err, "the registry at " ++ inproc.api_v2_url ++ " has no group publish (POST /groups answered HTTP 404); nothing was uploaded\n");

    // Two requests: the read of /api/v2/health (no features: it answers route_not_found) and the create, which answers the same. No upload, no commit.
    try std.testing.expectEqual(@as(usize, 2), w.seen.items.len - r.from);
    try std.testing.expectEqual(std.http.Method.GET, w.seen.items[r.from].method);
    try std.testing.expectEqualStrings("/api/v2/health", w.seen.items[r.from].path);
    try std.testing.expectEqual(std.http.Method.POST, w.seen.items[r.from + 1].method);
    try std.testing.expectEqualStrings("/api/v2/groups", w.seen.items[r.from + 1].path);
    try std.testing.expectEqual(@as(usize, 0), w.seenCount(.PUT, r.from, ""));
    try std.testing.expect(commitOf(w.seen.items) == null);
    const health = try w.get("/api/v2/health");
    try std.testing.expectEqual(@as(u16, 404), health.status);
    try expectContains(health.body, "route_not_found");
    // The previous registry published nothing: none of the flat packages has a version.
    for (names) |name| {
        const v = try w.get(try std.fmt.allocPrint(a, "/api/v1/packages/{s}/1.0.0", .{name}));
        try std.testing.expectEqual(@as(u16, 404), v.status);
    }

    // What the current client sent the previous registry is what it sends the current one with readme objects switched off: the
    // create request carries no readme.
    const create = createOf(w.seen.items, "/api/v2").?;
    try std.testing.expect(!contains(create.body, "\"readme\""));
    var dir2 = std.testing.tmpDir(.{});
    defer dir2.cleanup();
    try inproc.stageNamed(a, dir2.dir, full_names, "1.0.0", readmes_nonempty);
    var same: NewNew = undefined;
    try NewNew.open(a, &same, full_names);
    defer same.close();
    _ = try same.fx.call(.POST, "/_fake/readme_objects", "{\"enabled\":false}", null);
    const r2 = try NewClient.run(&same, dir2.dir, false);
    try std.testing.expectEqual(@as(?gp.Result, .published), r2.result);
    try std.testing.expectEqualStrings(createOf(same.seen.items, "/api/v2").?.body, create.body);
    try expectContains(commitOf(same.seen.items).?.body, "\"readme\":\"# Alpha");
    try expectContains(commitOf(same.seen.items).?.body, "\"readme\":\"# gamma");
    try expectPublished(&same, full_names);
}

test "the current client refuses an oversized set after the read of /health alone when the previous registry is the one it publishes to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    var w: NewOld = undefined;
    try NewOld.open(a, &w, try inproc.namesOf(a, "rdb", big_count));
    defer w.close();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const members = try inproc.namesOf(a, inproc.namespace ++ "/rdb", big_count);
    try inproc.stageNamed(a, dir.dir, members, "1.0.0", try inproc.bigTexts(a, inproc.namespace ++ "/rdb", big_count, big_readme_len));

    const r = try NewClient.run(&w, dir.dir, false);
    try std.testing.expectEqual(@as(?gp.Result, null), r.result);
    try expectContains(r.err, "the commit request of the 100 members to upload is ");
    try expectContains(r.err, "the registry does not take readmes as objects");
    // Only the read of /api/v2/health: no create, no upload, no commit, no state.json.
    try std.testing.expectEqual(@as(usize, 1), w.seen.items.len - r.from);
    try std.testing.expectEqualStrings("/api/v2/health", w.seen.items[r.from].path);
    try std.testing.expect(!inproc.fileExists(dir.dir, "state.json"));
}

// ---------------------------------------------------------------------------
// Signing in (docs/design/central-login-and-notifications.md, section 7, "The cross-version test")
// ---------------------------------------------------------------------------

/// The body the previous release's `login` starts with (its registry_cmd.zig writes `{"client":"mopm <version>"}`): no `sign_in`.
const prev_start_body = "{\"client\":\"mopm " ++ "0.0.104" ++ "\"}";
const day: i64 = 24 * 60 * 60;

/// The previous release's `login`, started: the program and the first line it printed.
const PrevLogin = struct { child: std.process.Child, first: []const u8 };
/// How the previous release's `login` ended: its exit status, the rest of its standard output, and its standard error.
const PrevRan = struct { code: u8, out: []const u8, err: []const u8 };

/// Starts the previous release's `mopm login --registry <base> --config-dir <conf>` and reads the line that names the code.
fn startPrevLogin(a: Allocator, base: []const u8, conf: []const u8) !PrevLogin {
    const exe = try h.toolPath(a, "PREV_MOPM_ACCOUNT");
    const argv = try a.dupe([]const u8, &.{ exe, "login", "--registry", base, "--config-dir", conf });
    var child = std.process.Child.init(argv, a);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    return .{ .child = child, .first = try h.readLine(a, child.stdout.?) };
}

fn finishPrevLogin(a: Allocator, login: *PrevLogin) !PrevRan {
    const out = try login.child.stdout.?.reader().readAllAlloc(a, 1 << 20);
    const err = try login.child.stderr.?.reader().readAllAlloc(a, 1 << 20);
    const term = try login.child.wait();
    return .{ .code = switch (term) {
        .Exited => |c| c,
        else => 255,
    }, .out = out, .err = err };
}

/// The code in the previous release's first line when it is `To log in to beta, open <uri> and enter the code <code>`, else null.
fn promptCode(line: []const u8, uri: []const u8) ?[]const u8 {
    const head = "To log in to beta, open ";
    const mid = " and enter the code ";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const rest = line[head.len..];
    if (!std.mem.startsWith(u8, rest, uri) or !std.mem.startsWith(u8, rest[uri.len..], mid)) return null;
    const code = rest[uri.len + mid.len ..];
    return if (code.len == 0) null else code;
}

/// The members of the JSON object `v`, sorted and joined with commas.
fn keysOf(a: Allocator, v: std.json.Value) ![]const u8 {
    if (v != .object) return "(not an object)";
    const keys = try a.dupe([]const u8, v.object.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(a, ",", keys);
}

/// Whether the fake registry at `fake.base` runs GitHub's flow for a start with `start_body`, as the previous release reads it: the
/// start answers the five members it reads, with GitHub's approval page (`<base>/device`) and its ten minutes; GitHub's approval of the
/// code by the account `alice` is taken; and the poll then answers `approved` with the six members of today's answer, a session of
/// `alice`. Null when all of this holds, else the first difference. The device row it opens is left approved.
fn githubFlowProblem(a: Allocator, fake: h.Fake, start_body: []const u8) !?[]const u8 {
    const started = try h.request(a, "POST", fake.base, "/api/v1/auth/device", start_body, null);
    if (started.status != 200) return try h.fmt(a, "the start answered HTTP {d}: {s}", .{ started.status, started.body });
    const start = try h.parseJson(a, started.body);
    const start_keys = try keysOf(a, start);
    if (!std.mem.eql(u8, start_keys, "device_code,expires_in,interval,user_code,verification_uri")) return try h.fmt(a, "the start answered the members {s}", .{start_keys});
    const uri = h.jsonString(start, "verification_uri") orelse "(not a string)";
    const github_page = try h.fmt(a, "{s}/device", .{fake.base});
    if (!std.mem.eql(u8, uri, github_page)) return try h.fmt(a, "verification_uri is {s}, not GitHub's {s}", .{ uri, github_page });
    const expires_in = start.object.get("expires_in").?;
    if (expires_in != .integer or expires_in.integer != 600) return try h.fmt(a, "expires_in is not GitHub's 600: {s}", .{started.body});

    const approve = try h.fmt(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"alice\"}}", .{h.jsonString(start, "user_code") orelse ""});
    const approved = try h.request(a, "POST", fake.base, "/_fake/device", approve, null);
    if (approved.status != 200) return try h.fmt(a, "GitHub's approval of the code was refused: {s}", .{approved.body});

    const poll_body = try h.fmt(a, "{{\"device_code\":\"{s}\"}}", .{h.jsonString(start, "device_code") orelse ""});
    const polled = try h.request(a, "POST", fake.base, "/api/v1/auth/device/poll", poll_body, null);
    if (polled.status != 200) return try h.fmt(a, "the poll answered HTTP {d}: {s}", .{ polled.status, polled.body });
    const poll = try h.parseJson(a, polled.body);
    const poll_keys = try keysOf(a, poll);
    if (!std.mem.eql(u8, poll_keys, "expires_at,fresh_until,handle,status,token,token_kind")) return try h.fmt(a, "the poll answered the members {s}", .{poll_keys});
    for ([_][2][]const u8{ .{ "status", "approved" }, .{ "token_kind", "session" }, .{ "handle", "alice" } }) |kv| {
        const got = h.jsonString(poll, kv[0]) orelse "(not a string)";
        if (!std.mem.eql(u8, got, kv[1])) return try h.fmt(a, "the poll's {s} is {s}, not {s}", .{ kv[0], got, kv[1] });
    }
    return null;
}

/// The session `token` of the fake registry at `fake.base` is GitHub's: it names `alice` on `/me` until 30 days have passed (the login
/// service's sessions last 14), and is refused as expired after. Moves the fake's clock past those 30 days.
fn expectGithubSession(a: Allocator, fake: h.Fake, token: []const u8) !void {
    for ([_]i64{ 0, 30 * day - 60 }) |advance| {
        _ = try fake.control(a, "/clock", try h.fmt(a, "{{\"advance_seconds\":{d}}}", .{advance}));
        const me = try h.request(a, "GET", fake.base, "/api/v1/me", null, token);
        try std.testing.expectEqual(@as(u16, 200), me.status);
        try std.testing.expectEqualStrings("alice", h.jsonString(try h.parseJson(a, me.body), "handle") orelse "(none)");
    }
    _ = try fake.control(a, "/clock", "{\"advance_seconds\":120}");
    const late = try h.request(a, "GET", fake.base, "/api/v1/me", null, token);
    try std.testing.expectEqual(@as(u16, 401), late.status);
    try expectContains(late.body, "token_expired");
}

test "the previous release signs in through GitHub against a registry whose stage has central_sign_in on, and gets the approved reply it decodes today" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try h.tmpPath(a, &tmp);
    const fake_exe = try h.toolPath(a, "MOPM_FAKE_REGISTRY");

    // The stage as it is today (central_sign_in off), then with central_sign_in on: the release sees the same registry.
    for ([_][]const u8{ "{\"sign_in\":false}", "{\"sign_in\":true}" }, [_][]const u8{ "off", "on" }) |central, name| {
        var fake = try h.Fake.start(a, fake_exe, try h.join(a, &.{ work, name, "fake" }));
        defer fake.close();
        _ = try fake.control(a, "/central", central);

        // The registry's answers to the release's own start body are GitHub's flow, member for member.
        try std.testing.expectEqualStrings("(no difference)", (try githubFlowProblem(a, fake, prev_start_body)) orelse "(no difference)");

        // The release's `login`, as a person runs it: it prints GitHub's page and a code; the person approves the code at GitHub.
        const conf = try h.join(a, &.{ work, name, "conf" });
        var login = try startPrevLogin(a, fake.base, conf);
        const code = promptCode(login.first, try h.fmt(a, "{s}/device", .{fake.base})) orelse {
            // Not GitHub's page, or no code: nothing to approve, so stop the program rather than let it poll out its ten minutes.
            _ = login.child.kill() catch {};
            std.debug.print("the first line of the previous release's login is not GitHub's prompt: {s}\n", .{login.first});
            return error.NotGithubPrompt;
        };
        _ = try fake.control(a, "/device", try h.fmt(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"alice\"}}", .{code}));
        const ran = try finishPrevLogin(a, &login);
        try std.testing.expectEqualStrings("", ran.err);
        try std.testing.expectEqualStrings("Logged in to beta as alice.\n", ran.out);
        try std.testing.expectEqual(@as(u8, 0), ran.code);

        // It stored the session the approved answer carried; that session is GitHub's, 30 days.
        const entry = (try core.credentials.load(a, conf, try fake.api(a))) orelse return error.NoCredentialsStored;
        try std.testing.expectEqualStrings("alice", entry.handle);
        try std.testing.expect(std.mem.startsWith(u8, entry.token, "mopm_"));
        try expectGithubSession(a, fake, entry.token);
    }
}

test "a registry that runs the login service's flow for a start is caught by the check the previous release's sign-in is held to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try h.tmpPath(a, &tmp);
    var fake = try h.Fake.start(a, try h.toolPath(a, "MOPM_FAKE_REGISTRY"), try h.join(a, &.{ work, "fake" }));
    defer fake.close();
    _ = try fake.control(a, "/central", "{\"sign_in\":true}");
    const asks = "{\"client\":\"mopm 0.0.104\",\"sign_in\":[\"login_service\"]}";
    // A start that asks for the login service, on a stage with central_sign_in on, gets its flow: had the registry answered the
    // release's start so, the test above would fail with this difference.
    const want = try h.fmt(a, "verification_uri is {s}/login-service/device, not GitHub's {s}/device", .{ fake.base, fake.base });
    try std.testing.expectEqualStrings(want, (try githubFlowProblem(a, fake, asks)) orelse "(no difference)");
    // With central_sign_in off the same start is GitHub's flow.
    _ = try fake.control(a, "/central", "{\"sign_in\":false}");
    try std.testing.expectEqualStrings("(no difference)", (try githubFlowProblem(a, fake, asks)) orelse "(no difference)");
}

/// A stand-in for a later registry that denies every login with a `reason`: its config.json (naming itself), a start of GitHub's
/// shape (user code `ABCD-1234`, interval 1 second), and `poll_body` to every poll. Served on a loopback port from a thread until
/// `stop`.
const Denier = struct {
    server: std.net.Server,
    base: []const u8,
    poll_body: []const u8,
    polls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    /// `a` must outlive `stop`.
    fn start(a: Allocator, poll_body: []const u8) !*Denier {
        const addr = try std.net.Address.parseIp("127.0.0.1", 0);
        const d = try a.create(Denier);
        d.* = .{ .server = try addr.listen(.{ .reuse_address = true }), .base = "", .poll_body = poll_body };
        d.base = try h.fmt(a, "http://127.0.0.1:{d}", .{d.server.listen_address.getPort()});
        d.thread = try std.Thread.spawn(.{}, serve, .{d});
        return d;
    }

    /// Ends the thread (a connection of its own wakes its accept) and closes the port.
    fn stop(d: *Denier) void {
        d.stopping.store(true, .release);
        if (std.net.tcpConnectToAddress(d.server.listen_address)) |c| c.close() else |_| {}
        if (d.thread) |t| t.join();
        d.server.deinit();
    }

    fn serve(d: *Denier) void {
        while (true) {
            const conn = d.server.accept() catch return;
            if (d.stopping.load(.acquire)) {
                conn.stream.close();
                return;
            }
            d.answer(conn) catch {};
            conn.stream.close();
        }
    }

    fn answer(d: *Denier, conn: std.net.Server.Connection) !void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var buf: [8192]u8 = undefined;
        var http = std.http.Server.init(conn, &buf);
        var req = try http.receiveHead();
        // The head lives in `buf`, which reading the body may reuse: keep the target first.
        const target = try a.dupe(u8, req.head.target);
        if (req.head.content_length != null) _ = try (try req.reader()).readAllAlloc(a, 1 << 20);
        var status: std.http.Status = .ok;
        const body = if (std.mem.eql(u8, target, "/index/config.json"))
            try h.fmt(a, "{{\"api_url\":\"{s}/api/v1\",\"api_v2_url\":\"{s}/api/v2\",\"channel_url\":\"{s}/channel/\",\"index_version\":1,\"index_versions\":[1,2],\"min_cli_version\":\"0.0.1\",\"read_only\":false,\"stage\":\"beta\"}}", .{ d.base, d.base, d.base })
        else if (req.head.method == .POST and std.mem.eql(u8, target, "/api/v1/auth/device"))
            try h.fmt(a, "{{\"device_code\":\"0123456789abcdef0123\",\"user_code\":\"ABCD-1234\",\"verification_uri\":\"{s}/device\",\"expires_in\":600,\"interval\":1}}", .{d.base})
        else if (req.head.method == .POST and std.mem.eql(u8, target, "/api/v1/auth/device/poll")) blk: {
            _ = d.polls.fetchAdd(1, .seq_cst);
            break :blk d.poll_body;
        } else blk: {
            status = .not_found;
            break :blk "{\"error\":\"route_not_found\"}";
        };
        try req.respond(body, .{ .status = status, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
    }
};

test "the previous release, given a denied with a reason it does not know, prints 'the login was denied' and exits 1" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try h.tmpPath(a, &tmp);

    // The release reads no `reason`: every one is unknown to it. Today's (`github_denied`, `two_factor_required`), the login service's
    // (`login_denied`, `login_unavailable`, `github_linked_elsewhere`), the one that retires GitHub sign-in for it (`update_required`),
    // one no release names, and a `reason` that is not a string.
    const reasons = [_][]const u8{
        "\"github_denied\"",
        "\"two_factor_required\"",
        "\"login_denied\"",
        "\"login_unavailable\"",
        "\"github_linked_elsewhere\"",
        "\"update_required\"",
        "\"a_reason_no_release_names\"",
        "{\"code\":7}",
    };
    for (reasons, 0..) |reason, i| {
        const d = try Denier.start(a, try h.fmt(a, "{{\"status\":\"denied\",\"reason\":{s}}}", .{reason}));
        defer d.stop();
        const conf = try h.join(a, &.{ work, try h.fmt(a, "conf{d}", .{i}) });
        var login = try startPrevLogin(a, d.base, conf);
        const ran = try finishPrevLogin(a, &login);
        try std.testing.expectEqualStrings(try h.fmt(a, "To log in to beta, open {s}/device and enter the code ABCD-1234", .{d.base}), login.first);
        try std.testing.expectEqualStrings("mopm: the login was denied\n", ran.err);
        try std.testing.expectEqualStrings("", ran.out);
        try std.testing.expectEqual(@as(u8, 1), ran.code);
        // One poll answered it; nothing was stored.
        try std.testing.expectEqual(@as(u32, 1), d.polls.load(.seq_cst));
        try std.testing.expect((try core.credentials.load(a, conf, try h.fmt(a, "{s}/api/v1", .{d.base}))) == null);
    }
}

test "the current release against the previous fake registry sends sign_in, gets GitHub's flow, and signs in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    var w: NewOld = undefined;
    try NewOld.open(a, &w, names);
    defer w.close();
    const net = w.net();

    // The start a client that can show the login service's flow sends, through this release's request types.
    const started = try v2.sendOnce(v2.StartDeviceLogin, a, net, inproc.api_url, null, .{ .body = .{ .client = "mopm 0.0.0", .sign_in = &.{"login_service"} } });
    try std.testing.expectEqual(@as(u16, 200), started.status);
    try std.testing.expectEqual(@as(usize, 1), w.seen.items.len);
    try std.testing.expectEqualStrings("/api/v1/auth/device", w.seen.items[0].path);
    try std.testing.expectEqualStrings("{\"client\":\"mopm 0.0.0\",\"sign_in\":[\"login_service\"]}", w.seen.items[0].body);

    // The previous registry ignores `sign_in`: GitHub's approval page and its ten minutes.
    const start = try v2.decode(v2.StartDeviceLogin, a, started.body);
    try std.testing.expectEqualStrings(inproc.base ++ "/device", start.verification_uri);
    try std.testing.expectEqual(@as(i64, 600), start.expires_in);

    // Undecided, the poll is pending; approved at GitHub by `alice`, it is approved with a session, no `reason` and no `link`.
    const poll_params = v2.PollDeviceLogin.Params{ .body = .{ .device_code = start.device_code } };
    const waiting = try v2.decode(v2.PollDeviceLogin, a, (try v2.sendOnce(v2.PollDeviceLogin, a, net, inproc.api_url, null, poll_params)).body);
    try std.testing.expectEqual(v2.DevicePollResponseStatus.pending, waiting.status);
    const approve = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"alice\"}}", .{start.user_code});
    try std.testing.expectEqual(@as(u16, 200), (try w.fx.call(.POST, "/_fake/device", approve, null)).status);
    const polled = try v2.sendOnce(v2.PollDeviceLogin, a, net, inproc.api_url, null, poll_params);
    try std.testing.expectEqual(@as(u16, 200), polled.status);
    const state = try v2.decode(v2.PollDeviceLogin, a, polled.body);
    try std.testing.expectEqual(v2.DevicePollResponseStatus.approved, state.status);
    try std.testing.expectEqual(@as(?v2.DevicePollResponseTokenKind, .session), state.token_kind);
    try std.testing.expectEqualStrings("alice", state.handle.?);
    try std.testing.expect(state.reason == null);
    try std.testing.expect(state.link == null);

    // Signed in: the previous registry knows the session as `alice`'s.
    const me = try w.fx.call(.GET, "/api/v1/me", "", state.token.?);
    try std.testing.expectEqual(@as(u16, 200), me.status);
    try std.testing.expectEqualStrings("alice", inproc.stringKey(me.value, "handle") orelse "(none)");
}
