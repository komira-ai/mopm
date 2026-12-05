//! Tests of `mopm stage` (stage_cmd.zig), by behaviour. A workspace is written to a temporary directory; the registry is a
//! stand-in that answers `GET /packages/<namespace>/<name>/<version>` from a table, so the tests need no socket. The real fake
//! registry, over a socket, with `publish --staged` after it, is driven by tests/drivers/stage_test.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const conda = core.conda;
const http = core.http;
const gp = @import("group_publish.zig");
const plan_mod = @import("group_plan.zig");
const stage = @import("stage_cmd.zig");
const Net = gp.Net;
const Console = gp.Console;

pub const api = "http://registry.test/api/v2";
const not_found = "{\"error\":{\"code\":\"version_not_found\",\"message\":\"no such version\",\"hint\":\"\"}}";

/// A registry that answers the version reads of a run from a table; a version it does not list is not found.
pub const Stub = struct {
    pub const Entry = struct { path: []const u8, status: u16, body: []const u8 };

    entries: []const Entry = &.{},
    /// Every URL asked for, and whether any request carried a token.
    asked: std.ArrayList([]const u8),
    token_sent: bool = false,
    broken: bool = false,

    pub fn net(s: *Stub) Net {
        return .{ .ptr = s, .vtable = &.{ .request = request, .sleep = sleep, .now = now } };
    }

    fn request(ptr: *anyopaque, arena: Allocator, _: std.http.Method, url: []const u8, options: http.Options) anyerror!http.Answer {
        const s: *Stub = @ptrCast(@alignCast(ptr));
        try s.asked.append(try arena.dupe(u8, url));
        if (options.token != null) s.token_sent = true;
        if (s.broken) return error.ConnectionRefused;
        for (s.entries) |e| {
            if (std.mem.endsWith(u8, url, e.path)) return .{ .status = e.status, .body = e.body };
        }
        return .{ .status = 404, .body = not_found };
    }

    fn sleep(_: *anyopaque, _: u64) void {}
    fn now(_: *anyopaque) i64 {
        return 0;
    }
};

pub const Fx = struct {
    a: Allocator,
    tmp: std.testing.TmpDir,
    /// The temporary directory, absolute.
    root: []const u8,

    pub fn init(a: Allocator) !Fx {
        const tmp = std.testing.tmpDir(.{});
        return .{ .a = a, .tmp = tmp, .root = try tmp.dir.realpathAlloc(a, ".") };
    }

    pub fn deinit(fx: *Fx) void {
        fx.tmp.cleanup();
    }

    fn path(fx: Fx, rel: []const u8) ![]const u8 {
        return std.fs.path.join(fx.a, &.{ fx.root, rel });
    }

    pub fn put(fx: Fx, rel: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try fx.tmp.dir.makePath(d);
        try fx.tmp.dir.writeFile(rel, bytes);
    }

    fn read(fx: Fx, rel: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(fx.a, rel, 1 << 26);
    }

    pub fn exists(fx: Fx, rel: []const u8) bool {
        fx.tmp.dir.access(rel, .{}) catch return false;
        return true;
    }

    /// A member `name` at `version` in `ws/src/<name>`, with the lines of `[dependencies]`, and its noarch artifact.
    pub fn member(fx: Fx, name: []const u8, version: []const u8, deps: []const u8) !void {
        const manifest = try std.fmt.allocPrint(fx.a, "[package]\nname = \"example/{s}\"\nversion = \"{s}\"\nmojo = [\"1.0.0\"]\n\n[dependencies]\n{s}\n", .{ name, version, deps });
        try fx.put(try std.fmt.allocPrint(fx.a, "ws/src/{s}/mopm.toml", .{name}), manifest);
        try fx.put(try std.fmt.allocPrint(fx.a, "art/noarch/example/{s}.mojoc", .{name}), try std.fmt.allocPrint(fx.a, "the mojoc of {s}", .{name}));
    }

    /// `pkg_x = { path = "../pkg_x", version = "<req>" }`
    fn pathDep(fx: Fx, name: []const u8, req: []const u8) ![]const u8 {
        return std.fmt.allocPrint(fx.a, "\"example/{s}\" = {{ path = \"../{s}\", version = \"{s}\" }}\n", .{ name, name, req });
    }

    pub fn flags(fx: Fx, out: []const u8, packages: []const []const u8) !stage.Flags {
        return .{
            .workspace_root = try fx.path("ws"),
            .packages = packages,
            .artifacts = try fx.path("art"),
            .compiler = "1.0.0",
            .out = try fx.path(out),
            .registry = api,
        };
    }
};

const Ran = struct { code: u8, out: []const u8, err: []const u8 };

pub fn runStage(fx: Fx, stub: *Stub, out: []const u8, packages: []const []const u8) !Ran {
    var console = Console.init(fx.a, null);
    const code = try stage.run(.{ .arena = fx.a, .net = stub.net(), .console = &console, .api_v2_url = api, .flags = try fx.flags(out, packages) });
    return .{ .code = code, .out = console.out.items, .err = console.err.items };
}

pub fn newStub(a: Allocator) Stub {
    return .{ .asked = std.ArrayList([]const u8).init(a) };
}

fn answer(a: Allocator, path: []const u8, status: u16, body: []const u8) ![]const Stub.Entry {
    return a.dupe(Stub.Entry, &.{.{ .path = path, .status = status, .body = body }});
}

fn readPlan(fx: Fx, out: []const u8) !plan_mod.Plan {
    const text = try fx.read(try std.fmt.allocPrint(fx.a, "{s}/plan.json", .{out}));
    const parsed = try plan_mod.parsePlan(fx.a, text);
    try std.testing.expect(parsed == .ok);
    return parsed.ok;
}

fn names(a: Allocator, plan: plan_mod.Plan) ![]const u8 {
    var list = std.ArrayList([]const u8).init(a);
    for (plan.members) |m| try list.append(m.name);
    return std.mem.join(a, ",", list.items);
}

pub fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// One line, so a failing test shows the text that lacked the needle.
pub fn expectContainsText(hay: []const u8, needle: []const u8) !void {
    try std.testing.expectEqualStrings(needle, if (contains(hay, needle)) needle else hay);
}

pub fn arenaTest() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

// ------------------------------------------------------------------------ order

test "a chain is staged in dependency order, whatever the order of the names" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    // The names sort the other way round from the dependencies: pkg_a needs pkg_b, which needs pkg_c.
    try fx.member("pkg_c", "1.0.0", "");
    try fx.member("pkg_b", "1.2.0", try fx.pathDep("pkg_c", "1.0"));
    try fx.member("pkg_a", "0.3.0", try fx.pathDep("pkg_b", "^1.1"));
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "chain", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const plan = try readPlan(fx, "chain");
    try std.testing.expectEqualStrings("example/pkg_c,example/pkg_b,example/pkg_a", try names(a, plan));
    for (plan.members) |m| try std.testing.expectEqual(plan_mod.Action.upload, m.action);
    try std.testing.expect(contains(r.out, "staged 3 members"));
    try std.testing.expect(!stub.token_sent);
    try std.testing.expectEqual(@as(usize, 3), stub.asked.items.len);
    // The stand-in is a registry: it is never slept on, and its clock stands still.
    stub.net().vtable.sleep(&stub, 1);
    try std.testing.expectEqual(@as(i64, 0), stub.net().vtable.now(&stub));
}

