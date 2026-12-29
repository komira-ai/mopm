//! `--generated <full name>/<id>=<dir>` of `mopm build`, `mopm build <file>`, `mopm run`, `mopm repl` and `mopm test`
//! (src/cli/generated_tree.zig; docs/design/generated-sources.md, section 1, "The other mopm commands"): which tables are
//! found, each refusal before anything is compiled, the copy of a library with its output in `.mopm/generated`, and the
//! compiler commands that use it. A project is written to a temporary directory; nothing is compiled.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const mojo_cmd = core.mojo_cmd;
const generated_tree = @import("generated_tree.zig");
const build_cmd = @import("build_cmd.zig");

const app_head = "[package]\nname = \"example/app\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n";
const app_table = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\"]\nout = \"src/app/gen\"\n";
const proto_manifest = "[package]\nname = \"example/proto\"\nversion = \"0.1.0\"\nmojo = [\"1.0.0\"]\n\n[generated.messages]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"greet.proto\"]\nout = \"src/proto\"\n";
const with_proto = "\n[dependencies]\n\"example/proto\" = { path = \"proto\" }\n";

const Fx = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(a: Allocator) !Fx {
        const tmp = std.testing.tmpDir(.{});
        return .{ .tmp = tmp, .root = try tmp.dir.realpathAlloc(a, ".") };
    }

    fn put(fx: Fx, rel: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try fx.tmp.dir.makePath(d);
        try fx.tmp.dir.writeFile(rel, bytes);
    }

    fn path(fx: Fx, a: Allocator, rel: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ fx.root, rel });
    }

    fn read(fx: Fx, a: Allocator, rel: []const u8) ![]const u8 {
        return fx.tmp.dir.readFileAlloc(a, rel, 1 << 16);
    }
};

fn refused(a: Allocator, fx: Fx, given: []const core.generated.Given) ![]const u8 {
    return switch (try generated_tree.prepareIn(a, fx.root, given, true)) {
        .ok => error.TestUnexpectedResult,
        .refused => |why| why,
    };
}

fn staged(a: Allocator, fx: Fx, given: []const core.generated.Given, write: bool) !generated_tree.Staged {
    return switch (try generated_tree.prepareIn(a, fx.root, given, write)) {
        .ok => |s| s,
        .refused => |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    };
}

test "a project without [generated], given no --generated, is not touched: no include directory, no copy" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head);
    try fx.put("src/app/__init__.mojo", "def run():\n    pass\n");
    const s = try staged(a, fx, &.{}, true);
    try std.testing.expectEqual(@as(usize, 0), s.include_dirs.len);
    try std.testing.expect(s.root_lib == null);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm", .{}));
    // No mopm.toml at all (a program outside a package), and a manifest that cannot be read, are left to the command.
    var bare = try Fx.init(a);
    defer bare.tmp.cleanup();
    try std.testing.expectEqual(@as(usize, 0), (try staged(a, bare, &.{}, true)).include_dirs.len);
    try bare.put("mopm.toml", "[package\n");
    try std.testing.expectEqual(@as(usize, 0), (try staged(a, bare, &.{}, true)).include_dirs.len);
}

test "a --generated that names no table is refused: with no table anywhere, and with a table of another id" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head);
    try std.testing.expectEqualStrings(
        "--generated example/app/protos: this package and its path dependencies have no [generated] table",
        try refused(a, fx, &.{.{ .id = "example/app/protos", .dir = "out" }}),
    );
    try fx.put("mopm.toml", app_head ++ app_table);
    try fx.put("gen/greet.mojo", "def hi():\n    pass\n");
    const out = try fx.path(a, "gen");
    try std.testing.expectEqualStrings(
        "--generated example/app/schema: no [generated] table of this package or its path dependencies is example/app/schema",
        try refused(a, fx, &.{ .{ .id = "example/app/protos", .dir = out }, .{ .id = "example/app/schema", .dir = out } }),
    );
    // The id is the full name and the table: the bare table id is not one.
    try std.testing.expectEqualStrings(
        "--generated protos: no [generated] table of this package or its path dependencies is protos",
        try refused(a, fx, &.{.{ .id = "protos", .dir = out }}),
    );
}

test "a manifest that cannot be read is refused when --generated is given" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head ++ with_proto);
    try fx.put("proto/mopm.toml", "[package]\nname = 1\n");
    const why = try refused(a, fx, &.{.{ .id = "example/proto/messages", .dir = "out" }});
    try std.testing.expect(std.mem.indexOf(u8, why, "proto/mopm.toml:2:") != null);
    // With no --generated, a table found before the unreadable manifest is not dropped: refused all the same.
    try fx.put("mopm.toml", app_head ++ app_table ++ with_proto);
    try std.testing.expect(std.mem.indexOf(u8, try refused(a, fx, &.{}), "proto/mopm.toml:2:") != null);
    // A path dependency with no mopm.toml.
    try fx.tmp.dir.deleteFile("proto/mopm.toml");
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "cannot read {s}/proto/mopm.toml: FileNotFound", .{fx.root}),
        try refused(a, fx, &.{.{ .id = "example/proto/messages", .dir = "out" }}),
    );
}

