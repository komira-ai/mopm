//! Tests of a `provided` native in the unit graph (spec/unit-graph.md, "Provided natives"): a member's static
//! archive or shared library that another build produces. The graph has a `native` unit for it with nothing to compile, the units that
//! link it list it as built, and the unit says `provided` so that nothing is compiled for it. In a file of their own so unit_graph.zig stays small; mopm_core.zig runs them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const lock = @import("lock.zig");
const ug = @import("unit_graph.zig");
const install_plan = @import("install_plan.zig");
const metadata = @import("metadata.zig");

const Graph = ug.Graph;

const toml_app = "[package]\nname = \"example/app\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n\n[dependencies]\n\"example/util\" = { path = \"util\" }\n";
const toml_util_head = "[package]\nname = \"example/util\"\nversion = \"0.3.0\"\nmojo = [\"1.0.0\"]\n";
/// util ships two archives built elsewhere; s2n leaves its symbols to awslc.
const toml_util_provided = toml_util_head ++
    "\n[native.awslc]\nkind = \"static\"\nprovided = true\nexclusive = \"libawslc\"\n" ++
    "\n[native.s2n]\nkind = \"static\"\nprovided = true\nneeds = [\"libawslc.a\"]\n";
const toml_util_srcs = toml_util_head ++ "\n[native.shim]\nkind = \"static\"\nsrcs = [\"native/*.c\"]\n";

const lock_text =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", "linux-aarch64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", "osx-arm64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": [
    \\  {"name": "example/util", "version": "0.3.0", "source": "path", "path": "util"}
    \\]}
    \\
;

const members = [_]install_plan.PathDep{.{ .name = "util", .full_name = "example/util", .version = "0.3.0", .path = "util" }};

const id_app = "example/app@1.0.0#mojo1.0.0/lib";
const id_util = "example/util@0.3.0#mojo1.0.0/lib";
const id_awslc = "native:example/util/awslc";
const id_s2n = "native:example/util/s2n";

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

fn fakeToolchain(subdir: []const u8) ug.Toolchain {
    return .{
        .mojo = "1.0.0",
        .subdir = subdir,
        .cc_target = "x86_64-linux-gnu.2.34",
        .closure_sha256 = "c" ** 64,
        .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig.tar.xz", .sha256 = "f" ** 64, .size = 1 },
        .components = &.{},
    };
}

fn graphOf(a: Allocator, util_toml: []const u8, with_c: bool, why: *[]const u8) !Graph {
    return graphOn(a, util_toml, with_c, "linux-64", why);
}

/// The graph of app, which depends on the path member util (`util_toml`), for `subdir`.
fn graphOn(a: Allocator, util_toml: []const u8, with_c: bool, subdir: []const u8, why: *[]const u8) !Graph {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "util/mopm.toml", util_toml);
    try put(tmp.dir, "util/src/util/__init__.mojo", "def hello():\n    pass\n");
    if (with_c) try put(tmp.dir, "util/native/shim.c", "int shim(void) { return 1; }\n");
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var diag: manifest.Diagnostic = .{};
    const m = try manifest.parse(a, toml_app, &diag);
    const l = try lock.parse(a, lock_text, why);
    return ug.build(a, .{ .dir = dir, .m = m, .members = &members, .l = l, .subdir = subdir, .mojo = "1.0.0", .toolchain = fakeToolchain(subdir) }, why);
}

fn sonames(a: Allocator, u: ug.Unit) ![]const u8 {
    var out = std.ArrayList(u8).init(a);
    for (u.natives, 0..) |n, i| {
        if (i > 0) try out.append(' ');
        try out.appendSlice(n.soname);
    }
    return out.items;
}

