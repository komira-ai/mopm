//! The previous release (v0.0.172, the last before generated sources) and this code, each way, for `[generated.<id>]` in
//! mopm.toml and for unit graph format 8 (docs/design/generated-sources.md, section 1, "Older and newer readers"): in one process,
//! with no socket and no child process.
//!
//! The previous release is its own code, byte for byte: the readers of its core (manifest, lock, unit graph) vendored under
//! tests/compat/v0.0.172 and built as the module `prev_v0_0_172` (tests/compat/prev_v0_0_172.zig). Every test first checks that each
//! vendored file still hashes to its line of SHA256SUMS, so a run that passes ran the released bytes. The current code is
//! `mopm_core`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const prev = @import("prev_v0_0_172");

const snapshot = "tests/compat/v0.0.172";

/// The repository root: BUILDRULES_TEST_WORK (the target's `data`) in the Buck2 build, else the current directory (the repository
/// root, as `zig build test` runs).
fn rootDir() !std.fs.Dir {
    const path = std.process.getEnvVarOwned(std.testing.allocator, "BUILDRULES_TEST_WORK") catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return std.fs.cwd().openDir(".", .{}),
        else => return err,
    };
    defer std.testing.allocator.free(path);
    return std.fs.cwd().openDir(path, .{});
}

/// Every line of `sums` ("<sha256>  <path>", the path relative to `dir`) names a file that hashes to it, and every file under
/// `<vendored>/<sub>` for each of `subs` (at any depth) has a line: what the module is built from is the released code, unedited.
/// Null when all of this holds; otherwise the first problem.
fn snapshotProblem(a: Allocator, dir: std.fs.Dir, sums: []const u8, vendored: []const u8, subs: []const []const u8) !?[]const u8 {
    const text = dir.readFileAlloc(a, sums, 1 << 20) catch |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ sums, @errorName(e) });
    var listed = std.StringHashMap(void).init(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line.len <= 66 or !std.mem.eql(u8, line[64..66], "  ")) return try std.fmt.allocPrint(a, "not a SHA256SUMS line: {s}", .{line});
        const rel = line[66..];
        const bytes = dir.readFileAlloc(a, rel, 1 << 24) catch |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, @errorName(e) });
        if (!std.mem.eql(u8, line[0..64], try core.install.sha256Hex(a, bytes))) return try std.fmt.allocPrint(a, "{s} does not hash to its line", .{rel});
        try listed.put(rel, {});
    }
    for (subs) |sub| {
        const sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ vendored, sub });
        var sub_dir = dir.openDir(sub_path, .{ .iterate = true }) catch |e| return try std.fmt.allocPrint(a, "{s}/: {s}", .{ sub_path, @errorName(e) });
        defer sub_dir.close();
        var walker = try sub_dir.walk(a);
        defer walker.deinit();
        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            const rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ sub_path, entry.path });
            if (!listed.contains(rel)) return try std.fmt.allocPrint(a, "not in SHA256SUMS: {s}", .{rel});
        }
    }
    return null;
}

const vendored_dirs: []const []const u8 = &.{"core"};

fn verifySnapshot(a: Allocator) !void {
    var root = try rootDir();
    defer root.close();
    try std.testing.expectEqual(@as(?[]const u8, null), try snapshotProblem(a, root, snapshot ++ "/SHA256SUMS", snapshot, vendored_dirs));
}

