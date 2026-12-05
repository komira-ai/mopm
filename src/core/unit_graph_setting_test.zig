//! `mopm plan` refuses a library source that reads the build setting (`MOPM_RUNS_ON`, `MOPM_HOST`) unless the package is an
//! entry library (`[targets] lib = { ..., entry = true }`), and in an entry library a read outside a function body
//! (src/core/setting_reads.zig; docs/design/build-settings.md, section 1). The refusal names the source, relative to the
//! workspace, and the line. In a file of its own so unit_graph.zig stays small; mopm_core.zig runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const lock = @import("lock.zig");
const ug = @import("unit_graph.zig");
const install_plan = @import("install_plan.zig");

const head = "[package]\nname = \"example/app\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n";
const entry_lib = "\n[targets]\nlib = { path = \"src/app\", entry = true }\n";
const with_member = "\n[dependencies]\n\"example/cache\" = { path = \"cache\" }\n";
const cache_head = "[package]\nname = \"example/cache\"\nversion = \"0.1.0\"\nmojo = [\"1.0.0\"]\n";

const lock_alone =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": []}
    \\
;

const lock_member =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": [
    \\  {"name": "example/cache", "version": "0.1.0", "source": "path", "path": "cache"}
    \\]}
    \\
;

const cache_member = [_]install_plan.PathDep{.{ .name = "cache", .full_name = "example/cache", .version = "0.1.0", .path = "cache" }};

/// A function body that reads `MOPM_RUNS_ON` at line 4.
const body_read = "from std.sys.defines import get_defined_string\n\ndef pool_size() -> Int:\n    comptime runs_on = get_defined_string[\"MOPM_RUNS_ON\", \"\"]()\n    return 1 if runs_on == \"aws-lambda\" else 8\n";
/// A module-level read of `MOPM_HOST` at line 3.
const module_read = "from std.sys.defines import get_defined_string\n\ncomptime HOST = get_defined_string[\"MOPM_HOST\", \"\"]()\n";

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

fn fakeToolchain() ug.Toolchain {
    return .{
        .mojo = "1.0.0",
        .subdir = "linux-64",
        .cc_target = "x86_64-linux-gnu.2.34",
        .closure_sha256 = "c" ** 64,
        .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig.tar.xz", .sha256 = "f" ** 64, .size = 1 },
        .components = &.{},
    };
}

/// The graph of the root manifest `toml` over the workspace `dir`, with the lock `lock_json` and its path members.
fn graphOf(a: Allocator, dir: []const u8, toml: []const u8, lock_json: []const u8, members: []const install_plan.PathDep, why: *[]const u8) !ug.Graph {
    var diag: manifest.Diagnostic = .{};
    const m = try manifest.parse(a, toml, &diag);
    const l = try lock.parse(a, lock_json, why);
    return ug.build(a, .{ .dir = dir, .m = m, .members = members, .l = l, .subdir = "linux-64", .mojo = "1.0.0", .toolchain = fakeToolchain() }, why);
}

fn libSrcPaths(a: Allocator, g: ug.Graph, id: []const u8) ![]const []const u8 {
    const u = g.units[g.find(id) orelse return error.NoSuchUnit];
    const out = try a.alloc([]const u8, u.srcs.len);
    for (u.srcs, out) |s, *o| o.* = s.path;
    return out;
}

test "a library that reads MOPM_RUNS_ON is refused with the file and line; the same library with entry = true is planned" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "src/app/pool.mojo", body_read);
    // A test of the library may read it: tests are not library sources.
    try put(tmp.dir, "src/app/tests/test_pool.mojo", module_read);
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";

    try std.testing.expectError(error.Refused, graphOf(a, dir, head, lock_alone, &.{}, &why));
    try std.testing.expectEqualStrings("src/app/pool.mojo:4: a library reads MOPM_RUNS_ON; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }", why);

    const g = try graphOf(a, dir, head ++ entry_lib, lock_alone, &.{}, &why);
    const srcs = try libSrcPaths(a, g, "example/app@1.0.0#mojo1.0.0/lib");
    try std.testing.expectEqual(@as(usize, 2), srcs.len);
    try std.testing.expectEqualStrings("src/app/__init__.mojo", srcs[0]);
    try std.testing.expectEqualStrings("src/app/pool.mojo", srcs[1]);
}

test "an entry library with a module-level read is refused with the file and line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "src/app/pool.mojo", body_read);
    try put(tmp.dir, "src/app/setting.mojo", module_read);
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, graphOf(a, dir, head ++ entry_lib, lock_alone, &.{}, &why));
    try std.testing.expectEqualStrings("src/app/setting.mojo:3: an entry library reads MOPM_HOST outside a function body; read the build setting inside the function that uses it", why);
}

test "a path member's library is checked by its own manifest: refused without entry = true, planned with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "cache/mopm.toml", cache_head);
    try put(tmp.dir, "cache/src/cache/pool.mojo", body_read);
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";

    try std.testing.expectError(error.Refused, graphOf(a, dir, head ++ with_member, lock_member, &cache_member, &why));
    try std.testing.expectEqualStrings("cache/src/cache/pool.mojo:4: a library reads MOPM_RUNS_ON; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }", why);

    // The root's entry = true does not cover the member; the member's own does.
    try std.testing.expectError(error.Refused, graphOf(a, dir, head ++ with_member ++ entry_lib, lock_member, &cache_member, &why));
    try put(tmp.dir, "cache/mopm.toml", cache_head ++ "\n[targets]\nlib = { path = \"src/cache\", entry = true }\n");
    const g = try graphOf(a, dir, head ++ with_member, lock_member, &cache_member, &why);
    const srcs = try libSrcPaths(a, g, "example/cache@0.1.0#mojo1.0.0/lib");
    try std.testing.expectEqual(@as(usize, 1), srcs.len);
    try std.testing.expectEqualStrings("cache/src/cache/pool.mojo", srcs[0]);
}
