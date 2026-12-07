//! The build setting in the unit graph (docs/design/build-settings.md, section 4, "The unit graph"): `[build]` of the root
//! package's mopm.toml is `runs_on` and `host` in the profile of each of its `bin` and `test` units, and a graph with them is
//! format 7. A `lib` unit never has them, so its key does not move; a package without `[build]` is format 6, byte for byte
//! what mopm wrote before. In a file of its own so unit_graph.zig stays small; mopm_core.zig runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const lock = @import("lock.zig");
const ug = @import("unit_graph.zig");

const head =
    \\[package]
    \\name = "example/app"
    \\version = "1.0.0"
    \\mojo = ["1.0.0"]
    \\
    \\[targets]
    \\bins = [{ name = "app", path = "src/main.mojo" }]
    \\
;

const lock_alone =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": []}
    \\
;

const id_lib = "example/app@1.0.0#mojo1.0.0/lib";
const id_bin = "example/app@1.0.0#mojo1.0.0/bin:app";
const id_test = "example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo";

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

/// A package with a library, a program and a test.
fn writePackage(dir: std.fs.Dir) !void {
    try put(dir, "src/app/__init__.mojo", "def run():\n    pass\n");
    try put(dir, "src/main.mojo", "from app import run\n\ndef main():\n    run()\n");
    try put(dir, "tests/test_app.mojo", "from app import run\n\ndef main():\n    run()\n");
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

/// The graph of the package in `dir` whose mopm.toml is `head` followed by `build` (a `[build]` table, or "").
fn graphOf(a: Allocator, dir: []const u8, build: []const u8) !ug.Graph {
    var diag: manifest.Diagnostic = .{};
    const m = try manifest.parse(a, try std.mem.concat(a, u8, &.{ head, build }), &diag);
    var why: []const u8 = "";
    const l = try lock.parse(a, lock_alone, &why);
    return ug.build(a, .{ .dir = dir, .m = m, .members = &.{}, .l = l, .subdir = "linux-64", .mojo = "1.0.0", .toolchain = fakeToolchain() }, &why) catch |e| {
        std.debug.print("refused: {s}\n", .{why});
        return e;
    };
}

fn unitOf(g: ug.Graph, id: []const u8) !ug.Unit {
    return g.units[g.find(id) orelse return error.NoSuchUnit];
}

const golden_machine_owned =
    \\{
    \\  "unit_graph": 7,
    \\  "package": "example/app@1.0.0",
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
    \\  "units": [
    \\    {
    \\      "id": "example/app@1.0.0#mojo1.0.0/bin:app",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "bin",
    \\      "srcs": [
    \\        {"path": "src/main.mojo", "sha256": "2abc11daffb9e8bcb9eb8bbd62b0fd4d9754b3fed5647f63ef18f49dfd669b1b"}
    \\      ],
    \\      "deps": ["example/app@1.0.0#mojo1.0.0/lib"],
    \\      "natives": [],
    \\      "profile": {"opt": 3, "assert": "none", "debug": false, "runs_on": "machine", "host": "owned"},
    \\      "outputs": ["app"],
    \\      "key": "f1733569cec8d5042a40fec8c28b59f129e03b5ca83f136e8dd2f627f6d2eb1d"
    \\    },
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
    \\      "deps": [],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false},
    \\      "outputs": ["app.mojoc"],
    \\      "key": "26006bebc0c7967cebad81390820043300c4389e6b37a0611c29c604650a4f7f"
    \\    },
    \\    {
    \\      "id": "example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo",
    \\      "package": "example/app",
    \\      "import": "app",
    \\      "version": "1.0.0",
    \\      "kind": "test",
    \\      "srcs": [
    \\        {"path": "tests/test_app.mojo", "sha256": "2abc11daffb9e8bcb9eb8bbd62b0fd4d9754b3fed5647f63ef18f49dfd669b1b"}
    \\      ],
    \\      "deps": ["example/app@1.0.0#mojo1.0.0/lib"],
    \\      "natives": [],
    \\      "profile": {"opt": 1, "assert": "all", "debug": false, "runs_on": "machine", "host": "owned"},
    \\      "outputs": ["test_app.pass"],
    \\      "key": "eeadfb26a8e80701b429df7090999a5c4bc89e3d6ab3b20901941beb409ead50"
    \\    }
    \\  ]
    \\}
;