// Defect it catches: a native with no sources refused when the graph is made, so a package whose archive is built by
// another rule cannot be planned; or dropped from the graph, so a test is linked without it.
test "a provided native is a native unit with nothing to compile, and the member's units list it as built" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = graphOf(a, toml_util_provided, false, &why) catch |e| {
        std.debug.print("refused: {s}\n", .{why});
        return e;
    };
    const nu = g.units[g.find(id_awslc) orelse return error.NoSuchUnit];
    try std.testing.expectEqualStrings("native", nu.kind);
    try std.testing.expectEqualStrings("libawslc.a", nu.soname);
    try std.testing.expectEqual(@as(usize, 0), nu.srcs.len);
    try std.testing.expectEqual(@as(usize, 0), nu.hdrs.len);
    try std.testing.expectEqualStrings("libawslc.a", nu.outputs[0]);
    // The library of util links both, s2n first because it leaves its symbols to awslc; so does app, which depends on util.
    for ([_][]const u8{ id_util, id_app }) |id| {
        const u = g.units[g.find(id) orelse return error.NoSuchUnit];
        try std.testing.expectEqualStrings("libs2n.a libawslc.a", try sonames(a, u));
        try std.testing.expectEqualStrings(id_s2n, u.natives[0].built);
        try std.testing.expectEqualStrings("", u.natives[0].sha256);
        try std.testing.expectEqualStrings("libawslc", u.natives[1].exclusive);
    }
    const s2n = g.units[g.find(id_s2n).?];
    try std.testing.expectEqualStrings("libawslc.a", s2n.needs[0]);
}

// Defect it catches: a reader that does not know `provided` accepting the graph and building an empty archive.
test "a graph with a provided native says provided on the unit, and reads back as itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = try graphOf(a, toml_util_provided, false, &why);
    try std.testing.expectEqual(ug.format_version, g.unit_graph);
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"unit_graph\": 6,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"soname\": \"libawslc.a\",\n      \"provided\": true,") != null);
    const back = try ug.parse(a, text);
    try std.testing.expectEqual(ug.format_version, back.unit_graph);
    try std.testing.expect(std.mem.indexOf(u8, try ug.render(a, back), "\"provided\": true") != null);
    try std.testing.expectEqualStrings(text, try ug.render(a, back));
}

// Defect it catches: `provided` printed for a native that is compiled from its srcs, which a reader would take for an
// archive built elsewhere and compile nothing.
test "a native built from srcs prints no provided" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = try graphOf(a, toml_util_srcs, true, &why);
    try std.testing.expectEqual(ug.format_version, g.unit_graph);
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "provided") == null);
}

const toml_util_link = toml_util_head ++
    "\n[native.awslc]\nkind = \"static\"\nprovided = true\nlink = [\"c++\"]\n" ++
    "\n[native.s2n]\nkind = \"static\"\nprovided = true\nneeds = [\"libawslc.a\"]\nlink = [\"c++\", \"pthread\"]\n";

// Defect it catches: the system libraries of a provided native (the archive of a C++ library another rule builds) left out
// of the units that link it, so a Buck2 build of a consumer fails on libc++'s symbols; a name given once per archive.
test "provided natives that name system libraries: one link list per linking unit, each name once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = graphOf(a, toml_util_link, false, &why) catch |e| {
        std.debug.print("refused: {s}\n", .{why});
        return e;
    };
    try std.testing.expectEqual(ug.format_version, g.unit_graph);
    for ([_][]const u8{ id_util, id_app }) |id| {
        const u = g.units[g.find(id) orelse return error.NoSuchUnit];
        try std.testing.expectEqualStrings("libs2n.a libawslc.a", try sonames(a, u));
        try std.testing.expectEqual(@as(usize, 2), u.link.len);
        try std.testing.expectEqualStrings("c++", u.link[0]);
        try std.testing.expectEqualStrings("pthread", u.link[1]);
    }
    // The native units themselves are compiled by nobody and link nothing.
    try std.testing.expectEqual(@as(usize, 0), g.units[g.find(id_awslc).?].link.len);
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"unit_graph\": 6,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"provided\": true") != null);
    try std.testing.expectEqualStrings(text, try ug.render(a, try ug.parse(a, text)));

    // The same natives without `link` have no link list, and the key of a linking unit moves when a name is added.
    const plain = try graphOf(a, toml_util_provided, false, &why);
    try std.testing.expectEqual(@as(usize, 0), plain.units[plain.find(id_app).?].link.len);
    try std.testing.expect(!std.mem.eql(u8, plain.units[plain.find(id_app).?].key, g.units[g.find(id_app).?].key));
}