test "each table of the package and of its path dependencies needs its --generated, once, before anything is compiled" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head ++ app_table ++ with_proto);
    try fx.put("proto/mopm.toml", proto_manifest);
    try fx.put("gen/greet.mojo", "def hi():\n    pass\n");
    const out = try fx.path(a, "gen");
    try std.testing.expectEqualStrings(
        "example/app: [generated.protos] is the output of a generator, which mopm does not run; run it and pass --generated example/app/protos=<dir>",
        try refused(a, fx, &.{}),
    );
    try std.testing.expectEqualStrings(
        "example/proto: [generated.messages] is the output of a generator, which mopm does not run; run it and pass --generated example/proto/messages=<dir>",
        try refused(a, fx, &.{.{ .id = "example/app/protos", .dir = out }}),
    );
    try std.testing.expectEqualStrings(
        "--generated example/app/protos is given twice",
        try refused(a, fx, &.{ .{ .id = "example/app/protos", .dir = out }, .{ .id = "example/app/protos", .dir = out } }),
    );
    // The directory is checked as mopm unit build checks it.
    try fx.put("bad/greet.pb", "x\n");
    const bad = try fx.path(a, "bad");
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "--generated example/proto/messages={s}: greet.pb is not a .mojo file; a library source is Mojo", .{bad}),
        try refused(a, fx, &.{ .{ .id = "example/app/protos", .dir = out }, .{ .id = "example/proto/messages", .dir = bad } }),
    );
    try fx.put("named/tests/test_greet.mojo", "x\n");
    const named = try fx.path(a, "named");
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "--generated example/app/protos={s}: tests/test_greet.mojo would be src/app/gen/tests/test_greet.mojo, a test file of its package, which plan leaves out of a library", .{named}),
        try refused(a, fx, &.{ .{ .id = "example/app/protos", .dir = named }, .{ .id = "example/proto/messages", .dir = out } }),
    );
    // Nothing was written by a refusal.
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm", .{}));
}

test "the copy holds the hand-written files and the output below its out; a path dependency's library that is all output is the output" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head ++ app_table ++ with_proto);
    try fx.put("src/app/__init__.mojo", "from .gen.greet import hi\n");
    try fx.put("src/app/util/strings.mojo", "def s():\n    pass\n");
    try fx.put("src/app/.editor.mojo", "not a source\n");
    try fx.put("src/app/gen/.keep", "");
    // Files committed below the out, not dot names: one the generator does not write, one it writes with other bytes.
    try fx.put("src/app/gen/stale.mojo", "def stale():\n    pass\n");
    try fx.put("src/app/gen/greet.mojo", "def hi():\n    return\n");
    try fx.put("proto/mopm.toml", proto_manifest);
    try fx.put("out-app/greet.mojo", "def hi():\n    pass\n");
    try fx.put("out-proto/__init__.mojo", "struct Hi:\n    pass\n");
    const given = [_]core.generated.Given{
        .{ .id = "example/app/protos", .dir = try fx.path(a, "out-app") },
        .{ .id = "example/proto/messages", .dir = try fx.path(a, "out-proto") },
    };

    // --print-cmd: the same paths, nothing written.
    const dry = try staged(a, fx, &given, false);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm", .{}));

    const s = try staged(a, fx, &given, true);
    try std.testing.expectEqual(@as(usize, 2), s.include_dirs.len);
    try std.testing.expectEqualStrings(try fx.path(a, ".mopm/generated/example/app"), s.include_dirs[0]);
    try std.testing.expectEqualStrings(try fx.path(a, ".mopm/generated/example/proto"), s.include_dirs[1]);
    try std.testing.expectEqualStrings(try fx.path(a, ".mopm/generated/example/app/app"), s.root_lib.?);
    for (dry.include_dirs, s.include_dirs) |d, w| try std.testing.expectEqualStrings(w, d);
    try std.testing.expectEqualStrings(s.root_lib.?, dry.root_lib.?);

    try std.testing.expectEqualStrings("from .gen.greet import hi\n", try fx.read(a, ".mopm/generated/example/app/app/__init__.mojo"));
    try std.testing.expectEqualStrings("def s():\n    pass\n", try fx.read(a, ".mopm/generated/example/app/app/util/strings.mojo"));
    try std.testing.expectEqualStrings("def hi():\n    pass\n", try fx.read(a, ".mopm/generated/example/app/app/gen/greet.mojo"));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm/generated/example/app/app/.editor.mojo", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm/generated/example/app/app/gen/.keep", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm/generated/example/app/app/gen/stale.mojo", .{}));
    try std.testing.expectEqualStrings("struct Hi:\n    pass\n", try fx.read(a, ".mopm/generated/example/proto/proto/__init__.mojo"));

    // A second run starts from an empty copy: a file the generator no longer writes is gone.
    try fx.tmp.dir.deleteFile("out-app/greet.mojo");
    try fx.put("out-app/bye.mojo", "def bye():\n    pass\n");
    _ = try staged(a, fx, &given, true);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm/generated/example/app/app/gen/greet.mojo", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(".mopm/generated/example/app/app/gen/stale.mojo", .{}));
    try std.testing.expectEqualStrings("def bye():\n    pass\n", try fx.read(a, ".mopm/generated/example/app/app/gen/bye.mojo"));
}