test "a diamond is staged with the base first and the top last, the middle by name" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("top", "1.0.0", try std.mem.concat(a, u8, &.{ try fx.pathDep("right", "1"), try fx.pathDep("left", "1") }));
    try fx.member("right", "1.0.0", try fx.pathDep("base", "1"));
    try fx.member("left", "1.0.0", try fx.pathDep("base", "1"));
    try fx.member("base", "1.0.0", "");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "diamond", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/base,example/left,example/right,example/top", try names(a, try readPlan(fx, "diamond")));
}

test "a registry dependency on a member is an edge, and a dev-dependency is not" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "\"example/pkg_b\" = \"^1\"\n");
    try fx.member("pkg_b", "1.4.0", "");
    // pkg_b lists pkg_a as a dev-dependency: that would be a cycle if it counted.
    try fx.put("ws/src/pkg_b/mopm.toml", "[package]\nname = \"example/pkg_b\"\nversion = \"1.4.0\"\nmojo = [\"1.0.0\"]\n\n[dev-dependencies]\n\"example/pkg_a\" = { path = \"../pkg_a\" }\n");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "reg", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/pkg_b,example/pkg_a", try names(a, try readPlan(fx, "reg")));
}

test "naming a package stages it and what it needs, and no more" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    try fx.member("pkg_c", "1.0.0", try fx.pathDep("pkg_b", "1"));
    try fx.member("pkg_d", "1.0.0", "");
    var stub = newStub(a);
    var r = try runStage(fx, &stub, "named", &.{"pkg_b"});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/pkg_a,example/pkg_b", try names(a, try readPlan(fx, "named")));
    try std.testing.expect(!fx.exists("named/noarch/mojo-example.pkg_c-1.0.0-mojo1.0.0_0.conda"));
    r = try runStage(fx, &stub, "unknown", &.{"pkg_z"});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "pkg_z is not a member of the workspace"));
    try std.testing.expect(!fx.exists("unknown"));
}

// --------------------------------------------------------------------- refusals

test "a cycle is refused with nothing staged and nothing asked of the registry" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", try fx.pathDep("pkg_b", "1"));
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_c", "1"));
    try fx.member("pkg_c", "1.0.0", try fx.pathDep("pkg_a", "1"));
    try fx.member("pkg_ok", "1.0.0", "");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "cycle", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_a, example/pkg_b, example/pkg_c form a cycle"));
    try std.testing.expect(!contains(r.err, "pkg_ok"));
    try std.testing.expect(!fx.exists("cycle"));
    try std.testing.expectEqual(@as(usize, 0), stub.asked.items.len);
}

test "a package that needs itself is a cycle" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "\"example/pkg_a\" = { path = \".\", version = \"1\" }\n");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "self", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "form a cycle"));
}

test "a sibling whose version does not meet the requirement is refused, by path or by name" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "^2"));
    var stub = newStub(a);
    var r = try runStage(fx, &stub, "path", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_b requires example/pkg_a \"^2\", but the workspace has example/pkg_a 1.0.0"));
    try std.testing.expect(!fx.exists("path"));

    try fx.member("pkg_b", "1.0.0", "\"example/pkg_a\" = \">=1.1\"\n");
    r = try runStage(fx, &stub, "name", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_b requires example/pkg_a \">=1.1\", but the workspace has example/pkg_a 1.0.0"));
    try std.testing.expect(!fx.exists("name"));
    try std.testing.expectEqual(@as(usize, 0), stub.asked.items.len);
}

test "a dependency that cannot be staged is refused with the reason" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");

    // A path that is not a member.
    try fx.member("pkg_b", "1.0.0", "\"example/outside\" = { path = \"../../../outside\", version = \"1\" }\n");
    var r = try runStage(fx, &stub, "o1", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_b depends on 'example/outside' at the path '../../../outside', which is not a member of the workspace"));

    // A path to a member by another name.
    try fx.member("pkg_b", "1.0.0", "\"example/other\" = { path = \"../pkg_a\", version = \"1\" }\n");
    r = try runStage(fx, &stub, "o2", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_b calls the package at '../pkg_a' example/other, but it is example/pkg_a"));

    // A path with no version.
    try fx.member("pkg_b", "1.0.0", "\"example/pkg_a\" = { path = \"../pkg_a\" }\n");
    r = try runStage(fx, &stub, "o3", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "is a path dependency with no version"));

    // A requirement that is not one (the manifest parser says so, naming the file).
    try fx.member("pkg_b", "1.0.0", "\"example/pkg_a\" = \"^^\"\n");
    r = try runStage(fx, &stub, "o4", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "pkg_b/mopm.toml:") and contains(r.err, "invalid version requirement"));

    // Native libraries are built for one platform: a noarch artifact cannot hold them.
    try fx.put("ws/src/pkg_b/mopm.toml", "[package]\nname = \"example/pkg_b\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[native.shim]\nkind = \"static\"\nmode = \"link\"\n");
    r = try runStage(fx, &stub, "o5", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_b declares native libraries, which are built for one platform"));

    // Native dependencies to link are not packed by anything yet: the packer says so.
    try fx.put("ws/src/pkg_b/mopm.toml", "[package]\nname = \"example/pkg_b\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[native-dependencies]\nzlib = { version = \">=1.2\", kind = \"shared\", mode = \"link\" }\n");
    r = try runStage(fx, &stub, "o6", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_b: native dependency 'zlib' is mode = \"link\"; only mode = \"load\" is packed"));
    for ([_][]const u8{ "o1", "o2", "o3", "o4", "o5", "o6" }) |o| try std.testing.expect(!fx.exists(o));
}

test "a workspace that cannot be read is refused" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.tmp.dir.makePath("ws/src");
    var r = try runStage(fx, &stub, "none", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "holds no mopm.toml"));

    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_a2", "1.0.0", "");
    try fx.put("ws/src/pkg_a2/mopm.toml", "[package]\nname = \"example/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n");
    r = try runStage(fx, &stub, "twice", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "are both the package example/pkg_a"));

    try fx.put("ws/src/pkg_a2/mopm.toml", "[package\n");
    r = try runStage(fx, &stub, "broken", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "pkg_a2/mopm.toml:"));

    var flags = try fx.flags("missing_root", &.{});
    flags.workspace_root = try fx.path("no_such_dir");
    var console = Console.init(a, null);
    const code = try stage.run(.{ .arena = a, .net = stub.net(), .console = &console, .api_v2_url = api, .flags = flags });
    try std.testing.expect(code == 1 and contains(console.err.items, "--workspace-root"));
}