// Defect it catches: a vendored file edited, added without a line, or deleted, so that the "previous release" the other tests
// run is no longer the released code and a pass proves nothing.
test "a snapshot with an edited, an unlisted (at any depth) or a missing file is refused, naming it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = "pub const x = 1;\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("v/core/toolchain");
    try tmp.dir.writeFile("v/core/x.zig", body);
    try tmp.dir.writeFile("SHA256SUMS", try std.fmt.allocPrint(a, "{s}  v/core/x.zig\n", .{try core.install.sha256Hex(a, body)}));
    const subs: []const []const u8 = &.{"core"};
    try std.testing.expectEqual(@as(?[]const u8, null), try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v", subs));
    try tmp.dir.writeFile("v/core/x.zig", "pub const x = 2;\n");
    try std.testing.expectEqualStrings("v/core/x.zig does not hash to its line", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v", subs)).?);
    try tmp.dir.writeFile("v/core/x.zig", body);
    try tmp.dir.writeFile("v/core/toolchain/extra.json", "{}");
    try std.testing.expectEqualStrings("not in SHA256SUMS: v/core/toolchain/extra.json", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v", subs)).?);
    try tmp.dir.deleteFile("v/core/toolchain/extra.json");
    try tmp.dir.deleteFile("v/core/x.zig");
    try std.testing.expectEqualStrings("v/core/x.zig: FileNotFound", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v", subs)).?);
    try tmp.dir.writeFile("SHA256SUMS", "abc  v/core/x.zig\n");
    try std.testing.expectEqualStrings("not a SHA256SUMS line: abc  v/core/x.zig", (try snapshotProblem(a, tmp.dir, "SHA256SUMS", "v", subs)).?);
}

// Defect it catches: a vendored file of the previous release that no longer hashes to its line, or is missing from the list.
test "the vendored snapshot of the previous release hashes to its SHA256SUMS" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try verifySnapshot(arena_state.allocator());
}

// ---- The previous release reading a manifest with [generated.<id>] ---------------------------------------------------------

// Defect it catches: a previous mopm that reads a manifest with a generator table, drops it, and builds the library without its
// generated sources; and this release failing to read the table it writes.
test "the previous release refuses a mopm.toml with [generated.<id>] by its unknown key; this release reads it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    const text =
        \\[package]
        \\name = "example/alpha"
        \\version = "0.1.0"
        \\mojo = ["1.0.0"]
        \\
        \\[generated.protos]
        \\generator = "tools/gen_protos"
        \\inputs = ["proto/*.proto"]
        \\out = "src/alpha/gen"
        \\
    ;
    var now_diag = core.manifest.Diagnostic{};
    const m = try core.manifest.parse(a, text, &now_diag);
    try std.testing.expectEqual(@as(usize, 1), m.generated.len);
    try std.testing.expectEqualStrings("protos", m.generated[0].id);
    try std.testing.expectEqualStrings("tools/gen_protos", m.generated[0].generator);
    try std.testing.expectEqual(@as(usize, 1), m.generated[0].inputs.len);
    try std.testing.expectEqualStrings("proto/*.proto", m.generated[0].inputs[0]);
    try std.testing.expectEqualStrings("src/alpha/gen", m.generated[0].out);

    // The previous release checks the top-level keys first, so it stops at the table: it never builds a library without the
    // sources its generator makes.
    var diag = prev.manifest.Diagnostic{};
    try std.testing.expectError(error.Invalid, prev.manifest.parse(a, text, &diag));
    try std.testing.expectEqualStrings("unknown key 'generated' in mopm.toml", diag.message);
    try std.testing.expectEqual(@as(u32, 6), diag.pos.line);
    try std.testing.expect(!@hasField(prev.manifest.Manifest, "generated"));
}

// ---- The previous release reading a unit graph of format 8 -----------------------------------------------------------------

const lib_id = "example/alpha@1.0.0#mojo1.0.0/lib";
const generate_id = "generate:example/alpha/protos";

// Defect it catches: a format 8 graph that the previous release's `mopm unit` accepts: it would read the library unit, which
// has no generated list in its reader, and build the library without its generated sources (a library missing modules).
test "the previous release reads a unit graph of format 8 only as far as its format number, which none of its formats is; this release reads it whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    const sha = "a" ** 64;
    const g = core.unit_graph.Graph{
        .unit_graph = core.unit_graph.format_generated,
        .package = "example/alpha@1.0.0",
        .mojo = "1.0.0",
        .toolchain = .{
            .mojo = "1.0.0",
            .subdir = "linux-64",
            .cc_target = "x86_64-linux-gnu",
            .closure_sha256 = sha,
            .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig.tar.xz", .sha256 = sha, .size = 1 },
            .components = &.{},
        },
        .units = &.{
            .{
                .id = generate_id,
                .package = "example/alpha",
                .import = "alpha",
                .version = "1.0.0",
                .kind = "generate",
                .generator = "tools/gen_protos",
                .out = "src/alpha/gen",
                .srcs = &.{.{ .path = "proto/a.proto", .sha256 = sha }},
                .key = "b" ** 64,
            },
            .{
                .id = lib_id,
                .package = "example/alpha",
                .import = "alpha",
                .version = "1.0.0",
                .kind = "lib",
                .root = ".",
                .srcs = &.{.{ .path = "src/alpha/__init__.mojo", .sha256 = sha }},
                .generated = &.{generate_id},
                .key = "c" ** 64,
            },
        },
    };
    const text = try core.unit_graph.render(a, g);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"unit_graph\": 8,") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"generated\": [\"" ++ generate_id ++ "\"]") != null);

    // This release reads it back whole.
    const now = try core.unit_graph.parse(a, text);
    try std.testing.expectEqual(@as(u32, 8), now.unit_graph);
    try std.testing.expectEqual(core.unit_graph.format_generated, now.unit_graph);
    try std.testing.expectEqualStrings("generate", now.units[0].kind);
    try std.testing.expectEqualStrings("tools/gen_protos", now.units[0].generator);
    try std.testing.expectEqualStrings("src/alpha/gen", now.units[0].out);
    try std.testing.expectEqual(@as(usize, 1), now.units[1].generated.len);
    try std.testing.expectEqualStrings(generate_id, now.units[1].generated[0]);

    // The previous release's graph reader takes the file and drops what it does not know; what stops `mopm unit` there is its
    // format check (src/cli/unit_cmd.zig `formatProblem` at the tag), which passes only 6 and 7.
    const old = try prev.unit_graph.parse(a, text);
    try std.testing.expectEqual(@as(u32, 8), old.unit_graph);
    const g0 = prev.unit_graph;
    try std.testing.expect(old.unit_graph != g0.format_version);
    try std.testing.expect(old.unit_graph != g0.format_setting);
    try std.testing.expectEqualStrings(
        "g.json is unit graph format 8; this mopm reads 6 and 7",
        try std.fmt.allocPrint(a, "g.json is unit graph format {d}; this mopm reads {d} and {d}", .{ old.unit_graph, g0.format_version, g0.format_setting }),
    );

    // Without that number the old reader would build the library without its generated sources: its unit has no field for them.
    try std.testing.expect(!@hasField(g0.Unit, "generated"));
    try std.testing.expect(@hasField(core.unit_graph.Unit, "generated"));
    try std.testing.expectEqualStrings(lib_id, old.units[1].id);
    try std.testing.expectEqual(@as(usize, 1), old.units[1].srcs.len);
}

