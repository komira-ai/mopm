//! Tests of the source digest in `mopm pack` and `mopm publish` (publish_cmd.zig, src/core/source_digest.zig): what `prepare`
//! packs and what it says when the package has no library directory. A package is written to a temporary directory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const conda = core.conda;
const source_digest = core.source_digest;
const publish_cmd = @import("publish_cmd.zig");

const manifest_text = "[package]\nname = \"example/demo\"\nversion = \"1.0.0\"\nmojo = [\"1.0.0\"]\n";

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

    fn flags(fx: Fx, a: Allocator, compiler: []const u8) !publish_cmd.Flags {
        return .{
            .compiler = compiler,
            .manifest = try std.fs.path.join(a, &.{ fx.root, "pkg/mopm.toml" }),
            .mojoc = try a.dupe(publish_cmd.Mojoc, &.{.{ .subdir = "noarch", .path = try std.fs.path.join(a, &.{ fx.root, "demo.mojoc" }) }}),
        };
    }
};

/// What `prepare` writes to stderr when it refuses: for the call, stderr is a file at the top of the temporary directory,
/// outside the package, and it is restored before this returns.
fn refusalOf(a: Allocator, fx: Fx, cmd: publish_cmd.Cmd) ![]const u8 {
    const posix = std.posix;
    {
        const file = try fx.tmp.dir.createFile("stderr.txt", .{});
        defer file.close();
        const saved = try posix.dup(posix.STDERR_FILENO);
        defer posix.close(saved);
        try posix.dup2(file.handle, posix.STDERR_FILENO);
        defer posix.dup2(saved, posix.STDERR_FILENO) catch {};
        try std.testing.expect((try publish_cmd.prepare(a, cmd, try fx.flags(a, "1.0.0"))) == null);
    }
    return fx.tmp.dir.readFileAlloc(a, "stderr.txt", 1 << 16);
}

fn setup(fx: Fx) !void {
    try fx.put("pkg/mopm.toml", manifest_text);
    try fx.put("demo.mojoc", "the mojoc");
}

test "a package with a library directory is packed with the digest of its sources, the same for every compiler" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);
    try fx.put("pkg/src/demo/lib.mojo", "def f(): pass\n");
    try fx.put("pkg/src/demo/util/helpers.mojo", "def g(): pass\n");

    const one = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    const two = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.1.0"))).?;
    try std.testing.expect(one.note == null and two.note == null);

    // The digest is what the core computes for these files, and it is in the metadata, so the hash the commit declares is that
    // of metadata that carries it, for either compiler.
    const digest = (try source_digest.ofPackage(a, one.m, try std.fs.path.join(a, &.{ fx.root, "pkg" }), "mopm.toml")).digest;
    const want = try conda.pack(a, .{ .name = "example/demo", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc", .source_sha256 = &digest });
    try std.testing.expectEqualSlices(u8, want.bytes, one.packs[0].bytes);
    try std.testing.expectEqualSlices(u8, &one.packs[0].manifest_sha256, &two.packs[0].manifest_sha256);
    try std.testing.expect(!std.mem.eql(u8, one.packs[0].file_name, two.packs[0].file_name));
    const without = try conda.pack(a, .{ .name = "example/demo", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc" });
    try std.testing.expect(!std.mem.eql(u8, &without.manifest_sha256, &one.packs[0].manifest_sha256));

    // A change of a source is a change of the digest, hence of the metadata.
    try fx.put("pkg/src/demo/util/helpers.mojo", "def g(): return\n");
    const changed = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(!std.mem.eql(u8, &changed.packs[0].manifest_sha256, &one.packs[0].manifest_sha256));
}

test "a package with no library directory is packed with no digest, and the note says so, exactly" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);

    const prep = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expectEqualStrings("note: src/demo does not exist, so example/demo 1.0.0 carries no source digest; a build for another Mojo can then never be added to this version", prep.note.?);
    // The bytes are those of a package packed before there was a digest.
    const plain = try conda.pack(a, .{ .name = "example/demo", .version = "1.0.0", .compiler = "1.0.0", .subdir = "noarch", .mojoc = "the mojoc" });
    try std.testing.expectEqualSlices(u8, plain.bytes, prep.packs[0].bytes);
}

test "the library directory is the one [targets] lib names, and a program source counts" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);
    try fx.put("pkg/mopm.toml", manifest_text ++ "\n[targets]\nlib = { path = \"lib/demo\" }\nbins = [{ name = \"tool\", path = \"tools/tool.mojo\" }]\n");
    try fx.put("pkg/tools/tool.mojo", "def main(): pass\n");

    // src/demo is not named, lib/demo is not there: no digest.
    try fx.put("pkg/src/demo/lib.mojo", "not the library\n");
    const none = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(std.mem.startsWith(u8, none.note.?, "note: lib/demo does not exist, so example/demo 1.0.0 carries"));

    try fx.put("pkg/lib/demo/lib.mojo", "def f(): pass\n");
    const first = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(first.note == null);
    try fx.put("pkg/tools/tool.mojo", "def main(): return\n");
    const second = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(!std.mem.eql(u8, &first.packs[0].manifest_sha256, &second.packs[0].manifest_sha256));
}

