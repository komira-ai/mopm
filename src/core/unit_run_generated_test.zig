//! `mopm unit build --generated <id>=<dir>` (docs/design/generated-sources.md, section 3; spec/unit-graph.md, "Running a
//! unit"): a `lib` unit that compiles generated sources takes one `--generated` for each `generate` unit it names, each a
//! directory that `plan` would take as library sources, and stages it below the library at the path of its `out`. Any
//! other unit takes none, and a `generate` unit is not built. The refusals come before the toolchain is looked at. In a
//! file of its own so unit_run.zig stays small; mopm_core.zig runs it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ug = @import("unit_graph.zig");
const unit_run = @import("unit_run.zig");
const generated = @import("generated.zig");

const id_lib = "example/app@1.0.0#mojo1.0.0/lib";
const id_gen = "generate:example/app/protos";
const id_test = "example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo";

/// A library with a hand-written file and the output of `generate:example/app/protos` at `out`, and a test of it.
fn graphOf(a: Allocator, out: []const u8) !ug.Graph {
    const units = try a.dupe(ug.Unit, &.{
        .{
            .id = id_lib,
            .package = "example/app",
            .import = "app",
            .version = "1.0.0",
            .kind = "lib",
            .root = "src/app",
            .srcs = &.{.{ .path = "src/app/__init__.mojo", .sha256 = "a" ** 64 }},
            .generated = &.{id_gen},
            .profile = .{ .opt = 1, .assert = "all", .debug = false },
            .outputs = &.{"app.mojoc"},
        },
        .{
            .id = id_test,
            .package = "example/app",
            .import = "app",
            .version = "1.0.0",
            .kind = "test",
            .srcs = &.{.{ .path = "tests/test_app.mojo", .sha256 = "c" ** 64 }},
            .deps = &.{id_lib},
            .profile = .{ .opt = 1, .assert = "all", .debug = false },
            .outputs = &.{"test_app.pass"},
        },
        .{
            .id = id_gen,
            .package = "example/app",
            .import = "app",
            .version = "1.0.0",
            .kind = "generate",
            .generator = "protoc-gen-mojo 0.3.1",
            .out = out,
            .srcs = &.{.{ .path = "proto/greet.proto", .sha256 = "d" ** 64 }},
        },
    });
    return .{
        .unit_graph = ug.format_generated,
        .package = "example/app@1.0.0",
        .mojo = "1.0.0",
        .toolchain = .{
            .mojo = "1.0.0",
            .subdir = "linux-64",
            .cc_target = "x86_64-linux-gnu.2.34",
            .closure_sha256 = "c" ** 64,
            .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig", .sha256 = "f" ** 64, .size = 1 },
            .components = &.{},
        },
        .units = units,
    };
}

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

/// Directories below `root` that do not exist: every refusal here comes before any of them is read.
fn dirsOf(a: Allocator, root: []const u8, given: []const generated.Given) !unit_run.Dirs {
    return .{
        .src = try std.fs.path.join(a, &.{ root, "w" }),
        .deps = try std.fs.path.join(a, &.{ root, "deps" }),
        .toolchain = try std.fs.path.join(a, &.{ root, "no-toolchain" }),
        .natives = try std.fs.path.join(a, &.{ root, "natives" }),
        .out = try std.fs.path.join(a, &.{ root, "out" }),
        .stage = try std.fs.path.join(a, &.{ root, "stage" }),
        .generated = given,
    };
}

fn refusal(a: Allocator, g: ug.Graph, id: []const u8, d: unit_run.Dirs) ![]const u8 {
    var why: []const u8 = "";
    if (unit_run.verify(a, g, g.find(id).?, d, &why)) |_| {
        std.debug.print("accepted\n", .{});
        return error.TestUnexpectedResult;
    } else |e| if (e != error.Refused) return e;
    return why;
}

