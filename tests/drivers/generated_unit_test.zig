//! Generated sources through the command line, from `mopm lock` to `mopm unit build` (docs/design/generated-sources.md,
//! sections 2 and 3; spec/unit-graph.md, "Generated sources" and "Running a unit"), with a stand-in compiler
//! (tests/drivers/fake_toolchain.zig) behind the `mojo_compile` shim (tests/drivers/mojo_compile_shim.zig).
//!
//! The package `example/genapp` has a hand-written `src/genapp/__init__.mojo` and the table `[generated.protos]`, whose
//! output becomes `src/genapp/gen`. What it checks, each against what the user sees (the exit status, standard error, the
//! graph, the staged tree):
//!   1. A copy of the output committed below the out: `mopm plan --unit-graph` ends 4 with the refusal, exactly, and
//!      writes no graph.
//!   2. Without it: the graph is format 8, has the unit `generate:example/genapp/protos` (its generator, its out, its
//!      input), and the library names it in `generated`.
//!   3. `mopm unit build` of the library without `--generated` ends 4 naming the missing option; with a `<dir>` that is no
//!      output (a file that is not `.mojo`) it ends 4 naming the file; with `--generated` on the test unit it ends 4; the
//!      `generate` unit itself ends 4; a malformed `--generated` is a usage error (2).
//!   4. With the output: the library is built (exit 0), from a staged tree that holds the hand-written file and the output
//!      below `gen/`, and the tree itself still holds no output.
//!
//! Run by Buck2 as //:generated_unit on every pull request; MOPM is the built CLI, FAKE_TOOLCHAIN the stand-in compiler,
//! MOJO_COMPILE_SHIM the wrapper.

const std = @import("std");
const builtin = @import("builtin");
const h = @import("harness.zig");
const mojo_env = @import("mojo_env.zig");
const Allocator = std.mem.Allocator;

const manifest =
    \\[package]
    \\name = "example/genapp"
    \\version = "1.0.0"
    \\mojo = ["1.0.0"]
    \\
    \\[generated.protos]
    \\generator = "fixture-gen 1"
    \\inputs = ["schema/*.txt"]
    \\out = "src/genapp/gen"
    \\
;

const lib_id = "example/genapp@1.0.0#mojo1.0.0/lib";
const gen_id = "generate:example/genapp/protos";
const test_id = "example/genapp@1.0.0#mojo1.0.0/test:tests/test_genapp.mojo";

const Ctx = struct {
    a: Allocator,
    rep: *h.Report,
    mopm: []const u8,
    env: std.process.EnvMap,

    fn mopmRun(c: *Ctx, dir: []const u8, args: []const []const u8) !h.Ran {
        const argv = try c.a.alloc([]const u8, args.len + 1);
        argv[0] = c.mopm;
        @memcpy(argv[1..], args);
        return h.run(c.a, argv, &c.env, .{ .cwd = dir });
    }

    fn must(c: *Ctx, what: []const u8, r: h.Ran) !void {
        if (r.signaled or r.code != 0) {
            std.debug.print("FAIL {s}: exit {d}\n{s}\n", .{ what, r.code, r.text });
            c.rep.failures += 1;
            return error.Fatal;
        }
        std.debug.print("ok   {s}\n", .{what});
    }

    fn ends(c: *Ctx, what: []const u8, r: h.Ran, code: u8, text: []const u8) !void {
        c.rep.check(what, !r.signaled and r.code == code and h.contains(r.text, text), try h.fmt(c.a, "exit {d}, want {d} and {s}: {s}", .{ r.code, code, text, r.text }));
    }
};

fn exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

test "generated_unit: mopm plan and mopm unit build of a library with generated sources" {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    var rep = h.Report{};
    run(a, &rep) catch |e| switch (e) {
        error.Fatal => {},
        else => return e,
    };
    try rep.finish();
}