test "a library directory with something that is not a source is refused before anything is packed" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);
    try fx.put("pkg/src/demo/lib.mojo", "def f(): pass\n");
    try fx.tmp.dir.symLink("/dev/null", "pkg/src/demo/null.mojo", .{});
    try std.testing.expect((try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))) == null);
}

test "a library source that reads the build setting is not packed; with entry = true it is, and a module-level read still is not" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);
    try fx.put("pkg/src/demo/pool.mojo", "def size() -> Int:\n    comptime r = get_defined_string[\"MOPM_RUNS_ON\", \"\"]()\n    return 1\n");
    try std.testing.expect((try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))) == null);

    try fx.put("pkg/mopm.toml", manifest_text ++ "\n[targets]\nlib = { path = \"src/demo\", entry = true }\n");
    const prep = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expectEqual(@as(usize, 1), prep.packs.len);
    try std.testing.expect(prep.m.targets.lib_entry);

    try fx.put("pkg/src/demo/setting.mojo", "comptime HOST = get_defined_string[\"MOPM_HOST\", \"\"]()\n");
    try std.testing.expect((try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))) == null);
}

test "a package with generated sources: a file below an out is not packed; without one, the output is in no digest" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var fx = try Fx.init(a);
    defer fx.tmp.cleanup();
    try setup(fx);
    try fx.put("pkg/mopm.toml", manifest_text ++ "\n[generated.protos]\ngenerator = \"protoc-gen-mojo 0.3.1\"\ninputs = [\"proto/*.proto\"]\nout = \"src/demo/gen\"\n");
    try fx.put("pkg/src/demo/__init__.mojo", "def f(): pass\n");
    try fx.put("pkg/proto/greet.proto", "message Hi {}\n");

    const one = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(one.note == null);
    // The bytes a generator wrote, kept outside the package, change nothing packed.
    try fx.put("gen-out/greet.mojo", "def hi(): pass\n");
    const two = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expectEqualSlices(u8, one.packs[0].bytes, two.packs[0].bytes);
    // An input is a source: a change of it is a change of the digest.
    try fx.put("pkg/proto/greet.proto", "message Hi { string name = 1; }\n");
    const three = (try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))).?;
    try std.testing.expect(!std.mem.eql(u8, &one.packs[0].manifest_sha256, &three.packs[0].manifest_sha256));

    // A copy of the output committed below the out: refused before anything is packed, by pack and by publish.
    try fx.put("pkg/src/demo/gen/greet.mojo", "def hi(): pass\n");
    try std.testing.expect((try publish_cmd.prepare(a, .pack, try fx.flags(a, "1.0.0"))) == null);
    try std.testing.expect((try publish_cmd.prepare(a, .publish, try fx.flags(a, "1.0.0"))) == null);
    // The refusal is this line, exactly, and nothing else is written.
    const want = try std.fmt.allocPrint(a, "mopm: {s}/pkg/mopm.toml: source digest: src/demo/gen/greet.mojo is in the tree, but src/demo/gen is the output of [generated.protos]; generated sources are not committed: delete it\n", .{fx.root});
    try std.testing.expectEqualStrings(want, try refusalOf(a, fx, .pack));
    try std.testing.expectEqualStrings(want, try refusalOf(a, fx, .publish));
}
