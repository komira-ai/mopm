//! `[generated.<id>]` in mopm.toml and the checks of a generator's output (src/core/generated.zig;
//! docs/design/generated-sources.md, sections 1 and 2). The refusals of mopm.toml with a position are goldens in
//! tests/manifest/invalid/generated_*; this file holds what a golden cannot show: the parsed table, the path helpers, the
//! `--generated` value, each refusal of an output directory, and the committed-file search. mopm_core.zig runs it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const generated = @import("generated.zig");

const head = "[package]\nname = \"example/app\"\nversion = \"0.1.0\"\n";
const protos = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\", \"buf.yaml\"]\nout = \"src/app/gen\"\n";

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

fn parse(a: Allocator, text: []const u8) !manifest.Manifest {
    var diag: manifest.Diagnostic = .{};
    return manifest.parse(a, text, &diag) catch |e| {
        std.debug.print("refused at {d}:{d}: {s}\n", .{ diag.pos.line, diag.pos.col, diag.message });
        return e;
    };
}

fn refusal(a: Allocator, text: []const u8) ![]const u8 {
    var diag: manifest.Diagnostic = .{};
    if (manifest.parse(a, text, &diag)) |_| return error.TestUnexpectedResult else |e| if (e != error.Invalid) return e;
    return std.fmt.allocPrint(a, "{d}:{d}: {s}", .{ diag.pos.line, diag.pos.col, diag.message });
}

test "a [generated.<id>] table is read with its generator, inputs and out; tables keep their order and metadata does not print them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a, head ++ protos ++ "\n[generated.schema]\ngenerator = \"flatc-mojo 2.0.0\"\ninputs = [\"schema/**\"]\nout = \"src/app/schema\"\n");
    try std.testing.expectEqual(@as(usize, 2), m.generated.len);
    try std.testing.expectEqualStrings("protos", m.generated[0].id);
    try std.testing.expectEqualStrings("protoc-gen-mojo 0.3.1", m.generated[0].generator);
    try std.testing.expectEqual(@as(usize, 2), m.generated[0].inputs.len);
    try std.testing.expectEqualStrings("proto/*.proto", m.generated[0].inputs[0]);
    try std.testing.expectEqualStrings("buf.yaml", m.generated[0].inputs[1]);
    try std.testing.expectEqualStrings("src/app/gen", m.generated[0].out);
    try std.testing.expectEqualStrings("schema", m.generated[1].id);
    try std.testing.expectEqualStrings("src/app/schema", m.generated[1].out);

    // `mopm metadata` prints what it printed before: the same JSON as the manifest without the tables.
    var with = std.ArrayList(u8).init(a);
    try manifest.writeJson(m, with.writer());
    var without = std.ArrayList(u8).init(a);
    try manifest.writeJson(try parse(a, head), without.writer());
    try std.testing.expectEqualStrings(without.items, with.items);
}

test "out may be the library directory itself, also one [targets] lib names; a manifest without the table has none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const whole = try parse(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"p.proto\"]\nout = \"src/app\"\n");
    try std.testing.expectEqualStrings("src/app", whole.generated[0].out);
    const named = try parse(a, head ++ "\n[targets]\nlib = { path = \"./lib//app\" }\n\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"p.proto\"]\nout = \"lib/app/gen\"\n");
    try std.testing.expectEqualStrings("lib/app/gen", named.generated[0].out);
    try std.testing.expectEqualStrings("lib/app", try manifest.libraryDir(a, named));
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, head)).generated.len);
}

test "each missing or empty key of a table is refused, and the refusal names the table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("5:1: [generated.protos] needs a 'generator': the generator's name and version", try refusal(a, head ++ "\n[generated.protos]\ninputs = [\"p.proto\"]\nout = \"src/app/gen\"\n"));
    try std.testing.expectEqualStrings("6:1: 'generator' in [generated.protos] must not be empty", try refusal(a, head ++ "\n[generated.protos]\ngenerator = \" \"\ninputs = [\"p.proto\"]\nout = \"src/app/gen\"\n"));
    try std.testing.expectEqualStrings("5:1: [generated.protos] needs 'inputs': the package's files the generator reads", try refusal(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\nout = \"src/app/gen\"\n"));
    try std.testing.expectEqualStrings("5:1: [generated.protos] needs an 'out': the directory the generator's output becomes", try refusal(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"p.proto\"]\n"));
    try std.testing.expectEqualStrings("8:1: 'out' in [generated.protos]: \"../app\" leaves the package with '..'", try refusal(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"p.proto\"]\nout = \"../app\"\n"));
    try std.testing.expectEqualStrings("7:1: 'inputs' in [generated.protos]: \"/etc/p.proto\" is absolute; write it relative to the package", try refusal(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"/etc/p.proto\"]\nout = \"src/app/gen\"\n"));
    try std.testing.expectEqualStrings("1:1: 'generated' in mopm.toml must be a table, not a string", try refusal(a, "generated = \"protos\"\n" ++ head));
}

