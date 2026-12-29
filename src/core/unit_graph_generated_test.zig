//! Generated sources in the unit graph (docs/design/generated-sources.md, section 2; spec/unit-graph.md, "Generated
//! sources"): each `[generated.<id>]` is a `generate` unit whose `srcs` are its inputs, the library names it in
//! `generated`, and the graph is format 8. The key of a `generate` unit moves with its inputs and its generator, the
//! library's with it, and nothing moves with the output, which no graph holds; a file below an `out` in the tree is
//! refused. A package without a table is format 6, byte for byte what mopm wrote before. In a file of its own so
//! unit_graph.zig stays small; mopm_core.zig runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const lock = @import("lock.zig");
const ug = @import("unit_graph.zig");
const install_plan = @import("install_plan.zig");

const head = "[package]\nname = \"example/app\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n";
const table_all = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\", \"buf.yaml\"]\nout = \"src/app\"\n";
const table_below = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\", \"buf.yaml\"]\nout = \"src/app/gen\"\n";

const lock_alone =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": []}
    \\
;

const lock_member =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": [
    \\  {"name": "example/proto", "version": "0.1.0", "source": "path", "path": "proto"}
    \\]}
    \\
;

const proto_member = [_]install_plan.PathDep{.{ .name = "proto", .full_name = "example/proto", .version = "0.1.0", .path = "proto" }};

const proto_text = "syntax = \"proto3\";\nmessage Hi {}\n";
const buf_text = "version: v2\n";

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

fn tryGraph(a: Allocator, dir: []const u8, toml: []const u8, lock_json: []const u8, members: []const install_plan.PathDep, why: *[]const u8) !ug.Graph {
    var diag: manifest.Diagnostic = .{};
    const m = manifest.parse(a, toml, &diag) catch |e| {
        std.debug.print("mopm.toml refused at {d}:{d}: {s}\n", .{ diag.pos.line, diag.pos.col, diag.message });
        return e;
    };
    const l = try lock.parse(a, lock_json, why);
    return ug.build(a, .{ .dir = dir, .m = m, .members = members, .l = l, .subdir = "linux-64", .mojo = "1.0.0", .toolchain = fakeToolchain() }, why);
}

fn graphOf(a: Allocator, dir: []const u8, toml: []const u8, lock_json: []const u8, members: []const install_plan.PathDep) !ug.Graph {
    var why: []const u8 = "";
    return tryGraph(a, dir, toml, lock_json, members, &why) catch |e| {
        std.debug.print("refused: {s}\n", .{why});
        return e;
    };
}

fn keyOf(g: ug.Graph, id: []const u8) ![]const u8 {
    return g.units[g.find(id) orelse return error.NoSuchUnit].key;
}

fn writeInputs(dir: std.fs.Dir, at: []const u8) !void {
    var buf: [256]u8 = undefined;
    try put(dir, try std.fmt.bufPrint(&buf, "{s}proto/greet.proto", .{at}), proto_text);
    try put(dir, try std.fmt.bufPrint(&buf, "{s}buf.yaml", .{at}), buf_text);
}

const toolchain_block =
    \\  "mojo": "1.0.0",
    \\  "toolchain": {
    \\    "mojo": "1.0.0",
    \\    "subdir": "linux-64",
    \\    "cc_target": "x86_64-linux-gnu.2.34",
    \\    "closure_sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
    \\    "zig": {"version": "0.12.0", "url": "https://example.invalid/zig.tar.xz", "sha256": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "size": 1},
    \\    "components": [
    \\    ]
    \\  },
    \\
;

const golden_alone = "{\n  \"unit_graph\": 8,\n  \"package\": \"example/app@1.0.0\",\n" ++ toolchain_block ++
    \\  "units": [
    \\    {
    \\      "id": "example/app@1.0.0#mojo1.0.0/lib",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "lib",
    \\      "root": "src/app",
    \\      "generated": ["generate:example/app/protos"],
    \\      "deps": [],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false},
    \\      "outputs": ["app.mojoc"],
    \\      "key": "489461b5e5378b7a0afa6f35223eccb2f360463e839690d324f7dad46f9100ae"
    \\    },
    \\    {
    \\      "id": "generate:example/app/protos",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "generate",
    \\      "generator": "protoc-gen-mojo 0.3.1",
    \\      "out": "src/app",
    \\      "srcs": [
    \\        {"path": "buf.yaml", "sha256": "0d8eb90ef570528012df0dd357a6d2534793df20a8f09415ac380ee8ec05ba83"},
    \\        {"path": "proto/greet.proto", "sha256": "77d076e88f14933b47040ba34df3c80068a65c7fa62b8746202ae48c469f5538"}
    \\      ],
    \\      "deps": [],
    \\      "natives": [],
    \\      "key": "d2f78b889b53bcf0ba2d18242c086e42a92bf4d09cf2e936fbf3d63232e9cec6"
    \\    }
    \\  ]
    \\}
    \\