test "a member with no artifact, an empty one, a version that is not one, or a readme that is not text is refused" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");

    try fx.tmp.dir.deleteFile("art/noarch/example/pkg_a.mojoc");
    var r = try runStage(fx, &stub, "p1", &.{});
    const want_missing = try std.fmt.allocPrint(a, "example/pkg_a has no build artifact: expected {s}/<subdir>/example/pkg_a.mojoc for one of noarch, linux-64, linux-aarch64, osx-arm64", .{try fx.path("art")});
    try std.testing.expect(r.code == 1 and contains(r.err, want_missing));

    try fx.put("art/noarch/example/pkg_a.mojoc", "");
    r = try runStage(fx, &stub, "p2", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "pkg_a.mojoc is empty"));

    try fx.put("art/noarch/example/pkg_a.mojoc", "bytes");
    try fx.put("ws/src/pkg_a/README.md", "\xff\xfe not utf-8");
    r = try runStage(fx, &stub, "p3", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "is not UTF-8 text"));

    try fx.put("ws/src/pkg_a/README.md", "# a\n");
    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"example/pkg_a\"\nversion = \"1.0.0\"\nreadme = \"DOCS.md\"\nmojo = [\"1.0.0\"]\n");
    r = try runStage(fx, &stub, "p4", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "DOCS.md: FileNotFound"));

    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"example/pkg_a\"\nversion = \"1.0.0-rc.1\"\nmojo = [\"1.0.0\"]\n");
    r = try runStage(fx, &stub, "p5", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "must be exactly MAJOR.MINOR.PATCH"));

    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"example/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n");
    var flags = try fx.flags("p6", &.{});
    flags.compiler = "one";
    var console = Console.init(a, null);
    const code = try stage.run(.{ .arena = a, .net = stub.net(), .console = &console, .api_v2_url = api, .flags = flags });
    try std.testing.expect(code == 1 and contains(console.err.items, "--compiler one"));
    for ([_][]const u8{ "p1", "p2", "p3", "p4", "p5", "p6" }) |o| try std.testing.expect(!fx.exists(o));
}

test "a member whose library reads the build setting is refused, naming the source and line; with entry = true it is staged" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");
    try fx.put("ws/src/pkg_a/src/pkg_a/pool.mojo", "def size() -> Int:\n    comptime r = get_defined_string[\"MOPM_RUNS_ON\", \"\"]()\n    return 1\n");
    var r = try runStage(fx, &stub, "s1", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try expectContainsText(r.err, "example/pkg_a: src/pkg_a/pool.mojo:2: a library reads MOPM_RUNS_ON; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }");
    try std.testing.expect(!fx.exists("s1"));

    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"example/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[targets]\nlib = { path = \"src/pkg_a\", entry = true }\n");
    r = try runStage(fx, &stub, "s2", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(contains(r.out, "staged 1 members"));
}

// ------------------------------------------------------------------- full names

test "a member is named on the command line by its full name or its import name" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    try fx.member("pkg_c", "1.0.0", "");
    var stub = newStub(a);
    var r = try runStage(fx, &stub, "full", &.{"example/pkg_b"});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/pkg_a,example/pkg_b", try names(a, try readPlan(fx, "full")));
    r = try runStage(fx, &stub, "import", &.{"pkg_b"});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/pkg_a,example/pkg_b", try names(a, try readPlan(fx, "import")));
}

test "two members with one import name are refused, even from different namespaces" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_a2", "1.0.0", "");
    try fx.put("ws/src/pkg_a2/mopm.toml", "[package]\nname = \"other/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n");
    const r = try runStage(fx, &stub, "same_import", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, " are example/pkg_a and other/pkg_a, which have the same import name pkg_a; a staged set holds one package per import name"));
    try std.testing.expect(!fx.exists("same_import"));
    try std.testing.expectEqual(@as(usize, 0), stub.asked.items.len);
}

test "a path dependency whose package has another namespace than its key is refused naming both" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");
    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"other/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    const r = try runStage(fx, &stub, "namespace", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_b calls the package at '../pkg_a' example/pkg_a, but it is other/pkg_a"));
    try std.testing.expect(!fx.exists("namespace"));
}

test "a registry dependency is an edge only to the member with its full name" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("json", "1.0.0", "");
    // other/json is not the member example/json: no edge, so the two are ordered by name alone and the registry is asked about both.
    try fx.member("app_x", "1.0.0", "\"other/json\" = \"^1\"\n");
    var r = try runStage(fx, &stub, "other", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/app_x,example/json", try names(a, try readPlan(fx, "other")));
    // example/json is the member: it comes first.
    try fx.member("app_x", "1.0.0", "\"example/json\" = \"^1\"\n");
    r = try runStage(fx, &stub, "same", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("example/json,example/app_x", try names(a, try readPlan(fx, "same")));
}

// ---------------------------------------------------------------------- registry

/// A `getVersion` answer with every field the contract requires: `state`, `yank_reason` (JSON text) and `files` (JSON text).
fn versionBody(a: Allocator, state: []const u8, yank_reason: []const u8, files: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"name\":\"example/pkg_a\",\"version\":\"1.0.0\",\"state\":\"{s}\",\"yank_reason\":{s},\"published_at\":\"2026-10-01T00:00:00Z\",\"requires_mojo\":\"==1.0.0\",\"deps\":[],\"native\":[],\"files\":[{s}],\"manifest_sha256\":\"{s}\",\"provenance\":{{\"kind\":\"none\"}}}}", .{
        state, yank_reason, files, "0" ** 64,
    });
}

fn fileJson(a: Allocator, subdir: []const u8, filename: []const u8, sha: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"subdir\":\"{s}\",\"filename\":\"{s}\",\"sha256\":\"{s}\",\"size\":100}}", .{ subdir, filename, sha });
}

fn publishedBody(a: Allocator, name: []const u8, version: []const u8, sha: []const u8, state: []const u8) ![]const u8 {
    const filename = try std.fmt.allocPrint(a, "{s}-{s}-mojo1.0.0_0.conda", .{ try core.names.condaName(a, name), version });
    return versionBody(a, state, if (std.mem.eql(u8, state, "yanked")) "\"broken build\"" else "null", try fileJson(a, "noarch", filename, sha));
}

test "a version published with the same bytes is skipped, and a rerun gives the same set" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    var stub = newStub(a);
    var r = try runStage(fx, &stub, "first", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const first = try readPlan(fx, "first");
    const sha_a = first.members[0].files[0].sha256;

    // The registry now holds pkg_a 1.0.0 with those bytes.
    const body = try publishedBody(a, "example/pkg_a", "1.0.0", sha_a, "published");
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, body);
    r = try runStage(fx, &stub, "second", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const second = try readPlan(fx, "second");
    try std.testing.expectEqual(plan_mod.Action.skip, second.members[0].action);
    try std.testing.expectEqualStrings("already published with these bytes", second.members[0].reason);
    try std.testing.expectEqual(plan_mod.Action.upload, second.members[1].action);
    try std.testing.expect(!fx.exists("second/noarch/mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda"));
    try std.testing.expect(fx.exists("second/noarch/mojo-example.pkg_b-1.0.0-mojo1.0.0_0.conda"));
    try std.testing.expect(contains(r.out, "skip   example/pkg_a 1.0.0: already published with these bytes"));
    try std.testing.expect(contains(r.out, "staged 2 members") and contains(r.out, "1 to upload, 1 skipped, 0 refused"));
    try std.testing.expect(!stub.token_sent);
    // The second set is publishable as it stands: every file is where the plan says, with the bytes it says.
    try std.testing.expect(plan_mod.refusedMember(second) == null);
    var dir = try fx.tmp.dir.openDir("second", .{});
    defer dir.close();
    try std.testing.expect((try plan_mod.verify(a, dir, second)) == .ok);
}