test "a missing, repeated or unused --generated is refused before the toolchain is looked at" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "gen/greet.mojo", "def hi():\n    pass\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const out = try std.fs.path.join(a, &.{ root, "gen" });
    const g = try graphOf(a, "src/app/gen");

    try std.testing.expectEqualStrings(
        "missing input: --generated generate:example/app/protos=<dir>, the output of the generator of generate:example/app/protos, which example/app@1.0.0#mojo1.0.0/lib compiles",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{})),
    );
    try std.testing.expectEqualStrings(
        "--generated generate:example/app/protos is given twice",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{ .{ .id = id_gen, .dir = out }, .{ .id = id_gen, .dir = out } })),
    );
    try std.testing.expectEqualStrings(
        "--generated generate:example/app/schema: example/app@1.0.0#mojo1.0.0/lib compiles no output of generate:example/app/schema",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{ .{ .id = id_gen, .dir = out }, .{ .id = "generate:example/app/schema", .dir = out } })),
    );
    // Every output given and accepted: the next refusal is the toolchain's.
    const next = try refusal(a, g, id_lib, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = out }}));
    try std.testing.expect(std.mem.startsWith(u8, next, "missing input: "));
    try std.testing.expect(std.mem.indexOf(u8, next, "no-toolchain") != null);
}

test "--generated on a test unit is refused: it imports the library's .mojoc" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const g = try graphOf(a, "src/app/gen");
    try std.testing.expectEqualStrings(
        "--generated generate:example/app/protos: example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo is a test unit, which compiles its own file and imports the library's .mojoc; only a lib unit takes --generated",
        try refusal(a, g, id_test, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = root }})),
    );
}

test "a generate unit is refused by mopm unit build, with or without --generated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const g = try graphOf(a, "src/app/gen");
    const want = "generate:example/app/protos is a generate unit: the build system runs its generator and gives its output to the library with --generated; 'mopm unit build' builds Mojo units";
    try std.testing.expectEqualStrings(want, try refusal(a, g, id_gen, try dirsOf(a, root, &.{})));
    try std.testing.expectEqualStrings(want, try refusal(a, g, id_gen, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = root }})));
}

test "a library naming a unit that is missing, not a generate unit, or whose out is outside its root is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    var g = try graphOf(a, "src/other/gen");
    try std.testing.expectEqualStrings(
        "the out src/other/gen of generate:example/app/protos is not below src/app, the library directory of example/app@1.0.0#mojo1.0.0/lib",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{})),
    );
    g = try graphOf(a, "src/app/gen");
    const units = try a.dupe(ug.Unit, g.units);
    units[0].generated = &.{"generate:example/app/schema"};
    g.units = units;
    try std.testing.expectEqualStrings(
        "example/app@1.0.0#mojo1.0.0/lib compiles the output of generate:example/app/schema, which is no unit of the graph",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{})),
    );
    units[0].generated = &.{id_test};
    try std.testing.expectEqualStrings(
        "example/app@1.0.0#mojo1.0.0/lib compiles the output of example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo, which is a test unit, not a generate unit",
        try refusal(a, g, id_lib, try dirsOf(a, root, &.{})),
    );
}

test "each <dir> that plan would not take as library sources is refused by mopm unit build" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const g = try graphOf(a, "src/app/gen");

    try put(tmp.dir, "link/a.mojo", "x\n");
    try tmp.dir.symLink("a.mojo", "link/b.mojo", .{});
    try put(tmp.dir, "dot/.hidden.mojo", "x\n");
    try put(tmp.dir, "notmojo/a.pb", "x\n");
    try put(tmp.dir, "testname/tests/test_greet.mojo", "x\n");
    try tmp.dir.makePath("empty");
    try put(tmp.dir, "emptysub/a.mojo", "x\n");
    try tmp.dir.makePath("emptysub/v2");
    try put(tmp.dir, "file.mojo", "x\n");
    const cases = [_][2][]const u8{
        .{ "link", "b.mojo is a symbolic link; the output is the generator's files themselves" },
        .{ "dot", ".hidden.mojo starts with '.'; plan never takes such a name as a library source" },
        .{ "notmojo", "a.pb is not a .mojo file; a library source is Mojo" },
        .{ "testname", "tests/test_greet.mojo would be src/app/gen/tests/test_greet.mojo, a test file of its package, which plan leaves out of a library" },
        .{ "empty", "@DIR@ is empty; the generator wrote no file" },
        .{ "emptysub", "v2 is an empty directory" },
        .{ "file.mojo", "@DIR@ is not a directory (NotDir); give the directory the generator wrote" },
    };
    for (cases) |c| {
        const dir = try std.fs.path.join(a, &.{ root, c[0] });
        const want = try std.fmt.allocPrint(a, "--generated {s}={s}: {s}", .{ id_gen, dir, try std.mem.replaceOwned(u8, a, c[1], "@DIR@", dir) });
        try std.testing.expectEqualStrings(want, try refusal(a, g, id_lib, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = dir }})));
    }
    // A node that is neither a file nor a directory.
    if (comptime builtin.os.tag == .linux) {
        try tmp.dir.makePath("pipe");
        const at = try std.fs.path.joinZ(a, &.{ root, "pipe", "p.mojo" });
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.mknodat(std.os.linux.AT.FDCWD, at, std.os.linux.S.IFIFO | 0o644, 0));
        const dir = try std.fs.path.join(a, &.{ root, "pipe" });
        const want = try std.fmt.allocPrint(a, "--generated {s}={s}: p.mojo is a named pipe, neither a file nor a directory", .{ id_gen, dir });
        try std.testing.expectEqualStrings(want, try refusal(a, g, id_lib, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = dir }})));
    }
}

