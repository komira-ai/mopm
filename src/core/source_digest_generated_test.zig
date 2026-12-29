//! The source digest of a package with generated sources (src/core/source_digest.zig; docs/design/generated-sources.md,
//! section 4): each table's inputs are lines of it, the bytes a generator writes are not, a file in the tree below an `out`
//! is refused, and a library directory that is all output need not exist. In a file of its own so source_digest.zig stays
//! small; mopm_core.zig runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const manifest = @import("manifest.zig");
const source_digest = @import("source_digest.zig");

const head = "[package]\nname = \"example/fx\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n";
const table_below = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\", \"src/fx/gen.toml\"]\nout = \"src/fx/gen\"\n";
const table_all = "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\"]\nout = \"src/fx\"\n";

fn put(dir: std.fs.Dir, rel: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(rel)) |d| try dir.makePath(d);
    try dir.writeFile(rel, bytes);
}

fn hexOf(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

fn outcome(a: Allocator, tmp: *std.testing.TmpDir, text: []const u8) !source_digest.Outcome {
    try put(tmp.dir, "mopm.toml", text);
    var diag: manifest.Diagnostic = .{};
    const m = try manifest.parse(a, text, &diag);
    return source_digest.ofPackage(a, m, try tmp.dir.realpathAlloc(a, "."), "mopm.toml");
}

test "the inputs of a table are lines of the digest, once each, computed here by hand; the output is in no line" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/fx/__init__.mojo", "init");
    try put(tmp.dir, "src/fx/gen.toml", "options");
    try put(tmp.dir, "proto/a.proto", "alpha");
    try put(tmp.dir, "proto/b.proto", "beta");
    try put(tmp.dir, "proto/notes.txt", "not an input");
    const text = head ++ table_below;
    const got = (try outcome(a, &tmp, text)).digest;
    // src/fx/gen.toml is below the library directory: a line of it already, not a second line.
    const lines = try std.fmt.allocPrint(a, "{s} mopm.toml\n{s} proto/a.proto\n{s} proto/b.proto\n{s} src/fx/__init__.mojo\n{s} src/fx/gen.toml\n", .{
        hexOf(text), hexOf("alpha"), hexOf("beta"), hexOf("init"), hexOf("options"),
    });
    try std.testing.expectEqualStrings(&hexOf(lines), &got);

    // The generator's output, wherever the build system keeps it outside the tree, does not move the digest.
    try put(tmp.dir, "build/gen/greet.mojo", "def hi(): pass\n");
    try std.testing.expectEqualStrings(&got, &(try outcome(a, &tmp, text)).digest);
    try put(tmp.dir, "build/gen/greet.mojo", "def hi(): return\n");
    try std.testing.expectEqualStrings(&got, &(try outcome(a, &tmp, text)).digest);

    // An input's bytes do, and so does the generator's version, which the manifest's line holds.
    try put(tmp.dir, "proto/b.proto", "beta 2");
    try std.testing.expect(!std.mem.eql(u8, &got, &(try outcome(a, &tmp, text)).digest));
    try put(tmp.dir, "proto/b.proto", "beta");
    const newer = head ++ "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.2\"\ninputs = [\"proto/*.proto\", \"src/fx/gen.toml\"]\nout = \"src/fx/gen\"\n";
    try std.testing.expect(!std.mem.eql(u8, &got, &(try outcome(a, &tmp, newer)).digest));
}

test "a library directory that is all output need not exist: the digest is of the manifest and the inputs" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "proto/a.proto", "alpha");
    const text = head ++ table_all;
    const got = (try outcome(a, &tmp, text)).digest;
    const lines = try std.fmt.allocPrint(a, "{s} mopm.toml\n{s} proto/a.proto\n", .{ hexOf(text), hexOf("alpha") });
    try std.testing.expectEqualStrings(&hexOf(lines), &got);
    // Without a table, the same tree has no library: no digest.
    try std.testing.expectEqualStrings("src/fx", (try outcome(a, &tmp, head)).no_library);
}

test "a file in the tree below an out is refused, naming it, the out and the table; an empty directory there is not" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/fx/__init__.mojo", "init");
    try put(tmp.dir, "src/fx/gen.toml", "options");
    try put(tmp.dir, "proto/a.proto", "alpha");
    try tmp.dir.makePath("src/fx/gen/v1");
    _ = (try outcome(a, &tmp, head ++ table_below)).digest;
    try put(tmp.dir, "src/fx/gen/v1/greet.mojo", "def hi(): pass\n");
    try std.testing.expectEqualStrings(
        "source digest: src/fx/gen/v1/greet.mojo is in the tree, but src/fx/gen is the output of [generated.protos]; generated sources are not committed: delete it",
        (try outcome(a, &tmp, head ++ table_below)).bad,
    );
}

test "an input pattern that matches nothing, or reaches through a link, is refused naming it and the table" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try put(tmp.dir, "src/fx/__init__.mojo", "init");
    try put(tmp.dir, "src/fx/gen.toml", "options");
    try std.testing.expectEqualStrings(
        "source digest: input \"proto/*.proto\" of [generated.protos] matches no file",
        (try outcome(a, &tmp, head ++ table_below)).bad,
    );
    try put(tmp.dir, "elsewhere/a.proto", "alpha");
    try tmp.dir.symLink("elsewhere", "proto", .{ .is_directory = true });
    try std.testing.expectEqualStrings(
        "source digest: input \"proto/*.proto\" of [generated.protos] is a symbolic link or passes through one",
        (try outcome(a, &tmp, head ++ table_below)).bad,
    );
}