test "a version published with different bytes is refused, and the plan says so" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    const body = try publishedBody(a, "example/pkg_a", "1.0.0", "0" ** 64, "published");
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, body);
    const r = try runStage(fx, &stub, "different", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_a 1.0.0 is already published with different bytes"));
    try std.testing.expect(contains(r.err, "bump the version"));
    const plan = try readPlan(fx, "different");
    try std.testing.expectEqual(plan_mod.Action.refuse, plan.members[0].action);
    try std.testing.expect(plan_mod.refusedMember(plan) != null);
    try std.testing.expect(!fx.exists("different/noarch/mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda"));
}

test "a published version with a file the stage does not have is refused" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    var first = try runStage(fx, &stub, "probe", &.{});
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const sha = (try readPlan(fx, "probe")).members[0].files[0].sha256;
    const files = try std.fmt.allocPrint(a, "{s},{s}", .{
        try fileJson(a, "noarch", "mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda", sha),
        try fileJson(a, "linux-64", "mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda", sha),
    });
    const body = try versionBody(a, "published", "null", files);
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, body);
    first = try runStage(fx, &stub, "extra", &.{});
    try std.testing.expectEqual(@as(u8, 1), first.code);
    try std.testing.expect(contains(first.err, "is already published with 2 files and this stages 1"));
}

test "a yanked version is refused" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    var r = try runStage(fx, &stub, "probe", &.{});
    const sha = (try readPlan(fx, "probe")).members[0].files[0].sha256;
    // Even with the same bytes: a yanked number is not for publishing again.
    const body = try publishedBody(a, "example/pkg_a", "1.0.0", sha, "yanked");
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, body);
    r = try runStage(fx, &stub, "yanked", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_a 1.0.0 is yanked: broken build"));
    const plan = try readPlan(fx, "yanked");
    try std.testing.expectEqual(plan_mod.Action.refuse, plan.members[0].action);
    try std.testing.expect(contains(plan.members[0].reason, "is yanked"));
}

test "a burned version is refused, and the message says to bump" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    const body = try versionBody(a, "tombstoned", "null", try fileJson(a, "noarch", "mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda", "1" ** 64));
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, body);
    const r = try runStage(fx, &stub, "burned", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "its number is burned; bump the version"));
    try std.testing.expectEqual(plan_mod.Action.refuse, (try readPlan(fx, "burned")).members[0].action);
}

test "a registry that cannot be asked, or answers what is not a version, stops the run before anything is written" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    stub.broken = true;
    var r = try runStage(fx, &stub, "down", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "cannot ask the registry about example/pkg_a 1.0.0"));
    stub.broken = false;
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 500, "oops");
    r = try runStage(fx, &stub, "five", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "the registry answered HTTP 500 about example/pkg_a 1.0.0"));
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, "[]");
    r = try runStage(fx, &stub, "junk", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "is not a version"));
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, try versionBody(a, "hidden", "null", ""));
    r = try runStage(fx, &stub, "state", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "the state 'hidden'"));
    // A package the registry has never heard of is an upload, like a version it has not.
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 404, "{\"error\":{\"code\":\"package_not_found\",\"message\":\"x\",\"hint\":\"\"}}");
    r = try runStage(fx, &stub, "new", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    // A body that is not a complete version answer is not a version, whatever its state says.
    stub.entries = try answer(a, "/packages/example/pkg_a/1.0.0", 200, "{\"state\":\"published\"}");
    r = try runStage(fx, &stub, "partial", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "is not a version"));
    for ([_][]const u8{ "down", "five", "junk", "state", "partial" }) |o| try std.testing.expect(!fx.exists(o));
}

// ---------------------------------------------------------------- the packages

/// A member `pkg_n` with `[native.shim]` (a static library) and `pkg_a` (no native), the way a caller lays out artifacts:
/// `art/linux-64/example/pkg_n.mojoc` and `art/linux-64/example/pkg_n.native/libshim.a`.
fn nativeWorkspace(fx: Fx) !void {
    try fx.member("pkg_a", "1.0.0", "");
    try fx.put("ws/src/pkg_n/mopm.toml", "[package]\nname = \"example/pkg_n\"\nversion = \"1.2.0\"\nmojo = [\"1.0.0\"]\n\n[native.shim]\nkind = \"static\"\nneeds = [\"libz.so.1\", \"libcore_sys.a\"]\nexclusive = \"libshim\"\n");
    try fx.put("art/linux-64/example/pkg_n.mojoc", "the mojoc of pkg_n");
}

const shim_archive = "!<arch>\nthe archive of shim, a long enough body\n";