;

test "golden: a library that is all generated output is a lib unit with no srcs, naming its generate unit, in a format 8 graph" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), head ++ table_all, lock_alone, &.{});
    try std.testing.expectEqualStrings(golden_alone, try ug.render(a, g));
}

const golden_below = "{\n  \"unit_graph\": 8,\n  \"package\": \"example/app@1.0.0\",\n" ++ toolchain_block ++
    \\  "units": [
    \\    {
    \\      "id": "example/app@1.0.0#mojo1.0.0/lib",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "lib",
    \\      "root": "src/app",
    \\      "srcs": [
    \\        {"path": "src/app/__init__.mojo", "sha256": "ddf61387fea1edf5412c911c6f85742609d37d138f68f58e96583adb6609d812"}
    \\      ],
    \\      "generated": ["generate:example/app/protos"],
    \\      "deps": [],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false},
    \\      "outputs": ["app.mojoc"],
    \\      "key": "d27878f4e3556e5c0beabf544c1b7b6fd56a4086dadf1629778d1dff9721fb34"
    \\    },
    \\    {
    \\      "id": "generate:example/app/protos",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "generate",
    \\      "generator": "protoc-gen-mojo 0.3.1",
    \\      "out": "src/app/gen",
    \\      "srcs": [
    \\        {"path": "buf.yaml", "sha256": "0d8eb90ef570528012df0dd357a6d2534793df20a8f09415ac380ee8ec05ba83"},
    \\        {"path": "proto/greet.proto", "sha256": "77d076e88f14933b47040ba34df3c80068a65c7fa62b8746202ae48c469f5538"}
    \\      ],
    \\      "deps": [],
    \\      "natives": [],
    \\      "key": "48029f97dfa291744c1e234356752f521bc52e62ddda292307d179c36cf5d6cf"
    \\    }
    \\  ]
    \\}
    \\
;

test "golden: generated output below hand-written files: the lib's srcs are the hand-written files, and generated names the unit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    // An empty out directory in the tree is no committed file.
    try tmp.dir.makePath("src/app/gen/v1");
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), head ++ table_below, lock_alone, &.{});
    try std.testing.expectEqualStrings(golden_below, try ug.render(a, g));
}

const proto_head = "[package]\nname = \"example/proto\"\nversion = \"0.1.0\"\nmojo = [\"1.0.0\"]\n";
const proto_table = "\n[generated.messages]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\", \"buf.yaml\"]\nout = \"src/proto\"\n";

const golden_member = "{\n  \"unit_graph\": 8,\n  \"package\": \"example/app@1.0.0\",\n" ++ toolchain_block ++
    \\  "units": [
    \\    {
    \\      "id": "example/app@1.0.0#mojo1.0.0/lib",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "lib",
    \\      "root": "src/app",
    \\      "srcs": [
    \\        {"path": "src/app/__init__.mojo", "sha256": "ed920f3c094f0eb95b64d855fce37adf6bb6ad6ba62d14e3b51ed5c50a11ca46"}
    \\      ],
    \\      "deps": ["example/proto@0.1.0#mojo1.0.0/lib"],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false},
    \\      "outputs": ["app.mojoc"],
    \\      "key": "b678fa11b44e62fb8cf4c6c9532a21cf3f8dc73b079bd56a08450096ed847187"
    \\    },
    \\    {
    \\      "id": "example/proto@0.1.0#mojo1.0.0/lib",
    \\      "package": "example/proto",
    \\      "import": "proto",
    \\      "version": "0.1.0",
    \\      "kind": "lib",
    \\      "root": "proto/src/proto",
    \\      "generated": ["generate:example/proto/messages"],
    \\      "deps": [],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false},
    \\      "outputs": ["proto.mojoc"],
    \\      "key": "3ab4341aea713658ad493030f6215fbf0c72c91357f3b29634968913b6035041"
    \\    },
    \\    {
    \\      "id": "generate:example/proto/messages",
    \\      "package": "example/proto",
    \\      "import": "proto",
    \\      "version": "0.1.0",
    \\      "kind": "generate",
    \\      "generator": "protoc-gen-mojo 0.3.1",
    \\      "out": "proto/src/proto",
    \\      "srcs": [
    \\        {"path": "proto/buf.yaml", "sha256": "0d8eb90ef570528012df0dd357a6d2534793df20a8f09415ac380ee8ec05ba83"},
    \\        {"path": "proto/proto/greet.proto", "sha256": "77d076e88f14933b47040ba34df3c80068a65c7fa62b8746202ae48c469f5538"}
    \\      ],
    \\      "deps": [],
    \\      "natives": [],
    \\      "key": "ceacf2061637af85883c7b96a7e617bc3d2faa0f8c88d68a8d1106c5a9dd3b98"
    \\    }
    \\  ]
    \\}
    \\