// Defect it catches: a name outside the allowed list reaching a graph by way of a lock someone edited or another tool wrote.
test "a lock that names a system library outside the allowed list is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const text =
        \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": [
        \\  {"name": "example/p", "version": "1.0.0", "subdir": "linux-64", "channel": "https://conda.mopm.dev/example/",
        \\   "artifacts": {"1.0.0": {"build": "mojo1.0.0_0", "url": "https://conda.mopm.dev/example/linux-64/mojo-example.p-1.0.0-mojo1.0.0_0.conda", "sha256": "
    ++ ("a" ** 64) ++
        \\", "size": 1}},
        \\   "native": [{"id": "p", "soname": "libp.a", "kind": "static", "link": ["-Wl,-z,execstack"]}]}
        \\]}
    ;
    try std.testing.expectError(error.Invalid, lock.parse(a, text, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "native library p: link: '-Wl,-z,execstack' is not a system library a native may link") != null);
    const shared = try std.mem.replaceOwned(u8, a, text, "\"kind\": \"static\", \"link\": [\"-Wl,-z,execstack\"]", "\"link\": [\"m\"]");
    try std.testing.expectError(error.Invalid, lock.parse(a, shared, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "has a link but is not static") != null);
}

const toml_util_order = toml_util_head ++
    "\n[native.aa]\nkind = \"static\"\nprovided = true\nlink = [\"m\"]\n" ++
    "\n[native.bb]\nkind = \"static\"\nprovided = true\nlink = [\"c++\"]\n";

// Defect it catches: the graph's link list in the order of the natives (soname order: libaa.a, libbb.a gives m, c++) while
// `mopm build` puts libc++ first, so a build system and `mopm build` link differently.
test "the link list of a unit is in the order of the allowed list, as the link plan puts it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = try graphOf(a, toml_util_order, false, &why);
    const u = g.units[g.find(id_app) orelse return error.NoSuchUnit];
    try std.testing.expectEqualStrings("libaa.a libbb.a", try sonames(a, u));
    try std.testing.expectEqual(@as(usize, 2), u.link.len);
    try std.testing.expectEqualStrings("c++", u.link[0]);
    try std.testing.expectEqualStrings("m", u.link[1]);
}

/// util ships two shared libraries built elsewhere: sdk, which its programs link, and engine, which the package opens
/// itself (mode = "load"); and a provided static archive beside them.
const toml_util_shared = toml_util_head ++
    "\n[native.sdk]\nkind = \"shared\"\nprovided = true\nexclusive = \"libsdk\"\n" ++
    "\n[native.engine]\nkind = \"shared\"\nmode = \"load\"\nprovided = true\n" ++
    "\n[native.glue]\nkind = \"static\"\nprovided = true\n";

const id_sdk = "native:example/util/sdk";
const id_engine = "native:example/util/engine";
const id_glue = "native:example/util/glue";

// Defect it catches: a member's shared library refused when the graph is made (so a package such as an SDK that ships
// one library per platform cannot be planned), named lib<id>.a or the Linux name on a Mac, listed as a static archive
// (so `mopm unit` refuses it, or links it as one), or listed without its mode (so a library the package opens itself
// is handed to the linker).
test "a provided shared native is a native unit named for the graph's platform, and the member's units list it as built, with its mode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][2][]const u8{ .{ "linux-64", "so" }, .{ "linux-aarch64", "so" }, .{ "osx-arm64", "dylib" } }) |p| {
        var why: []const u8 = "";
        const g = graphOn(a, toml_util_shared, false, p[0], &why) catch |e| {
            std.debug.print("refused on {s}: {s}\n", .{ p[0], why });
            return e;
        };
        const sdk_name = try std.fmt.allocPrint(a, "libsdk.{s}", .{p[1]});
        const engine_name = try std.fmt.allocPrint(a, "libengine.{s}", .{p[1]});
        for ([_][2][]const u8{ .{ id_sdk, sdk_name }, .{ id_engine, engine_name }, .{ id_glue, "libglue.a" } }) |want| {
            const nu = g.units[g.find(want[0]) orelse return error.NoSuchUnit];
            try std.testing.expectEqualStrings("native", nu.kind);
            try std.testing.expectEqualStrings(want[1], nu.soname);
            try std.testing.expect(nu.provided);
            try std.testing.expectEqual(@as(usize, 0), nu.srcs.len);
            try std.testing.expectEqual(@as(usize, 1), nu.outputs.len);
            try std.testing.expectEqualStrings(want[1], nu.outputs[0]);
        }
        // util's library and app's, which depends on util, both list the three as built, in the sonames' order.
        for ([_][]const u8{ id_util, id_app }) |id| {
            const u = g.units[g.find(id) orelse return error.NoSuchUnit];
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} libglue.a {s}", .{ engine_name, sdk_name }), try sonames(a, u));
            const engine = u.natives[0];
            try std.testing.expectEqualStrings(id_engine, engine.built);
            try std.testing.expectEqual(metadata.Kind.shared, engine.kind);
            try std.testing.expectEqual(metadata.Mode.load, engine.mode);
            try std.testing.expectEqualStrings("", engine.sha256);
            const glue = u.natives[1];
            try std.testing.expectEqualStrings(id_glue, glue.built);
            try std.testing.expectEqual(metadata.Kind.static, glue.kind);
            try std.testing.expectEqual(metadata.Mode.link, glue.mode);
            const sdk = u.natives[2];
            try std.testing.expectEqualStrings(id_sdk, sdk.built);
            try std.testing.expectEqual(metadata.Kind.shared, sdk.kind);
            try std.testing.expectEqual(metadata.Mode.link, sdk.mode);
            try std.testing.expectEqualStrings("libsdk", sdk.exclusive);
        }
    }
}