test "a member with a native library is staged with its archive, byte for byte as mopm pack packs it" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try nativeWorkspace(fx);
    try fx.put("art/linux-64/example/pkg_n.native/libshim.a", shim_archive);
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "out", &.{});
    try std.testing.expect(r.code == 0);

    // The package the packer makes of the same member and files (`mopm pack` hands it the same input; the driver test
    // compares with the real `mopm pack`).
    const by_pack = try conda.pack(a, .{
        .name = "example/pkg_n",
        .version = "1.2.0",
        .compiler = "1.0.0",
        .subdir = "linux-64",
        .mojoc = "the mojoc of pkg_n",
        .natives = &.{.{ .id = "shim", .soname = "libshim.a", .needs = &.{ "libz.so.1", "libcore_sys.a" }, .exclusive = "libshim", .archive = shim_archive }},
    });
    const staged = try fx.read(try std.fmt.allocPrint(a, "out/linux-64/{s}", .{by_pack.file_name}));
    try std.testing.expectEqualSlices(u8, by_pack.bytes, staged);
    // `needs` and `exclusive` reach the package's metadata: the same member packed without either is other bytes, so a
    // stage that dropped one would not equal the line above, and these two lines say why that line has teeth.
    const no_needs = try conda.pack(a, .{ .name = "example/pkg_n", .version = "1.2.0", .compiler = "1.0.0", .subdir = "linux-64", .mojoc = "the mojoc of pkg_n", .natives = &.{.{ .id = "shim", .soname = "libshim.a", .exclusive = "libshim", .archive = shim_archive }} });
    const no_exclusive = try conda.pack(a, .{ .name = "example/pkg_n", .version = "1.2.0", .compiler = "1.0.0", .subdir = "linux-64", .mojoc = "the mojoc of pkg_n", .natives = &.{.{ .id = "shim", .soname = "libshim.a", .needs = &.{ "libz.so.1", "libcore_sys.a" }, .archive = shim_archive }} });
    try std.testing.expect(!std.mem.eql(u8, no_needs.bytes, staged));
    try std.testing.expect(!std.mem.eql(u8, no_exclusive.bytes, staged));
    // The archive is in the package as lib/libshim.a, and the metadata declares the static native.
    try std.testing.expect(contains(staged, "lib/libshim.a") and contains(staged, shim_archive));
    try std.testing.expect(contains(staged, "\"mopm_native\":[{\"id\":\"shim\",\"sha256\":\"") and contains(staged, "\"soname\":\"libshim.a\""));
    // The static archive and what it needs are not conda packages: depends names the compiler and nothing else.
    try std.testing.expect(contains(staged, "\"depends\":[\"mojo-compiler ==1.0.0\"]"));
    // The plan carries the hash pack prints for that file.
    try std.testing.expect(contains(try fx.read("out/plan.json"), &by_pack.sha256));

    // A member without natives is packed with none, as before.
    const plain = try conda.pack(a, .{ .name = "example/pkg_a", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc of pkg_a" });
    try std.testing.expectEqualSlices(u8, plain.bytes, try fx.read(try std.fmt.allocPrint(a, "out/noarch/{s}", .{plain.file_name})));
}

test "a native member whose archive is missing, not an archive, or for another subdir than its mojoc is refused with the member named" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try nativeWorkspace(fx);
    var stub = newStub(a);

    var r = try runStage(fx, &stub, "o1", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_n: native library 'shim' has no archive for linux-64") and contains(r.err, "pkg_n.native/libshim.a"));

    try fx.put("art/linux-64/example/pkg_n.native/libshim.a", "not an archive at all");
    r = try runStage(fx, &stub, "o2", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_n: ") and contains(r.err, "libshim.a is not a static archive"));

    // A second subdir whose mojoc has no archive of its own: the first one's does not stand in for it.
    try fx.put("art/linux-64/example/pkg_n.native/libshim.a", shim_archive);
    try fx.put("art/osx-arm64/example/pkg_n.mojoc", "the mojoc of pkg_n, for the Mac");
    r = try runStage(fx, &stub, "o3", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_n: native library 'shim' has no archive for osx-arm64"));

    // Natives cannot ride in a noarch artifact.
    try fx.tmp.dir.deleteFile("art/osx-arm64/example/pkg_n.mojoc");
    try fx.put("art/noarch/example/pkg_n.mojoc", "noarch mojoc");
    r = try runStage(fx, &stub, "o4", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/pkg_n declares native libraries, which are built for one platform"));
    for ([_][]const u8{ "o1", "o2", "o3", "o4" }) |o| try std.testing.expect(!fx.exists(o));
}

/// The first bytes of a shared library of `subdir` (an ELF64 shared object for x86_64, or an arm64 Mach-O dynamic library
/// for osx-arm64), then `tail`.
fn sharedLibrary(a: Allocator, subdir: []const u8, tail: []const u8) ![]const u8 {
    if (std.mem.eql(u8, subdir, "osx-arm64")) {
        var h = [_]u8{0} ** 32;
        std.mem.writeInt(u32, h[0..4], 0xfeedfacf, .little);
        std.mem.writeInt(u32, h[4..8], 0x0100000c, .little);
        std.mem.writeInt(u32, h[12..16], 6, .little);
        return std.mem.concat(a, u8, &.{ &h, tail });
    }
    var h = [_]u8{0} ** 64;
    @memcpy(h[0..4], "\x7fELF");
    h[4] = 2;
    h[5] = 1;
    std.mem.writeInt(u16, h[16..18], 3, .little);
    std.mem.writeInt(u16, h[18..20], 62, .little);
    return std.mem.concat(a, u8, &.{ &h, tail });
}

// Behaviour: a member's shared library is read from `<artifacts>/<subdir>/<namespace>/<import>.native/lib<id>.so` (Linux) or
// `lib<id>.dylib` (osx-arm64) and staged byte for byte as `mopm pack` packs it, both subdirs under one metadata; a missing
// one, or one built for another platform, is refused with the member and the file named.
test "a member with a shared library is staged per subdir under its platform's name, as mopm pack packs it, or refused" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.put("ws/src/answer/mopm.toml", "[package]\nname = \"example/answer\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[native.answer]\nkind = \"shared\"\nmode = \"load\"\n");
    try fx.put("art/linux-64/example/answer.mojoc", "the mojoc of answer");
    try fx.put("art/osx-arm64/example/answer.mojoc", "the mojoc of answer, for the Mac");
    var stub = newStub(a);

    // No library for linux-64 yet: refused, naming the file it looked for.
    var r = try runStage(fx, &stub, "o1", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/answer: native library 'answer' has no shared library for linux-64") and contains(r.err, "answer.native/libanswer.so"));
    const linux_lib = try sharedLibrary(a, "linux-64", "linux code");
    const mac_lib = try sharedLibrary(a, "osx-arm64", "mac code");
    try fx.put("art/linux-64/example/answer.native/libanswer.so", linux_lib);
    r = try runStage(fx, &stub, "o2", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "native library 'answer' has no shared library for osx-arm64") and contains(r.err, "answer.native/libanswer.dylib"));
    // A Linux library where the Mac's belongs.
    try fx.put("art/osx-arm64/example/answer.native/libanswer.dylib", linux_lib);
    r = try runStage(fx, &stub, "o3", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "example/answer: ") and contains(r.err, "libanswer.dylib is not a shared library for osx-arm64"));
    for ([_][]const u8{ "o1", "o2", "o3" }) |o| try std.testing.expect(!fx.exists(o));

    try fx.put("art/osx-arm64/example/answer.native/libanswer.dylib", mac_lib);
    r = try runStage(fx, &stub, "out", &.{});
    try std.testing.expect(r.code == 0);
    var sha: ?[64]u8 = null;
    for ([_][3][]const u8{ .{ "linux-64", "libanswer.so", "the mojoc of answer" }, .{ "osx-arm64", "libanswer.dylib", "the mojoc of answer, for the Mac" } }) |sub| {
        const lib = if (std.mem.eql(u8, sub[0], "osx-arm64")) mac_lib else linux_lib;
        const by_pack = try conda.pack(a, .{
            .name = "example/answer",
            .version = "1.0.0",
            .compiler = "1.0.0",
            .subdir = sub[0],
            .mojoc = sub[2],
            .natives = &.{.{ .id = "answer", .soname = sub[1], .kind = .shared, .mode = .load, .archive = lib }},
        });
        const staged = try fx.read(try std.fmt.allocPrint(a, "out/{s}/{s}", .{ sub[0], by_pack.file_name }));
        try std.testing.expectEqualSlices(u8, by_pack.bytes, staged);
        try std.testing.expect(contains(staged, try std.fmt.allocPrint(a, "lib/{s}", .{sub[1]})) and contains(staged, lib));
        if (sha) |s0| try std.testing.expectEqualSlices(u8, &s0, &by_pack.manifest_sha256);
        sha = by_pack.manifest_sha256;
    }
}

test "packing is deterministic, and what is packed holds no URL, no lock entry and no path" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "2.1.0", try fx.pathDep("pkg_a", "^1.0"));
    try fx.put("ws/src/pkg_b/mopm.lock", "version = 2\n");
    var stub = newStub(a);
    const r1 = try runStage(fx, &stub, "one", &.{});
    const r2 = try runStage(fx, &stub, "two", &.{});
    try std.testing.expect(r1.code == 0 and r2.code == 0);
    const plan1 = try fx.read("one/plan.json");
    try std.testing.expectEqualStrings(plan1, try fx.read("two/plan.json"));
    for ([_][]const u8{ "example.pkg_a-1.0.0", "example.pkg_b-2.1.0" }) |stem| {
        const rel = try std.fmt.allocPrint(a, "noarch/mojo-{s}-mojo1.0.0_0.conda", .{stem});
        const x = try fx.read(try std.fmt.allocPrint(a, "one/{s}", .{rel}));
        const y = try fx.read(try std.fmt.allocPrint(a, "two/{s}", .{rel}));
        try std.testing.expectEqualSlices(u8, x, y);
        for ([_][]const u8{ "127.0.0.1", "localhost", "mopm.lock", "../pkg_a", "://" }) |needle| try std.testing.expect(!contains(x, needle));
    }
    // The version requirement stays, in the conda spelling, and the path is gone.
    const b = try fx.read("one/noarch/mojo-example.pkg_b-2.1.0-mojo1.0.0_0.conda");
    try std.testing.expect(contains(b, "\"name\":\"example/pkg_a\",\"range\":\">=1.0,<2\""));
}