;

test "golden: a path dependency whose library directory is an out brings its generate unit, and the root's graph is format 8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "from proto import Hi\n\ndef run():\n    pass\n");
    try put(tmp.dir, "proto/mopm.toml", proto_head ++ proto_table);
    try writeInputs(tmp.dir, "proto/");
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), head ++ "\n[dependencies]\n\"example/proto\" = { path = \"proto\" }\n", lock_member, &proto_member);
    try std.testing.expectEqualStrings(golden_member, try ug.render(a, g));
}

const id_lib = "example/app@1.0.0#mojo1.0.0/lib";
const id_gen = "generate:example/app/protos";

test "an input's bytes or the generator's text move the generate key and the library's; output beside the tree moves neither" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    const dir = try tmp.dir.realpathAlloc(a, ".");

    const before = try graphOf(a, dir, head ++ table_below, lock_alone, &.{});
    const gen0 = try keyOf(before, id_gen);
    const lib0 = try keyOf(before, id_lib);

    // The generator's output, wherever the build system keeps it, is no part of the graph: two outputs, one graph.
    try put(tmp.dir, "out-a/greet.mojo", "def hi():\n    pass\n");
    try put(tmp.dir, "out-b/greet.mojo", "def hi():\n    print(1)\n");
    const again = try graphOf(a, dir, head ++ table_below, lock_alone, &.{});
    try std.testing.expectEqualStrings(gen0, try keyOf(again, id_gen));
    try std.testing.expectEqualStrings(lib0, try keyOf(again, id_lib));
    try std.testing.expectEqualStrings(try ug.render(a, before), try ug.render(a, again));

    // A new generator version: both keys move.
    const newer = try graphOf(a, dir, head ++ "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.2\"\ninputs = [\"proto/*.proto\", \"buf.yaml\"]\nout = \"src/app/gen\"\n", lock_alone, &.{});
    try std.testing.expect(!std.mem.eql(u8, gen0, try keyOf(newer, id_gen)));
    try std.testing.expect(!std.mem.eql(u8, lib0, try keyOf(newer, id_lib)));

    // An edited input: both keys move.
    try put(tmp.dir, "proto/greet.proto", "syntax = \"proto3\";\nmessage Hi { string name = 1; }\n");
    const edited = try graphOf(a, dir, head ++ table_below, lock_alone, &.{});
    try std.testing.expect(!std.mem.eql(u8, gen0, try keyOf(edited, id_gen)));
    try std.testing.expect(!std.mem.eql(u8, lib0, try keyOf(edited, id_lib)));

    // A new input file the pattern matches: both keys move.
    try put(tmp.dir, "proto/greet.proto", proto_text);
    try put(tmp.dir, "proto/bye.proto", proto_text);
    const added = try graphOf(a, dir, head ++ table_below, lock_alone, &.{});
    try std.testing.expect(!std.mem.eql(u8, gen0, try keyOf(added, id_gen)));
    try std.testing.expect(!std.mem.eql(u8, lib0, try keyOf(added, id_lib)));
}

test "a generate unit's key does not move with the toolchain; the library's does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var diag: manifest.Diagnostic = .{};
    const m = try manifest.parse(a, head ++ table_below, &diag);
    var why: []const u8 = "";
    const l = try lock.parse(a, lock_alone, &why);
    var tc = fakeToolchain();
    const one = try ug.build(a, .{ .dir = dir, .m = m, .members = &.{}, .l = l, .subdir = "linux-64", .mojo = "1.0.0", .toolchain = tc }, &why);
    tc.closure_sha256 = "d" ** 64;
    const l2 = try lock.parse(a, try std.mem.replaceOwned(u8, a, lock_alone, "c" ** 64, "d" ** 64), &why);
    const two = try ug.build(a, .{ .dir = dir, .m = m, .members = &.{}, .l = l2, .subdir = "linux-64", .mojo = "1.0.0", .toolchain = tc }, &why);
    try std.testing.expectEqualStrings(try keyOf(one, id_gen), try keyOf(two, id_gen));
    try std.testing.expect(!std.mem.eql(u8, try keyOf(one, id_lib), try keyOf(two, id_lib)));
}