test "golden: [build] runs-on machine, host owned is runs_on and host in the profile of the bin and test units, and format 7" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(tmp.dir);
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const g = try graphOf(a, dir, "\n[build]\nruns-on = \"machine\"\nhost = \"owned\"\n");
    try std.testing.expectEqual(ug.format_setting, g.unit_graph);
    try std.testing.expectEqual(@as(u32, 7), g.unit_graph);
    const text = try ug.render(a, g);
    std.testing.expectEqualStrings(golden_machine_owned ++ "\n", text) catch |e| {
        std.debug.print("---- actual ----\n{s}---- end ----\n", .{text});
        return e;
    };
}

test "keys: each setting gives the bin and the test keys of their own; the lib key, and a graph without [build], do not move" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(tmp.dir);
    const dir = try tmp.dir.realpathAlloc(a, ".");

    const none = try graphOf(a, dir, "");
    // No [build]: format 6, and no profile names a setting, so the text is what mopm wrote before the setting existed.
    try std.testing.expectEqual(@as(u32, 6), none.unit_graph);
    try std.testing.expectEqual(ug.format_version, none.unit_graph);
    const none_text = try ug.render(a, none);
    try std.testing.expect(std.mem.indexOf(u8, none_text, "runs_on") == null);
    try std.testing.expect(std.mem.indexOf(u8, none_text, "\"host\"") == null);
    const plain_bin = "\"profile\": {\"opt\": 3, \"assert\": \"none\", \"debug\": false},";
    try std.testing.expect(std.mem.indexOf(u8, none_text, plain_bin) != null);

    const settings = [_][]const u8{
        "\n[build]\nruns-on = \"aws-lambda\"\n",
        "\n[build]\nruns-on = \"cloud-run\"\n",
        "\n[build]\nruns-on = \"machine\"\nhost = \"shared\"\n",
        "\n[build]\nruns-on = \"machine\"\nhost = \"owned\"\n",
    };
    var bin_keys = std.ArrayList([]const u8).init(a);
    var test_keys = std.ArrayList([]const u8).init(a);
    try bin_keys.append((try unitOf(none, id_bin)).key);
    try test_keys.append((try unitOf(none, id_test)).key);
    for (settings) |s| {
        const g = try graphOf(a, dir, s);
        try std.testing.expectEqual(@as(u32, 7), g.unit_graph);
        const lib = try unitOf(g, id_lib);
        try std.testing.expectEqualStrings((try unitOf(none, id_lib)).key, lib.key);
        try std.testing.expect(lib.profile.?.runs_on == null);
        try std.testing.expect(lib.profile.?.host == null);
        try bin_keys.append((try unitOf(g, id_bin)).key);
        try test_keys.append((try unitOf(g, id_test)).key);
    }
    // Five settings (none among them), five keys for the program and five for the test: no two settings share an output.
    for ([_][]const []const u8{ bin_keys.items, test_keys.items }) |keys| {
        try std.testing.expectEqual(@as(usize, 5), keys.len);
        for (keys, 0..) |k, i| {
            for (keys[0..i]) |earlier| try std.testing.expect(!std.mem.eql(u8, k, earlier));
        }
    }
}

test "a setting off a machine has runs_on and no host; the graph reads back with the same profile and renders the same bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writePackage(tmp.dir);
    const dir = try tmp.dir.realpathAlloc(a, ".");

    const g = try graphOf(a, dir, "\n[build]\nruns-on = \"aws-lambda\"\n");
    const text = try ug.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"profile\": {\"opt\": 3, \"assert\": \"none\", \"debug\": false, \"runs_on\": \"aws-lambda\"},") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"host\"") == null);

    const back = try ug.parse(a, text);
    try std.testing.expectEqual(@as(u32, 7), back.unit_graph);
    const bin = (try unitOf(back, id_bin)).profile.?;
    try std.testing.expectEqualStrings("aws-lambda", bin.runs_on.?);
    try std.testing.expect(bin.host == null);
    try std.testing.expectEqualStrings("aws-lambda", (try unitOf(back, id_test)).profile.?.runs_on.?);
    try std.testing.expectEqualStrings(text, try ug.render(a, back));

    const owned = try ug.parse(a, try ug.render(a, try graphOf(a, dir, "\n[build]\nruns-on = \"machine\"\nhost = \"owned\"\n")));
    try std.testing.expectEqualStrings("machine", (try unitOf(owned, id_bin)).profile.?.runs_on.?);
    try std.testing.expectEqualStrings("owned", (try unitOf(owned, id_bin)).profile.?.host.?);
}