test "a package that loads a system library records it as a conda dependency of every file" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "2.1.0", "");
    try fx.put("ws/src/pkg_b/mopm.toml", "[package]\nname = \"example/pkg_b\"\nversion = \"2.1.0\"\nmojo = [\"1.0.0\"]\n\n[native-dependencies]\nlz4 = { version = \">=1.9.3\", kind = \"shared\", mode = \"load\" }\n");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "load", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const b = try fx.read("load/noarch/mojo-example.pkg_b-2.1.0-mojo1.0.0_0.conda");
    try std.testing.expect(contains(b, "\"depends\":[\"mojo-compiler ==1.0.0\",\"lz4-c >=1.9.3\"]"));
    // The sibling that loads nothing records nothing.
    const x = try fx.read("load/noarch/mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda");
    try std.testing.expect(contains(x, "\"depends\":[\"mojo-compiler ==1.0.0\"]"));
}

test "the metadata check refuses a URL, a lock entry and a path, and passes a plain dependency" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    const base = conda.Input{ .name = "example/pkg_b", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "x", .deps = &.{.{ .name = "example/pkg_a", .range = ">=1.0.0,<2.0.0" }} };
    try std.testing.expect((try stage.metadataProblem(a, base, &.{"../pkg_a"})) == null);
    var in = base;
    in.deps = &.{.{ .name = "example/pkg_a", .range = "http://127.0.0.1:9/x" }};
    try std.testing.expect(contains((try stage.metadataProblem(a, in, &.{})).?, "://"));
    in.deps = &.{.{ .name = "mopm.lock", .range = "" }};
    try std.testing.expect(contains((try stage.metadataProblem(a, in, &.{})).?, "mopm.lock"));
    in.deps = &.{.{ .name = "example/pkg_a", .range = "../util" }};
    try std.testing.expect(contains((try stage.metadataProblem(a, in, &.{"../util"})).?, "../util"));
}

test "a readme is staged beside the package and named in the plan" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", "");
    try fx.put("ws/src/pkg_a/README.md", "# pkg_a\n");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "readme", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const plan = try readPlan(fx, "readme");
    try std.testing.expectEqualStrings("example/pkg_a/README.md", plan.members[0].readme.?);
    try std.testing.expect(plan.members[1].readme == null);
    try std.testing.expectEqualStrings("# pkg_a\n", try fx.read("readme/example/pkg_a/README.md"));
}

/// `count` packages, each with a README of `len` bytes of `fill`; pkg_0's is `len + extra`.
pub fn manyReadmes(fx: Fx, count: usize, len: usize, extra: usize, fill: u8) !void {
    for (0..count) |i| {
        const name = try std.fmt.allocPrint(fx.a, "pkg_{d}", .{i});
        try fx.member(name, "1.0.0", "");
        const text = try fx.a.alloc(u8, len + if (i == 0) extra else 0);
        @memset(text, fill);
        try fx.put(try std.fmt.allocPrint(fx.a, "ws/src/{s}/README.md", .{name}), text);
    }
}

/// Every file below `rel`, sorted, each with its bytes: what a refusal must leave as it was.
fn snapshot(fx: Fx, rel: []const u8) ![]const u8 {
    var dir = try fx.tmp.dir.openDir(rel, .{ .iterate = true });
    defer dir.close();
    var paths = std.ArrayList([]const u8).init(fx.a);
    var walker = try dir.walk(fx.a);
    defer walker.deinit();
    while (try walker.next()) |e| {
        if (e.kind == .file) try paths.append(try fx.a.dupe(u8, e.path));
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out = std.ArrayList(u8).init(fx.a);
    for (paths.items) |p| try out.writer().print("{s}\n{s}\n", .{ p, try dir.readFileAlloc(fx.a, p, 1 << 20) });
    return out.items;
}

test "readmes that would make a commit request over the limit are refused at stage, naming the largest, with nothing written" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    // 45 readmes of quotes: 2.7 MB on disk, 5.4 MB in the body (a quote is `\"`) and 10.8 MB in the function's event (where
    // `\"` is `\\\"`), so a count of the bytes on disk would accept them.
    try manyReadmes(fx, 45, 60000, 5000, '"');
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "over", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try expectContainsText(r.err, "the commit request of the 45 members to upload is ");
    try expectContainsText(r.err, "; mopm keeps that to at most 6225920, so the event fits the function's limit of 6291456 with room for the headers. The largest readmes: example/pkg_0 (130000 bytes in the request), ");
    try expectContainsText(r.err, "; nothing was written\n");
    try std.testing.expect(!fx.exists("over"));

    // An --out that holds an earlier staging is left as it was: every file, byte for byte, and no file added.
    try fx.put("again/plan.json", "the earlier plan");
    try fx.put("again/report.json", "the earlier report");
    try fx.put("again/state.json", "the earlier state");
    try fx.put("again/noarch/mojo-example.pkg_0-1.0.0-mojo1.0.0_0.conda", "earlier package bytes");
    try fx.put("again/example/pkg_0/README.md", "the earlier readme");
    const before = try snapshot(fx, "again");
    const again = try runStage(fx, &stub, "again", &.{});
    try std.testing.expectEqual(@as(u8, 1), again.code);
    try expectContainsText(again.err, "; nothing was written\n");
    try std.testing.expectEqualStrings(before, try snapshot(fx, "again"));
}

test "readmes whose commit request is under the limit are staged" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    // 4.2 MB of plain text: 5.6 MB in base64, the larger encoding for it.
    try manyReadmes(fx, 70, 60000, 0, 'r');
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "under", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(fx.exists("under/plan.json"));
}

test "the readmes of skipped members do not count toward the limit: only the members to upload are sent" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    // 80 readmes of 60000 letters are over the limit (6.4 MB in base64); 70 are under.
    try manyReadmes(fx, 80, 60000, 0, 'r');
    var stub = newStub(a);
    const all = try runStage(fx, &stub, "all", &.{});
    try std.testing.expectEqual(@as(u8, 1), all.code);
    try expectContainsText(all.err, "the commit request of the 80 members to upload");

    // The registry holds pkg_70..pkg_79 with these bytes: staged alone first, to learn them.
    var only = std.ArrayList([]const u8).init(a);
    for (70..80) |i| try only.append(try std.fmt.allocPrint(a, "example/pkg_{d}", .{i}));
    try std.testing.expectEqual(@as(u8, 0), (try runStage(fx, &stub, "probe", only.items)).code);
    const probe = try readPlan(fx, "probe");
    var held = std.ArrayList(Stub.Entry).init(a);
    for (probe.members) |m| {
        const path = try std.fmt.allocPrint(a, "/packages/{s}/1.0.0", .{m.name});
        try held.append(.{ .path = path, .status = 200, .body = try publishedBody(a, m.name, "1.0.0", m.files[0].sha256, "published") });
    }
    stub.entries = held.items;
    const mixed = try runStage(fx, &stub, "mixed", &.{});
    try std.testing.expectEqual(@as(u8, 0), mixed.code);
    try std.testing.expect(contains(mixed.out, "70 to upload, 10 skipped, 0 refused"));
    var dir = try fx.tmp.dir.openDir("mixed", .{});
    defer dir.close();
    const commit = try plan_mod.verify(a, dir, try readPlan(fx, "mixed"));
    try std.testing.expect(commit == .ok);
    try std.testing.expect(!contains(try plan_mod.commitBody(a, commit.ok), "\"example/pkg_70\""));
}