test "an out above the library directory, a sibling of it, or in another package's tree is refused; one below the default library is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const table = "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"p.proto\"]\nout = ";
    try std.testing.expectEqualStrings("8:1: 'out' in [generated.protos]: \"src\" is not the library directory src/app or below it; mopm unit build stages a library from below its root", try refusal(a, head ++ table ++ "\"src\"\n"));
    try std.testing.expectEqualStrings("8:1: 'out' in [generated.protos]: \"src/application\" is not the library directory src/app or below it; mopm unit build stages a library from below its root", try refusal(a, head ++ table ++ "\"src/application\"\n"));
    _ = try parse(a, head ++ table ++ "\"src/app/a/b\"\n");
}

test "an input under any table's out is refused, the literal part of a glob too; an input beside an out is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const two = "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"proto/*.proto\"]\nout = \"src/app/gen\"\n\n[generated.schema]\ngenerator = \"f 2\"\ninputs = [\"src/app/gen/x/**\"]\nout = \"src/app/schema\"\n";
    try std.testing.expectEqualStrings("12:1: 'inputs' in [generated.schema]: \"src/app/gen/x/**\" lies under \"src/app/gen\", the out of [generated.protos]; a generator's output is never an input", try refusal(a, head ++ two));
    _ = try parse(a, head ++ "\n[generated.protos]\ngenerator = \"g 1\"\ninputs = [\"src/app/generator.toml\"]\nout = \"src/app/gen\"\n");
}

test "libraryDir, atOrBelow and literalPath compare whole segments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("src/app", try manifest.libraryDir(a, try parse(a, head)));
    try std.testing.expect(manifest.atOrBelow("src/app", "src/app"));
    try std.testing.expect(manifest.atOrBelow("src/app/gen", "src/app"));
    try std.testing.expect(!manifest.atOrBelow("src/application", "src/app"));
    try std.testing.expect(!manifest.atOrBelow("src", "src/app"));
    try std.testing.expect(manifest.atOrBelow("anything", ""));
    try std.testing.expectEqualStrings("proto", manifest.literalPath("proto/*.proto"));
    try std.testing.expectEqualStrings("a/b", manifest.literalPath("a/b/**/c"));
    try std.testing.expectEqualStrings("", manifest.literalPath("*.proto"));
    try std.testing.expectEqualStrings("buf.yaml", manifest.literalPath("buf.yaml"));
}

test "--generated <id>=<dir> splits at the first '='; a value with no '=' or an empty side is no value" {
    const g = generated.parseGiven("example/app/protos=out/a=b").?;
    try std.testing.expectEqualStrings("example/app/protos", g.id);
    try std.testing.expectEqualStrings("out/a=b", g.dir);
    try std.testing.expect(generated.parseGiven("protos") == null);
    try std.testing.expect(generated.parseGiven("=dir") == null);
    try std.testing.expect(generated.parseGiven("protos=") == null);
}

/// The refusal of the output at `rel` below `root`, with the out `out` (relative to the package).
fn problemOf(a: Allocator, root: []const u8, rel: []const u8, out: []const u8) !?[]const u8 {
    const dir = try std.fs.path.join(a, &.{ root, rel });
    return generated.outputProblem(a, .{ .id = "protos", .dir = dir }, &.{out});
}