test "a file that is a test file from a directory above the library root is refused: the graph does not name the package directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    // A member at `pkg`: its library is pkg/src/app, and `tests/` below the package is where its tests are.
    var g = try graphOf(a, "pkg/src/app");
    const units = try a.dupe(ug.Unit, g.units);
    units[0].root = "pkg/src/app";
    g.units = units;
    try put(tmp.dir, "out/ok.mojo", "x\n");
    try put(tmp.dir, "out/tests/test_greet.mojo", "x\n");
    const dir = try std.fs.path.join(a, &.{ root, "out" });
    // From the workspace it is pkg/src/app/tests/test_greet.mojo, no test file; from the package, src/app/tests/test_greet.mojo is.
    const want = try std.fmt.allocPrint(a, "--generated {s}={s}: tests/test_greet.mojo would be src/app/tests/test_greet.mojo, a test file of its package, which plan leaves out of a library", .{ id_gen, dir });
    try std.testing.expectEqualStrings(want, try refusal(a, g, id_lib, try dirsOf(a, root, &.{.{ .id = id_gen, .dir = dir }})));
}

test "stage puts the output below the library at the path of its out, beside the hand-written files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "w/src/app/__init__.mojo", "from .gen.greet import hi\n");
    try put(tmp.dir, "gen/greet.mojo", "def hi():\n    pass\n");
    try put(tmp.dir, "gen/v1/types.mojo", "struct T:\n    pass\n");
    try tmp.dir.makePath("deps");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const g = try graphOf(a, "src/app/gen");
    const d = try dirsOf(a, root, &.{.{ .id = id_gen, .dir = try std.fs.path.join(a, &.{ root, "gen" }) }});
    try unit_run.stage(a, g, g.find(id_lib).?, d);
    try std.testing.expectEqualStrings("from .gen.greet import hi\n", try tmp.dir.readFileAlloc(a, "stage/src/app/__init__.mojo", 1 << 10));
    try std.testing.expectEqualStrings("def hi():\n    pass\n", try tmp.dir.readFileAlloc(a, "stage/src/app/gen/greet.mojo", 1 << 10));
    try std.testing.expectEqualStrings("struct T:\n    pass\n", try tmp.dir.readFileAlloc(a, "stage/src/app/gen/v1/types.mojo", 1 << 10));

    // A library that is all output: the output is the package directory itself.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    try put(tmp2.dir, "gen/__init__.mojo", "def hi():\n    pass\n");
    try tmp2.dir.makePath("deps");
    try tmp2.dir.makePath("w");
    const root2 = try tmp2.dir.realpathAlloc(a, ".");
    var whole = try graphOf(a, "src/app");
    const units = try a.dupe(ug.Unit, whole.units);
    units[0].srcs = &.{};
    whole.units = units;
    try unit_run.stage(a, whole, whole.find(id_lib).?, try dirsOf(a, root2, &.{.{ .id = id_gen, .dir = try std.fs.path.join(a, &.{ root2, "gen" }) }}));
    try std.testing.expectEqualStrings("def hi():\n    pass\n", try tmp2.dir.readFileAlloc(a, "stage/src/app/__init__.mojo", 1 << 10));
}