test "the staged plan is the one publish --staged reads: members, files and hashes check out" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    // One member for two platforms.
    try fx.put("art/linux-64/example/pkg_a.mojoc", "the linux mojoc of pkg_a");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "round", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const plan = try readPlan(fx, "round");
    try std.testing.expectEqual(@as(usize, 2), plan.members[0].files.len);
    try std.testing.expectEqualStrings("noarch", plan.members[0].files[0].subdir);
    try std.testing.expectEqualStrings("linux-64", plan.members[0].files[1].subdir);
    var dir = try fx.tmp.dir.openDir("round", .{});
    defer dir.close();
    try std.testing.expect((try plan_mod.verify(a, dir, plan)) == .ok);
    // A stage that fails before it writes leaves the set it found as it was.
    const before = try fx.read("round/plan.json");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "^3"));
    const failed = try runStage(fx, &stub, "round", &.{});
    try std.testing.expectEqual(@as(u8, 1), failed.code);
    try std.testing.expectEqualStrings(before, try fx.read("round/plan.json"));
}

test "the plan's manifest_sha256 is the manifest hash mopm pack prints, not the hash of the file" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    try fx.member("pkg_b", "1.0.0", try fx.pathDep("pkg_a", "1"));
    try fx.put("art/linux-64/example/pkg_a.mojoc", "the linux mojoc of pkg_a");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "manifest", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const plan = try readPlan(fx, "manifest");
    try std.testing.expectEqualStrings("example/pkg_a", plan.members[0].name);
    // pkg_a has no dependencies, so the same input packed here is what the stage packed.
    const want = try conda.pack(a, .{ .name = "example/pkg_a", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc of pkg_a" });
    try std.testing.expectEqualStrings(&want.manifest_sha256, plan.members[0].manifest_sha256);
    // It is the same for the other platform's file, and it is not the hash of any file.
    const linux = try conda.pack(a, .{ .name = "example/pkg_a", .version = "1.0.0", .compiler = "1.0.0", .subdir = "linux-64", .mojoc = "the linux mojoc of pkg_a" });
    try std.testing.expectEqualStrings(&linux.manifest_sha256, plan.members[0].manifest_sha256);
    for (plan.members) |m| {
        try std.testing.expectEqual(@as(usize, 64), m.manifest_sha256.len);
        for (m.files) |f| try std.testing.expect(!std.mem.eql(u8, m.manifest_sha256, f.sha256));
    }
}

test "a stage over a directory that holds an old plan replaces it" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);
    try fx.put("again/plan.json", "{\"stale\":true}");
    const r = try runStage(fx, &stub, "again", &.{});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const plan = try readPlan(fx, "again");
    try std.testing.expectEqualStrings("example/pkg_a", plan.members[0].name);
}

// ------------------------------------------------------- what cannot be written

test "a directory that cannot be written stops the run with the file named, and the old plan is gone" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try fx.member("pkg_a", "1.0.0", "");
    var stub = newStub(a);

    // --out below a file.
    try fx.put("blocked", "a file");
    var r = try runStage(fx, &stub, "blocked/set", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "blocked/set: "));

    // plan.json that is a directory cannot be replaced.
    try fx.tmp.dir.makePath("planless/plan.json");
    r = try runStage(fx, &stub, "planless", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "planless/plan.json: IsDir"));

    // A package file that is a directory cannot be written, and no plan is left to publish.
    try fx.put("half/plan.json", "{\"stale\":true}");
    try fx.tmp.dir.makePath("half/noarch/mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda");
    r = try runStage(fx, &stub, "half", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "mojo-example.pkg_a-1.0.0-mojo1.0.0_0.conda: IsDir"));
    try std.testing.expect(!fx.exists("half/plan.json"));
}

test "a manifest that cannot be read is refused with the file named" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.tmp.dir.makePath("ws/src/pkg_a/mopm.toml");
    const r = try runStage(fx, &stub, "unreadable", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "pkg_a/mopm.toml: IsDir"));
}

test "a set of more members than a group holds is refused before anything is packed" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    var i: usize = 0;
    while (i <= plan_mod.max_members) : (i += 1) {
        const name = try std.fmt.allocPrint(a, "pkg_{d}", .{i});
        try fx.put(try std.fmt.allocPrint(a, "ws/src/{s}/mopm.toml", .{name}), try std.fmt.allocPrint(a, "[package]\nname = \"example/{s}\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n", .{name}));
    }
    const r = try runStage(fx, &stub, "big", &.{});
    try std.testing.expect(r.code == 1 and contains(r.err, "501 members; a group has at most 500"));
    try std.testing.expectEqual(@as(usize, 0), stub.asked.items.len);
    try std.testing.expect(!fx.exists("big"));
}

// -------------------------------------------------------------------- the flags

test "the flags: all of them are needed, and --registry has no default" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    const ok = [_][]const u8{ "--workspace-root", "ws", "pkg_b", "--artifacts", "art", "--compiler", "1.0.0", "--out", "set", "--registry", "prod", "pkg_a" };
    const f = (try stage.parseFlags(a, &ok)).ok;
    try std.testing.expectEqualStrings("ws", f.workspace_root);
    try std.testing.expectEqualStrings("art", f.artifacts);
    try std.testing.expectEqualStrings("1.0.0", f.compiler);
    try std.testing.expectEqualStrings("set", f.out);
    try std.testing.expectEqualStrings("prod", f.registry);
    try std.testing.expectEqual(@as(usize, 2), f.packages.len);
    try std.testing.expectEqualStrings("pkg_b", f.packages[0]);
    try std.testing.expectEqualStrings("pkg_a", f.packages[1]);

    const Case = struct { drop: usize, why: []const u8 };
    // Dropping a flag and its value (positions in `ok`) names what is missing.
    const cases = [_]Case{
        .{ .drop = 0, .why = "--workspace-root <dir> is required" },
        .{ .drop = 3, .why = "--artifacts <dir> is required" },
        .{ .drop = 5, .why = "--compiler <exact mojo version> is required" },
        .{ .drop = 7, .why = "--out <dir> is required" },
        .{ .drop = 9, .why = "--registry is required: there is no default" },
    };
    for (cases) |c| {
        var args = std.ArrayList([]const u8).init(a);
        for (ok, 0..) |x, i| {
            if (i != c.drop and i != c.drop + 1) try args.append(x);
        }
        const got = try stage.parseFlags(a, args.items);
        try std.testing.expect(got == .bad);
        try std.testing.expect(std.mem.startsWith(u8, got.bad, c.why));
    }
    try std.testing.expect(contains((try stage.parseFlags(a, &.{"--frob"})).bad, "unexpected argument '--frob'"));
    try std.testing.expect(contains((try stage.parseFlags(a, &.{"--out"})).bad, "--out needs a value"));
    try std.testing.expect(contains((try stage.parseFlags(a, &.{ "--out", "" })).bad, "--out needs a value"));
}