fn expectProblem(a: Allocator, root: []const u8, rel: []const u8, out: []const u8, comptime tail: []const u8, args: anytype) !void {
    const dir = try std.fs.path.join(a, &.{ root, rel });
    const want = try std.fmt.allocPrint(a, "--generated protos={s}: " ++ tail, .{dir} ++ args);
    const got = (try problemOf(a, root, rel, out)) orelse {
        std.debug.print("accepted, want: {s}\n", .{want});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(want, got);
}

test "an output directory of .mojo files at any depth is accepted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "ok/greet.mojo", "def hi():\n    pass\n");
    try put(tmp.dir, "ok/v1/types.mojo", "struct T:\n    pass\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    try std.testing.expect((try problemOf(a, root, "ok", "src/app/gen")) == null);
}

test "each output that plan would not take as library sources is refused with the entry it found" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");

    try expectProblem(a, root, "missing", "src/app/gen", "{0s} is not a directory (FileNotFound); give the directory the generator wrote", .{});
    try put(tmp.dir, "file.mojo", "x\n");
    try expectProblem(a, root, "file.mojo", "src/app/gen", "{0s} is not a directory (NotDir); give the directory the generator wrote", .{});

    try tmp.dir.makePath("empty");
    try expectProblem(a, root, "empty", "src/app/gen", "{0s} is empty; the generator wrote no file", .{});

    try put(tmp.dir, "link/a.mojo", "x\n");
    try tmp.dir.symLink("a.mojo", "link/b.mojo", .{});
    try expectProblem(a, root, "link", "src/app/gen", "b.mojo is a symbolic link; the output is the generator's files themselves", .{});

    try put(tmp.dir, "dot/.cache.mojo", "x\n");
    try expectProblem(a, root, "dot", "src/app/gen", ".cache.mojo starts with '.'; plan never takes such a name as a library source", .{});
    try put(tmp.dir, "dotdir/.d/a.mojo", "x\n");
    try expectProblem(a, root, "dotdir", "src/app/gen", ".d starts with '.'; plan never takes such a name as a library source", .{});

    try put(tmp.dir, "notmojo/a.mojo", "x\n");
    try put(tmp.dir, "notmojo/sub/descriptor.bin", "x\n");
    try expectProblem(a, root, "notmojo", "src/app/gen", "sub/descriptor.bin is not a .mojo file; a library source is Mojo", .{});

    try put(tmp.dir, "testname/greet.mojo", "x\n");
    try put(tmp.dir, "testname/tests/test_greet.mojo", "x\n");
    try expectProblem(a, root, "testname", "src/app/gen", "tests/test_greet.mojo would be src/app/gen/tests/test_greet.mojo, a test file of its package, which plan leaves out of a library", .{});
    // Names that are not test files by the convention are sources: a test_ file outside tests/, a helper inside it.
    try put(tmp.dir, "nottest/test_greet.mojo", "x\n");
    try put(tmp.dir, "nottest/tests/helpers.mojo", "x\n");
    try std.testing.expect((try problemOf(a, root, "nottest", "src/app/gen")) == null);

    try put(tmp.dir, "emptysub/a.mojo", "x\n");
    try tmp.dir.makePath("emptysub/v2");
    try expectProblem(a, root, "emptysub", "src/app/gen", "v2 is an empty directory", .{});

    // Anything else (here a named pipe) is neither a file nor a directory.
    if (comptime builtin.os.tag == .linux) {
        try tmp.dir.makePath("pipe");
        const at = try std.fs.path.joinZ(a, &.{ root, "pipe", "p.mojo" });
        try std.testing.expectEqual(@as(usize, 0), std.os.linux.mknodat(std.os.linux.AT.FDCWD, at, std.os.linux.S.IFIFO | 0o644, 0));
        try expectProblem(a, root, "pipe", "src/app/gen", "p.mojo is a named pipe, neither a file nor a directory", .{});
    }
}

test "copyOutput copies every file at its path below the destination" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "out/greet.mojo", "def hi():\n    pass\n");
    try put(tmp.dir, "out/v1/types.mojo", "struct T:\n    pass\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    try generated.copyOutput(a, try std.fs.path.join(a, &.{ root, "out" }), try std.fs.path.join(a, &.{ root, "stage/app/gen" }));
    try std.testing.expectEqualStrings("def hi():\n    pass\n", try tmp.dir.readFileAlloc(a, "stage/app/gen/greet.mojo", 1 << 10));
    try std.testing.expectEqualStrings("struct T:\n    pass\n", try tmp.dir.readFileAlloc(a, "stage/app/gen/v1/types.mojo", 1 << 10));
}

test "committedFile finds the first file below an out in sorted order, of any kind and depth; empty directories and a missing out are none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    try std.testing.expect((try generated.committedFile(a, root, "src/app/gen")) == null);
    try tmp.dir.makePath("src/app/gen/a/b");
    try std.testing.expect((try generated.committedFile(a, root, "src/app/gen")) == null);
    try put(tmp.dir, "src/app/gen/z.txt", "x\n");
    try put(tmp.dir, "src/app/gen/a/b/greet.mojo", "x\n");
    try std.testing.expectEqualStrings("src/app/gen/a/b/greet.mojo", (try generated.committedFile(a, root, "src/app/gen")).?);
    try std.testing.expectEqualStrings(
        "src/app/gen/a/b/greet.mojo is in the tree, but src/app/gen is the output of [generated.protos]; generated sources are not committed: delete it",
        try generated.committedMessage(a, "src/app/gen/a/b/greet.mojo", "src/app/gen", "protos"),
    );
}