// ---- This release reading what the previous release writes ------------------------------------------------------------------

const root_toml =
    \\[package]
    \\name = "example/app"
    \\version = "1.0.0"
    \\mojo = ["1.0.0"]
    \\
    \\[dependencies]
    \\"example/util" = { path = "util" }
    \\
    \\[targets]
    \\bins = [{ name = "app", path = "src/main.mojo" }]
    \\
;
const util_toml = "[package]\nname = \"example/util\"\nversion = \"0.3.0\"\nmojo = [\"1.0.0\"]\n";
const lock_text =
    \\{"lock_version": 3, "mojo": ["1.0.0"], "toolchain": {"1.0.0": {"linux-64": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}, "channels": ["https://conda.mopm.dev/"], "packages": [
    \\  {"name": "example/util", "version": "0.3.0", "source": "path", "path": "util"}
    \\]}
    \\
;

fn put(dir: std.fs.Dir, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.makePath(d);
    try dir.writeFile(path, bytes);
}

/// The project: the root package example/app (a library, a bin and a test file) and its path dependency example/util.
fn writeProject(dir: std.fs.Dir) !void {
    try put(dir, "src/app/__init__.mojo", "from util import hello\n\ndef run():\n    hello()\n");
    try put(dir, "src/main.mojo", "from app import run\n\ndef main():\n    run()\n");
    try put(dir, "tests/test_app.mojo", "from app import run\n\ndef main():\n    run()\n");
    try put(dir, "util/mopm.toml", util_toml);
    try put(dir, "util/src/util/__init__.mojo", "def hello():\n    pass\n");
}

/// The unit graph of the project in `dir` that the readers of `M` (`prev` or `core`) plan, rendered by the same module.
fn planText(comptime M: type, a: Allocator, dir: []const u8) ![]const u8 {
    var why: []const u8 = "";
    var diag: M.manifest.Diagnostic = .{};
    const m = try M.manifest.parse(a, root_toml, &diag);
    const l = try M.lock.parse(a, lock_text, &why);
    const members = [_]M.install_plan.PathDep{.{ .name = "util", .full_name = "example/util", .version = "0.3.0", .path = "util" }};
    const g = try M.unit_graph.build(a, .{
        .dir = dir,
        .m = m,
        .members = &members,
        .l = l,
        .subdir = "linux-64",
        .mojo = "1.0.0",
        .toolchain = .{
            .mojo = "1.0.0",
            .subdir = "linux-64",
            .cc_target = "x86_64-linux-gnu.2.34",
            .closure_sha256 = "c" ** 64,
            .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig.tar.xz", .sha256 = "f" ** 64, .size = 1 },
            .components = &.{},
        },
    }, &why);
    return M.unit_graph.render(a, g);
}

fn metadataText(comptime M: type, a: Allocator, text: []const u8) ![]const u8 {
    var diag: M.manifest.Diagnostic = .{};
    const m = try M.manifest.parse(a, text, &diag);
    var out = std.ArrayList(u8).init(a);
    try M.manifest.writeJson(m, out.writer());
    return out.items;
}

// Defect it catches: a change for generated sources that moves a unit, a key or a format number of a project with no
// [generated] table, so that every cached build of every existing project is invalidated or a previous mopm refuses its graph.
test "a project with no [generated] table has the same unit graph, byte for byte, in the previous release and this one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir);
    const dir = try tmp.dir.realpathAlloc(a, ".");

    const old_text = try planText(prev, a, dir);
    const new_text = try planText(core, a, dir);
    try std.testing.expectEqualStrings(old_text, new_text);

    // Format 6, with no generate unit and no generated list: what the previous release's `mopm unit` reads.
    const old = try prev.unit_graph.parse(a, old_text);
    try std.testing.expectEqual(prev.unit_graph.format_version, old.unit_graph);
    try std.testing.expect(old.units.len > 1);
    try std.testing.expect(std.mem.indexOf(u8, new_text, "generate") == null);

    // This release reads the previous release's graph and writes the same bytes back.
    const now = try core.unit_graph.parse(a, old_text);
    try std.testing.expectEqual(core.unit_graph.format_version, now.unit_graph);
    try std.testing.expectEqualStrings(old_text, try core.unit_graph.render(a, now));
}

// Defect it catches: `mopm metadata` printing a [generated] section, or changing any other line, for a manifest that has none.
test "the previous release and this one print the same metadata for a manifest with no [generated] table; this one prints the same with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try verifySnapshot(a);

    const old_json = try metadataText(prev, a, root_toml);
    const new_json = try metadataText(core, a, root_toml);
    try std.testing.expectEqualStrings(old_json, new_json);
    try std.testing.expect(std.mem.indexOf(u8, new_json, "generated") == null);

    // The same manifest with a generator table prints the same lines: the table is not part of a package's metadata.
    const with_table = root_toml ++ "\n[generated.protos]\ngenerator = \"tools/gen_protos\"\ninputs = [\"proto/*.proto\"]\nout = \"src/app/gen\"\n";
    try std.testing.expectEqualStrings(old_json, try metadataText(core, a, with_table));
}