test "find reads path dependencies at any depth, and dev-dependencies of the project only" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try fx.put("mopm.toml", app_head ++ "\n[dev-dependencies]\n\"example/mid\" = { path = \"mid\" }\n");
    try fx.put("mid/mopm.toml", "[package]\nname = \"example/mid\"\nversion = \"0.1.0\"\nmojo = [\"1.0.0\"]\n\n[dependencies]\n\"example/proto\" = { path = \"../proto\" }\n\n[dev-dependencies]\n\"example/devonly\" = { path = \"../devonly\" }\n");
    try fx.put("proto/mopm.toml", proto_manifest);
    try fx.put("devonly/mopm.toml", "[package]\nname = \"example/devonly\"\nversion = \"0.1.0\"\nmojo = [\"1.0.0\"]\n\n[generated.x]\ngenerator = \"g 1\"\ninputs = [\"x.in\"]\nout = \"src/devonly\"\n");
    const found = (try generated_tree.find(a, fx.root)).packages;
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("example/proto", found[0].full_name);
    try std.testing.expectEqualStrings("proto", found[0].dir);
    try std.testing.expectEqualStrings("src/proto", found[0].lib);
}

test "mopm build precompiles the copy of a library with generated sources, and its programs import it first" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const list = try build_cmd.steps(a, .{
        .package = "app",
        .full_name = "example/app",
        .targets = .{ .lib = "src/app", .bins = &.{.{ .name = "app", .path = "src/main.mojo" }} },
        .prefix = "/e",
        .os = .linux,
        .dep_dirs = &.{ ".mopm/generated/example/app", "../greet/src" },
        .out_dir = "target/build",
        .lib_copy = ".mopm/generated/example/app/app",
    }, try core.link_planner.plan(a, &.{}));
    try std.testing.expectEqual(@as(usize, 2), list.len);
    const lib = list[0].cmd.argv;
    try std.testing.expectEqualStrings("precompile", lib[1]);
    var saw_copy = false;
    for (lib) |arg| {
        try std.testing.expect(!std.mem.eql(u8, arg, "src/app"));
        saw_copy = saw_copy or std.mem.eql(u8, arg, ".mopm/generated/example/app/app");
    }
    try std.testing.expect(saw_copy);
    const bin = list[1].cmd.argv;
    try std.testing.expectEqualStrings("-I", bin[2]);
    try std.testing.expectEqualStrings(".mopm/generated/example/app", bin[3]);
    try std.testing.expectEqualStrings("-I", bin[4]);
    try std.testing.expectEqualStrings("../greet/src", bin[5]);
    try std.testing.expectEqualStrings("-I", bin[6]);
    try std.testing.expectEqualStrings("src", bin[7]);
}

test "mopm run and mopm repl take -I only for the copies; with none, their commands are what they were" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const p = try core.link_planner.plan(a, &.{});
    const run = try mojo_cmd.construct(a, .{ .tool = .run, .prefix = "/e", .os = .linux, .file = "m.mojo", .include_dirs = &.{".mopm/generated/example/app"}, .args = &.{"x"} }, p);
    const want_run = [_][]const u8{ "/e/bin/mojo", "run", "-I", ".mopm/generated/example/app", "m.mojo", "x" };
    try std.testing.expectEqual(want_run.len, run.argv.len);
    for (want_run, run.argv) |w, g| try std.testing.expectEqualStrings(w, g);
    const plain = try mojo_cmd.construct(a, .{ .tool = .run, .prefix = "/e", .os = .linux, .file = "m.mojo" }, p);
    const want_plain = [_][]const u8{ "/e/bin/mojo", "run", "m.mojo" };
    try std.testing.expectEqual(want_plain.len, plain.argv.len);
    for (want_plain, plain.argv) |w, g| try std.testing.expectEqualStrings(w, g);

    const repl = try mojo_cmd.construct(a, .{ .tool = .repl, .prefix = "/e", .os = .linux, .include_dirs = &.{".mopm/generated/example/app"} }, p);
    const want_repl = [_][]const u8{ "/e/bin/mojo", "repl", "-I", ".mopm/generated/example/app" };
    try std.testing.expectEqual(want_repl.len, repl.argv.len);
    for (want_repl, repl.argv) |w, g| try std.testing.expectEqualStrings(w, g);
    const bare = try mojo_cmd.construct(a, .{ .tool = .repl, .prefix = "/e", .os = .linux }, p);
    try std.testing.expectEqual(@as(usize, 2), bare.argv.len);
}