test "a committed file below an out is refused with the exact text, at any depth and of any kind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "src/app/gen/v1/greet.mojo", "def hi():\n    pass\n");
    try put(tmp.dir, "src/app/gen/z.txt", "notes\n");
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, tryGraph(a, dir, head ++ table_below, lock_alone, &.{}, &why));
    try std.testing.expectEqualStrings("src/app/gen/v1/greet.mojo is in the tree, but src/app/gen is the output of [generated.protos]; generated sources are not committed: delete it", why);
}

test "a committed file below a path dependency's out is refused with paths from the workspace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "proto/mopm.toml", proto_head ++ proto_table);
    try writeInputs(tmp.dir, "proto/");
    try put(tmp.dir, "proto/src/proto/__init__.mojo", "\n");
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, tryGraph(a, dir, head ++ "\n[dependencies]\n\"example/proto\" = { path = \"proto\" }\n", lock_member, &proto_member, &why));
    try std.testing.expectEqualStrings("proto/src/proto/__init__.mojo is in the tree, but proto/src/proto is the output of [generated.messages]; generated sources are not committed: delete it", why);
}

test "an input pattern that matches nothing, or a link, is refused naming the pattern and the table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "buf.yaml", buf_text);
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, tryGraph(a, dir, head ++ table_below, lock_alone, &.{}, &why));
    try std.testing.expectEqualStrings("mopm.toml: input \"proto/*.proto\" of [generated.protos] matches no file", why);

    try put(tmp.dir, "elsewhere/greet.proto", proto_text);
    try tmp.dir.symLink("elsewhere", "proto", .{ .is_directory = true });
    try std.testing.expectError(error.Refused, tryGraph(a, dir, head ++ table_below, lock_alone, &.{}, &why));
    try std.testing.expectEqualStrings("mopm.toml: input \"proto/*.proto\" of [generated.protos] is a symbolic link or passes through one; a unit graph reads the files of the member itself", why);
}

test "a package without [generated] is format 6 with no generated list, as before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), head, lock_alone, &.{});
    try std.testing.expectEqual(ug.format_version, g.unit_graph);
    try std.testing.expectEqual(@as(u32, 6), g.unit_graph);
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"generated\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "generate") == null);
    // The lib key that unit_graph_runs_on_test.zig's golden shows for this library: no table, no move.
    try std.testing.expectEqualStrings("26006bebc0c7967cebad81390820043300c4389e6b37a0611c29c604650a4f7f", try keyOf(g, id_lib));
}

test "a graph with both a build setting and generated sources is format 8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(tmp.dir, "src/main.mojo", "from app import run\n\ndef main():\n    run()\n");
    const toml = head ++ "\n[targets]\nbins = [{ name = \"app\", path = \"src/main.mojo\" }]\n\n[build]\nruns-on = \"machine\"\nhost = \"owned\"\n" ++ table_below;
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), toml, lock_alone, &.{});
    try std.testing.expectEqual(ug.format_generated, g.unit_graph);
    try std.testing.expectEqual(@as(u32, 8), g.unit_graph);
}

test "a graph of format 8 parses back with its generate unit and the library's generated list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInputs(tmp.dir, "");
    try put(tmp.dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    const g = try graphOf(a, try tmp.dir.realpathAlloc(a, "."), head ++ table_below, lock_alone, &.{});
    const back = try ug.parse(a, try ug.render(a, g));
    try std.testing.expectEqual(@as(u32, 8), back.unit_graph);
    const gen = back.units[back.find(id_gen).?];
    try std.testing.expectEqualStrings("generate", gen.kind);
    try std.testing.expectEqualStrings("protoc-gen-mojo 0.3.1", gen.generator);
    try std.testing.expectEqualStrings("src/app/gen", gen.out);
    const lib = back.units[back.find(id_lib).?];
    try std.testing.expectEqual(@as(usize, 1), lib.generated.len);
    try std.testing.expectEqualStrings(id_gen, lib.generated[0]);
    try std.testing.expectEqualStrings(try ug.render(a, g), try ug.render(a, back));
}