fn run(a: Allocator, rep: *h.Report) !void {
    // The graph and the unit build are made for linux-64, the platform of the farm (as tests/drivers/native_workspace_test.zig).
    if (!(builtin.os.tag == .linux and builtin.cpu.arch == .x86_64)) {
        std.debug.print("SKIP generated_unit: the unit graph steps run on linux-64 only, and this is {s}-{s}\n", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
        return;
    }
    const cwd = std.fs.cwd();
    const fake = try h.toolPathAbs(a, "FAKE_TOOLCHAIN");
    const work = try h.join(a, &.{ try h.toolPathAbs(a, "BUILDRULES_TEST_WORK"), "generated_unit" });
    try cwd.makePath(work);

    // The stand-in compiler, and the toolchain directory `mopm unit` runs: the shim and its configuration.
    const stand_tc = try h.join(a, &.{ work, "standin_tc" });
    try cwd.makePath(try h.join(a, &.{ stand_tc, "lib" }));
    try cwd.makePath(try h.join(a, &.{ stand_tc, "bin" }));
    try cwd.copyFile(fake, cwd, try h.join(a, &.{ stand_tc, "bin/mojo" }), .{});
    try chmodX(try h.join(a, &.{ stand_tc, "bin/mojo" }));
    const m = try mojo_env.Mojo.initAt(a, stand_tc);
    var env = try m.freshEnv();
    env.remove("MOPM_TOKEN");
    var c = Ctx{ .a = a, .rep = rep, .mopm = try h.toolPathAbs(a, "MOPM"), .env = env };

    const tc = try h.join(a, &.{ work, "tc" });
    try cwd.makePath(try h.join(a, &.{ tc, "lib" }));
    try cwd.copyFile(try h.toolPathAbs(a, "MOJO_COMPILE_SHIM"), cwd, try h.join(a, &.{ tc, "mojo_compile" }), .{});
    try chmodX(try h.join(a, &.{ tc, "mojo_compile" }));
    const log = try h.join(a, &.{ work, "mojo_compile.log" });
    try h.writeFile(try h.join(a, &.{ tc, "mojo_compile.conf" }), try h.fmt(a, "mojo={s}/bin/mojo\nlog={s}\n", .{ stand_tc, log }));

    // The package, and the generator's output outside it.
    const ws = try h.join(a, &.{ work, "ws" });
    try h.writeFile(try h.join(a, &.{ ws, "mopm.toml" }), manifest);
    try h.writeFile(try h.join(a, &.{ ws, "schema/greeting.txt" }), "greeting: hello, generated!\n");
    try h.writeFile(try h.join(a, &.{ ws, "src/genapp/__init__.mojo" }), "from .gen.greeting import greeting\n");
    try h.writeFile(try h.join(a, &.{ ws, "tests/test_genapp.mojo" }), "from genapp import greeting\n\ndef test_greeting() raises:\n    pass\n");
    const out = try h.join(a, &.{ work, "gen_out" });
    try h.writeFile(try h.join(a, &.{ out, "__init__.mojo" }), "\n");
    try h.writeFile(try h.join(a, &.{ out, "greeting.mojo" }), "def greeting() -> String:\n    return \"hello, generated!\"\n");

    var r = try c.mopmRun(ws, &.{"lock"});
    try c.must("mopm lock (no dependencies, offline)", r);

    // 1. A committed copy of the output: exit 4, the refusal exactly, no graph.
    const graph = try h.join(a, &.{ work, "graph.json" });
    try h.writeFile(try h.join(a, &.{ ws, "src/genapp/gen/greeting.mojo" }), "def greeting() -> String:\n    return \"stale\"\n");
    const plan = [_][]const u8{ "plan", "--unit-graph", "--locked", "--mojo", "1.0.0", "--subdir", "linux-64", "-o", graph };
    r = try c.mopmRun(ws, &plan);
    try c.ends("plan: a file below the out ends 4 with the refusal, exactly", r, 4, "error: src/genapp/gen/greeting.mojo is in the tree, but src/genapp/gen is the output of [generated.protos]; generated sources are not committed: delete it\n");
    rep.check("plan: and writes no graph", !exists(graph), "graph.json exists");
    try cwd.deleteTree(try h.join(a, &.{ ws, "src/genapp/gen" }));

    // 2. The graph: format 8, the generate unit, the library's list.
    r = try c.mopmRun(ws, &plan);
    try c.must("mopm plan --unit-graph of a package with [generated.protos]", r);
    const text = try h.readFile(a, graph);
    const parsed = try h.parseJson(a, text);
    rep.check("the graph is format 8", if (parsed.object.get("unit_graph")) |v| v == .integer and v.integer == 8 else false, text);
    rep.check("the generate unit names its generator, its out and its input", h.contains(text, "\"id\": \"" ++ gen_id ++ "\"") and h.contains(text, "\"generator\": \"fixture-gen 1\"") and h.contains(text, "\"out\": \"src/genapp/gen\"") and h.contains(text, "{\"path\": \"schema/greeting.txt\""), text);
    rep.check("the library names it in generated", h.contains(text, "\"generated\": [\"" ++ gen_id ++ "\"]"), text);
    const closure = blk: {
        const tcv = parsed.object.get("toolchain") orelse return error.BadGraph;
        break :blk h.jsonString(tcv, "closure_sha256") orelse return error.BadGraph;
    };
    try h.writeFile(try h.join(a, &.{ tc, "CLOSURE_SHA256" }), try h.fmt(a, "{s}\n", .{closure}));

    // 3. The refusals of mopm unit build, before any compiler runs.
    const lib_out = try h.join(a, &.{ work, "lib_out" });
    const deps = try h.join(a, &.{ work, "deps" });
    try cwd.makePath(deps);
    const base = [_][]const u8{ "--graph", graph, "--out", lib_out, "--toolchain", tc, "--src", ".", "--deps", deps, "--stage", try h.join(a, &.{ work, "stage" }) };
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", lib_id }, &base }));
    try c.ends("unit build: the library without --generated ends 4 naming the option", r, 4, "missing input: --generated " ++ gen_id ++ "=<dir>, the output of the generator of " ++ gen_id ++ ", which " ++ lib_id ++ " compiles");
    const bad = try h.join(a, &.{ work, "bad_out" });
    try h.writeFile(try h.join(a, &.{ bad, "greeting.pb" }), "not mojo\n");
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", lib_id, "--generated", try h.fmt(a, "{s}={s}", .{ gen_id, bad }) }, &base }));
    try c.ends("unit build: a <dir> with a file that is not .mojo ends 4 naming it", r, 4, "greeting.pb is not a .mojo file; a library source is Mojo");
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", test_id, "--generated", try h.fmt(a, "{s}={s}", .{ gen_id, out }) }, &base }));
    try c.ends("unit build: --generated on a test unit ends 4", r, 4, "only a lib unit takes --generated");
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", gen_id }, &base }));
    try c.ends("unit build: a generate unit ends 4", r, 4, gen_id ++ " is a generate unit");
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", lib_id, "--generated", gen_id }, &base }));
    rep.check("unit build: a --generated without =<dir> is a usage error (2)", !r.signaled and r.code == 2, try h.fmt(a, "exit {d}: {s}", .{ r.code, r.text }));
    rep.check("unit build: no compiler ran for any refusal", !exists(log), "the compiler log exists");

    // 4. The library, with its output.
    r = try c.mopmRun(ws, try std.mem.concat(a, []const u8, &.{ &.{ "unit", "build", "--unit", lib_id, "--generated", try h.fmt(a, "{s}={s}", .{ gen_id, out }) }, &base }));
    try c.must("mopm unit build of the library with --generated", r);
    rep.check("the library's .mojoc is written", exists(try h.join(a, &.{ lib_out, "genapp.mojoc" })), "genapp.mojoc missing");
    rep.check("the staged tree holds the hand-written file and the output below gen/", exists(try h.join(a, &.{ work, "stage/src/genapp/__init__.mojo" })) and exists(try h.join(a, &.{ work, "stage/src/genapp/gen/greeting.mojo" })) and exists(try h.join(a, &.{ work, "stage/src/genapp/gen/__init__.mojo" })), "a staged file is missing");
    rep.check("the package's tree still holds no output", !exists(try h.join(a, &.{ ws, "src/genapp/gen" })), "src/genapp/gen exists");
    const logged = try h.readFile(a, log);
    rep.check("the compiler ran once, a mojo precompile", std.mem.count(u8, logged, "\n") == 1 and h.contains(logged, "precompile"), logged);
}

fn chmodX(path: []const u8) !void {
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    try f.chmod(0o755);
}