/// A member `benchy` whose `[targets] bins` is `bins`, its artifact for `noarch` and two source files for programs.
fn binsWorkspace(fx: Fx, bins: []const u8) !void {
    try fx.put("ws/benchy/mopm.toml", try std.fmt.allocPrint(fx.a, "[package]\nname = \"example/benchy\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[targets]\nbins = [{s}]\n", .{bins}));
    try fx.put("art/noarch/example/benchy.mojoc", "the mojoc of benchy");
    try fx.put("ws/benchy/src/agg.mojo", "def main(): print(\"agg\")\n");
    try fx.put("ws/benchy/bench/ring.mojo", "def main(): print(\"ring\")\n");
}

const two_bins = "{ name = \"agg_state_bench\", path = \"src/agg.mojo\" }, { name = \"spsc_ring_bench\", path = \"bench/ring.mojo\" }";

// Defect caught: a stage that drops the programs, ships one of two, packs the wrong file, or ships them in one subdir only.
test "a member with programs is staged with their sources in every subdir's package, byte for byte as mopm pack packs them" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try binsWorkspace(fx, two_bins);
    try fx.put("art/linux-64/example/benchy.mojoc", "the linux mojoc of benchy");
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "out", &.{});
    try std.testing.expect(r.code == 0);

    const bins = [_]conda.Bin{
        .{ .name = "agg_state_bench", .source = "def main(): print(\"agg\")\n" },
        .{ .name = "spsc_ring_bench", .source = "def main(): print(\"ring\")\n" },
    };
    for ([_][]const u8{ "noarch", "linux-64" }) |subdir| {
        const mojoc: []const u8 = if (std.mem.eql(u8, subdir, "noarch")) "the mojoc of benchy" else "the linux mojoc of benchy";
        const want = try conda.pack(a, .{ .name = "example/benchy", .version = "1.0.0", .compiler = "1.0.0", .subdir = subdir, .mojoc = mojoc, .bins = &bins });
        const staged = try fx.read(try std.fmt.allocPrint(a, "out/{s}/{s}", .{ subdir, want.file_name }));
        try std.testing.expectEqualSlices(u8, want.bytes, staged);
        const without = try conda.pack(a, .{ .name = "example/benchy", .version = "1.0.0", .compiler = "1.0.0", .subdir = subdir, .mojoc = mojoc });
        try std.testing.expect(!std.mem.eql(u8, without.bytes, staged));
        try std.testing.expect(contains(staged, "lib/mojo/benchy.bins/agg_state_bench.mojo") and contains(staged, "lib/mojo/benchy.bins/spsc_ring_bench.mojo"));
    }
}

// Defect caught: a declared program whose file is missing, empty, outside the package or badly named is staged anyway,
// or the run leaves a half-written set behind.
test "a member whose program cannot be shipped is refused with the member named, and nothing is written" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    const cases = [_]struct { bins: []const u8, why: []const u8 }{
        .{ .bins = "{ name = \"gone\", path = \"src/gone.mojo\" }", .why = "benchy: [targets] bin 'gone': cannot read " },
        .{ .bins = "{ name = \"Agg\", path = \"src/agg.mojo\" }", .why = "benchy: [targets] bin 'Agg': a program's name is lower case letters" },
        .{ .bins = "{ name = \"agg\", path = \"../agg.mojo\" }", .why = "benchy: [targets] bin 'agg' has a path that leaves the package directory" },
        .{ .bins = "{ name = \"agg\", path = \"src/agg.mojo\" }, { name = \"agg\", path = \"bench/ring.mojo\" }", .why = "benchy: [targets] bin 'agg' is declared twice" },
    };
    for (cases, 0..) |c, i| {
        try binsWorkspace(fx, c.bins);
        const out = try std.fmt.allocPrint(a, "o{d}", .{i});
        const r = try runStage(fx, &stub, out, &.{});
        try std.testing.expect(r.code == 1);
        try std.testing.expect(contains(r.err, c.why));
        try std.testing.expect(!fx.exists(out));
    }
}

// ------------------------------------------------------- the artifact layout by full name

test "a member with no artifact is refused with the message naming the namespaced path, exactly" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");
    try fx.tmp.dir.deleteFile("art/noarch/example/pkg_a.mojoc");
    const r = try runStage(fx, &stub, "none", &.{});
    const want = try std.fmt.allocPrint(a, "example/pkg_a has no build artifact: expected {s}/<subdir>/example/pkg_a.mojoc for one of noarch, linux-64, linux-aarch64, osx-arm64", .{try fx.path("art")});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.err, want) != null);
    try std.testing.expect(!fx.exists("none"));
}

test "a .mojoc left at the old path without the namespace is not read" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.member("pkg_a", "1.0.0", "");
    try fx.tmp.dir.deleteFile("art/noarch/example/pkg_a.mojoc");
    try fx.put("art/noarch/pkg_a.mojoc", "the mojoc at the old path");
    const r = try runStage(fx, &stub, "old", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "example/pkg_a has no build artifact: expected "));
    try std.testing.expect(contains(r.err, "/<subdir>/example/pkg_a.mojoc for one of"));
    try std.testing.expect(!fx.exists("old"));
}

test "a member's .mojoc is read from the directory of its own namespace, not another's" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    var stub = newStub(a);
    try fx.put("ws/src/pkg_a/mopm.toml", "[package]\nname = \"other/pkg_a\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n");
    try fx.put("art/noarch/example/pkg_a.mojoc", "the mojoc of example/pkg_a");
    const r = try runStage(fx, &stub, "other_ns", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "other/pkg_a has no build artifact: expected "));
    try std.testing.expect(contains(r.err, "/<subdir>/other/pkg_a.mojoc for one of"));

    try fx.put("art/noarch/other/pkg_a.mojoc", "the mojoc of other/pkg_a");
    const ok = try runStage(fx, &stub, "other_ok", &.{});
    try std.testing.expectEqual(@as(u8, 0), ok.code);
    const want = try conda.pack(a, .{ .name = "other/pkg_a", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc of other/pkg_a" });
    try std.testing.expectEqualSlices(u8, want.bytes, try fx.read(try std.fmt.allocPrint(a, "other_ok/noarch/{s}", .{want.file_name})));
}

test "a native archive at the old path without the namespace is not read" {
    var st = arenaTest();
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.deinit();
    try nativeWorkspace(fx);
    try fx.put("art/linux-64/pkg_n.native/libshim.a", shim_archive);
    var stub = newStub(a);
    const r = try runStage(fx, &stub, "old_native", &.{});
    try std.testing.expectEqual(@as(u8, 1), r.code);
    const want = try std.fmt.allocPrint(a, "example/pkg_n: native library 'shim' has no archive for linux-64: expected {s}/linux-64/example/pkg_n.native/libshim.a", .{try fx.path("art")});
    try std.testing.expect(contains(r.err, want));
    try std.testing.expect(!fx.exists("old_native"));
}

test "the registry check refuses a member name that is not a full name, without asking" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var stub = Stub{ .asked = std.ArrayList([]const u8).init(a) };
    const got = try stage.check(a, stub.net(), api, "x", "1.0.0", &.{}, "");
    try std.testing.expectEqualStrings("'x' is not a full name <namespace>/<name>", got.bad);
    try std.testing.expectEqual(@as(usize, 0), stub.asked.items.len);
}