// Defect it catches: a graph whose built shared entry a reader cannot tell from a static archive or a linked library,
// or that does not read back as itself, so a build system's copy of the graph differs from mopm's.
test "a graph with a provided shared native writes the entry without kind, with mode only when load, and reads back as itself" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const g = try graphOn(a, toml_util_shared, false, "osx-arm64", &why);
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"unit_graph\": 6,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"soname\": \"libsdk.dylib\",\n      \"provided\": true,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"id\": \"engine\", \"soname\": \"libengine.dylib\", \"package\": \"example/util\", \"mode\": \"load\", \"built\": \"native:example/util/engine\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"id\": \"sdk\", \"soname\": \"libsdk.dylib\", \"package\": \"example/util\", \"exclusive\": \"libsdk\", \"built\": \"native:example/util/sdk\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{\"id\": \"glue\", \"soname\": \"libglue.a\", \"package\": \"example/util\", \"kind\": \"static\", \"built\": \"native:example/util/glue\"}") != null);
    // A graph of static natives says no mode at all, as before.
    try std.testing.expect(std.mem.indexOf(u8, try ug.render(a, try graphOf(a, toml_util_provided, false, &why)), "\"mode\"") == null);
    const back = try ug.parse(a, text);
    const u = back.units[back.find(id_app).?];
    try std.testing.expectEqual(metadata.Mode.load, u.natives[0].mode);
    try std.testing.expectEqual(metadata.Kind.shared, u.natives[0].kind);
    try std.testing.expectEqualStrings(text, try ug.render(a, back));
}

// Defect it catches: a library switched between linked and loaded keeping the keys of the units that list it, so a
// build system's cache serves a binary that does (or does not) name the library to the loader.
test "switching a provided shared native between link and load moves the key of every unit that lists it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const loaded = try graphOn(a, toml_util_head ++ "\n[native.sdk]\nkind = \"shared\"\nmode = \"load\"\nprovided = true\n", false, "linux-64", &why);
    const linked = try graphOn(a, toml_util_head ++ "\n[native.sdk]\nkind = \"shared\"\nmode = \"link\"\nprovided = true\n", false, "linux-64", &why);
    for ([_][]const u8{ id_util, id_app }) |id| {
        const k1 = loaded.units[loaded.find(id).?].key;
        const k2 = linked.units[linked.find(id).?].key;
        try std.testing.expect(k1.len > 0);
        try std.testing.expect(!std.mem.eql(u8, k1, k2));
    }
}

// Defect it catches: a provided shared native named after the platform mopm runs on rather than the graph's, so a graph
// planned on Linux for a Mac names libsdk.so and the Mac build looks for a file nobody made.
test "the native unit of a provided shared library names the graph's platform, and its key differs between platforms" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: []const u8 = "";
    const toml = toml_util_head ++ "\n[native.sdk]\nkind = \"shared\"\nprovided = true\n";
    const linux = try graphOn(a, toml, false, "linux-64", &why);
    const mac = try graphOn(a, toml, false, "osx-arm64", &why);
    try std.testing.expectEqualStrings("libsdk.so", linux.units[linux.find(id_sdk).?].soname);
    try std.testing.expectEqualStrings("libsdk.dylib", mac.units[mac.find(id_sdk).?].soname);
    try std.testing.expect(!std.mem.eql(u8, linux.units[linux.find(id_sdk).?].key, mac.units[mac.find(id_sdk).?].key));
}
