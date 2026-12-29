//! `mopm unit build` and `mopm unit test`: one unit of a unit graph, offline,
//! from declared inputs only (spec/unit-graph.md, "Running a unit"). The work
//! is in core/unit_run.zig; this file reads the options and the graph.
//!
//! Exit status: 0 built (and, for a test, passed); 1 any other failure; 2 a
//! usage error; 4 a refusal (an input is missing or is not what the graph
//! declares, the toolchain is not the pinned closure, the unit is unknown);
//! otherwise the exit code of the compiler or of the test that failed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");

pub const exit_usage: u8 = 2;
pub const exit_refused: u8 = 4;

pub const usage =
    \\usage: mopm unit build --unit <id> --graph <file> --out <dir> --toolchain <dir> [options]
    \\       mopm unit test  --unit <id> --graph <file> --out <dir> --toolchain <dir> [options]
    \\
    \\  build one unit of a unit graph (mopm plan --unit-graph), or build and run
    \\  one test unit, from declared inputs only: nothing is resolved or fetched
    \\  --src <dir>        the member sources the graph's paths are relative to (.)
    \\  --deps <dir>       <import>.mojoc of every dependency (deps)
    \\  --natives <dir>    native libraries by soname (natives)
    \\  --stage <dir>      scratch for the compiler's tree (<out>.stage)
    \\  --toolchain <dir>  mojo_compile and CLOSURE_SHA256 of the pinned toolchain
    \\  --target-cpu <l>   the CPU level a test or binary is compiled for: x86-64,
    \\                     x86-64-v2, x86-64-v3 or x86-64-v4 (armv8.0-a..armv8.4-a are
    \\                     named and refused: no verified Mojo spelling); none: no CPU argument
    \\  --runs-on <place>  where a test or binary runs: aws-lambda, cloud-run or machine;
    \\                     over the unit's profile, whose host it drops (none: the profile's)
    \\  --host <host>      shared or owned, for runs-on machine; alone, it keeps the
    \\                     profile's runs_on
    \\  --generated <id>=<dir>  the output of the generate unit <id>, for a lib unit
    \\                     that compiles it; once for each (no hash is checked)
    \\
;

pub const Verb = enum { build, @"test" };

pub const Args = struct {
    verb: Verb,
    unit: []const u8,
    graph: []const u8,
    out: []const u8,
    toolchain: []const u8,
    src: []const u8 = ".",
    deps: []const u8 = "deps",
    natives: []const u8 = "natives",
    stage: ?[]const u8 = null,
    target_cpu: ?[]const u8 = null,
    /// `--runs-on`, `--host`: over the unit's profile.
    setting: core.unit_run.SettingFlags = .{},
    /// `--generated <id>=<dir>`, each given (`generatedOf`).
    generated: []const core.generated.Given = &.{},
};

/// The options of `unit <verb>`; null on a usage error.
pub fn parseArgs(args: []const []const u8) ?Args {
    if (args.len == 0) return null;
    const verb = std.meta.stringToEnum(Verb, args[0]) orelse return null;
    var unit: ?[]const u8 = null;
    var graph: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var toolchain: ?[]const u8 = null;
    var a = Args{ .verb = verb, .unit = "", .graph = "", .out = "", .toolchain = "" };
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len or args[i + 1].len == 0) return null;
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--unit")) {
            unit = v;
        } else if (std.mem.eql(u8, args[i], "--graph")) {
            graph = v;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            out = v;
        } else if (std.mem.eql(u8, args[i], "--toolchain")) {
            toolchain = v;
        } else if (std.mem.eql(u8, args[i], "--src")) {
            a.src = v;
        } else if (std.mem.eql(u8, args[i], "--deps")) {
            a.deps = v;
        } else if (std.mem.eql(u8, args[i], "--natives")) {
            a.natives = v;
        } else if (std.mem.eql(u8, args[i], "--stage")) {
            a.stage = v;
        } else if (std.mem.eql(u8, args[i], "--target-cpu")) {
            a.target_cpu = v;
        } else if (std.mem.eql(u8, args[i], "--runs-on")) {
            a.setting.runs_on = v;
        } else if (std.mem.eql(u8, args[i], "--host")) {
            a.setting.host = v;
        } else if (std.mem.eql(u8, args[i], "--generated")) {
            // Repeatable: `generatedOf` collects them, once each is known to be `<id>=<dir>`.
            if (core.generated.parseGiven(v) == null) return null;
        } else return null;
    }
    a.unit = unit orelse return null;
    a.graph = graph orelse return null;
    a.out = out orelse return null;
    a.toolchain = toolchain orelse return null;
    return a;
}

/// The `--generated` values of `args`, options that `parseArgs` has accepted, in order.
pub fn generatedOf(arena: Allocator, args: []const []const u8) Allocator.Error![]const core.generated.Given {
    var out = std.ArrayList(core.generated.Given).init(arena);
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        if (!std.mem.eql(u8, args[i], "--generated")) continue;
        if (core.generated.parseGiven(args[i + 1])) |one| try out.append(one);
    }
    return out.items;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdErr().writer().print("mopm unit: " ++ fmt, args) catch {};
}

/// The compiler's `--target-cpu` value for the level the user gave (null: none given). A level that is
/// unknown, or has no verified Mojo spelling, is a usage error with `why` set: nothing runs.
pub fn cpuOf(arena: Allocator, a: Args, why: *[]const u8) error{Usage}!?[]const u8 {
    const level = a.target_cpu orelse return null;
    return core.target_cpu.mojoValue(level) catch |e| {
        why.* = core.target_cpu.explain(arena, level, e) catch "bad --target-cpu";
        return error.Usage;
    };
}

/// Why `--runs-on` and `--host` are wrong for any unit, or null: a place or host mopm does not know, `--host` with a
/// `--runs-on` other than `machine`, or `--runs-on machine` without `--host`, in the resolver's words. A lone `--host` is
/// completed by the unit's profile, so it is checked against the profile when the unit is built.
pub fn settingProblem(arena: Allocator, flags: core.unit_run.SettingFlags) Allocator.Error!?[]const u8 {
    const assumed: ?core.build_setting.Setting = if (flags.runs_on == null) .{ .runs_on = .machine, .host = .shared } else null;
    return switch (try core.build_setting.resolve(arena, assumed, flags, .linux, .test_file)) {
        .ok => null,
        .refused => |why| why,
    };
}

pub fn main(arena: Allocator, args: []const []const u8) u8 {
    var a = parseArgs(args) orelse {
        std.io.getStdErr().writeAll(usage) catch {};
        return exit_usage;
    };
    a.generated = generatedOf(arena, args) catch return 1;
    var why: []const u8 = "";
    const cpu = cpuOf(arena, a, &why) catch {
        say("{s}\n", .{why});
        return exit_usage;
    };
    if (settingProblem(arena, a.setting) catch return 1) |problem| {
        say("{s}\n", .{problem});
        return exit_usage;
    }
    return run(arena, a, cpu) catch |e| {
        say("{s}\n", .{@errorName(e)});
        return 1;
    };
}

/// Why a graph of format `format` cannot be read, or null when this mopm reads it.
pub fn formatProblem(arena: Allocator, path: []const u8, format: u32) Allocator.Error!?[]const u8 {
    const g = core.unit_graph;
    if (format == g.format_version or format == g.format_setting or format == g.format_generated) return null;
    return try std.fmt.allocPrint(arena, "{s} is unit graph format {d}; this mopm reads {d}, {d} and {d}", .{ path, format, g.format_version, g.format_setting, g.format_generated });
}

/// Why a graph file cannot be used, or null: a unit has no `import`, the directory its sources are staged in and the
/// name of its `.mojoc`.
pub fn importProblem(arena: Allocator, path: []const u8, g: core.unit_graph.Graph) Allocator.Error!?[]const u8 {
    for (g.units) |u| {
        if (u.import.len == 0) return try std.fmt.allocPrint(arena, "{s}: unit {s} has no import name", .{ path, u.id });
    }
    return null;
}

/// Why a graph file cannot be used, or null: a unit's `link` names a system library outside `native_link.allowed`, or
/// names one twice. `mopm unit` turns each name into `-l<name>` on a linker command line, so a graph file is held to the
/// list that `mopm.toml`, the metadata and the lock are held to.
pub fn linkProblem(arena: Allocator, path: []const u8, g: core.unit_graph.Graph) Allocator.Error!?[]const u8 {
    for (g.units) |u| {
        if (try core.native_link.problem(arena, u.link)) |why| {
            return try std.fmt.allocPrint(arena, "{s}: unit {s}: link: {s}", .{ path, u.id, why });
        }
    }
    return null;
}

/// Why `mopm unit test` cannot run `u`, or null: a unit with `loads` needs the system libraries of the graph on the
/// loader path, which this command does not provide, so it would run against the machine's libraries.
pub fn testLoadsProblem(arena: Allocator, u: core.unit_graph.Unit) Allocator.Error!?[]const u8 {
    if (u.loads.len == 0) return null;
    const list = try std.mem.join(arena, ", ", u.loads);
    return try std.fmt.allocPrint(arena, "{s} loads system libraries ({s}); mopm unit test does not put them on the loader path, so the test would run against the machine's libraries", .{ u.id, list });
}

/// Where `mopm unit` finds the inputs of unit `idx` and puts its outputs, with the CPU value and the build setting's
/// defines. The setting is checked against the unit's profile here, before any source, dependency or toolchain file is
/// read: a refusal (`why` set) starts no program.
pub fn dirsOf(arena: Allocator, a: Args, g: core.unit_graph.Graph, idx: usize, cpu: ?[]const u8, why: *[]const u8) !core.unit_run.Dirs {
    return .{
        .src = a.src,
        .deps = a.deps,
        .toolchain = a.toolchain,
        .natives = a.natives,
        .out = a.out,
        .stage = a.stage orelse try std.fmt.allocPrint(arena, "{s}.stage", .{std.mem.trimRight(u8, a.out, "/")}),
        .target_cpu = cpu,
        .defines = try core.unit_run.settingDefines(arena, g, idx, a.setting, why),
        .generated = a.generated,
    };
}

fn run(arena: Allocator, a: Args, cpu: ?[]const u8) !u8 {
    const text = std.fs.cwd().readFileAlloc(arena, a.graph, 256 << 20) catch |e| {
        say("cannot read {s}: {s}\n", .{ a.graph, @errorName(e) });
        return 1;
    };
    const g = core.unit_graph.parse(arena, text) catch |e| {
        say("{s} is not a unit graph: {s}\n", .{ a.graph, @errorName(e) });
        return 1;
    };
    if (try formatProblem(arena, a.graph, g.unit_graph) orelse try importProblem(arena, a.graph, g) orelse try linkProblem(arena, a.graph, g)) |why| {
        say("{s}\n", .{why});
        return 1;
    }
    const idx = g.find(a.unit) orelse {
        std.io.getStdErr().writer().print("error: {s} has no unit {s}\n", .{ a.graph, a.unit }) catch {};
        return exit_refused;
    };
    if (a.verb == .@"test") {
        if (try testLoadsProblem(arena, g.units[idx])) |problem| {
            std.io.getStdErr().writer().print("error: {s}\n", .{problem}) catch {};
            return exit_refused;
        }
    }
    var why: []const u8 = "";
    const dirs = dirsOf(arena, a, g, idx, cpu, &why) catch |e| {
        if (e == error.Refused) {
            std.io.getStdErr().writer().print("error: {s}\n", .{why}) catch {};
            return exit_refused;
        }
        return e;
    };
    return core.unit_run.run(arena, g, idx, if (a.verb == .build) .build else .run_test, dirs, &why) catch |e| {
        if (e == error.Refused) {
            std.io.getStdErr().writer().print("error: {s}\n", .{why}) catch {};
            return exit_refused;
        }
        return e;
    };
}

test "unit build and test take the unit, the graph, the output and the toolchain" {
    const base = [_][]const u8{ "--unit", "example/p@1.0.0#mojo1.0.0/lib", "--graph", "g.json", "--out", "o", "--toolchain", "t" };
    const build = [_][]const u8{"build"} ++ base;
    const a = parseArgs(&build).?;
    try std.testing.expectEqual(Verb.build, a.verb);
    try std.testing.expectEqualStrings("example/p@1.0.0#mojo1.0.0/lib", a.unit);
    try std.testing.expectEqualStrings(".", a.src);
    const test_verb = [_][]const u8{"test"} ++ base;
    try std.testing.expectEqual(Verb.@"test", parseArgs(&test_verb).?.verb);
    try std.testing.expect(parseArgs(&.{}) == null);
    const frob = [_][]const u8{"frob"} ++ base;
    try std.testing.expect(parseArgs(&frob) == null);
    try std.testing.expect(parseArgs(&.{ "build", "--unit", "x" }) == null);
    const dangling = build ++ [_][]const u8{"--src"};
    try std.testing.expect(parseArgs(&dangling) == null);
    const unknown = build ++ [_][]const u8{ "--frob", "x" };
    try std.testing.expect(parseArgs(&unknown) == null);
    const more = build ++ [_][]const u8{ "--src", "w", "--stage", "s" };
    const b = parseArgs(&more).?;
    try std.testing.expectEqualStrings("w", b.src);
    try std.testing.expectEqualStrings("s", b.stage.?);
    try std.testing.expect(b.target_cpu == null);
    // The dependency and native-library directories a unit is built against (a member's natives are found through --natives).
    const dirs = build ++ [_][]const u8{ "--deps", "d", "--natives", "n" };
    const c = parseArgs(&dirs).?;
    try std.testing.expectEqualStrings("d", c.deps);
    try std.testing.expectEqualStrings("n", c.natives);
    try std.testing.expectEqualStrings("deps", b.deps);
    try std.testing.expectEqualStrings("natives", b.natives);
    const with_cpu = build ++ [_][]const u8{ "--target-cpu", "x86-64-v3" };
    try std.testing.expectEqualStrings("x86-64-v3", parseArgs(&with_cpu).?.target_cpu.?);
    const empty_cpu = build ++ [_][]const u8{ "--target-cpu", "" };
    try std.testing.expect(parseArgs(&empty_cpu) == null);
    // The build setting's flags, as given: checked by settingProblem, then against the unit's profile.
    try std.testing.expect(b.setting.runs_on == null and b.setting.host == null);
    const with_setting = build ++ [_][]const u8{ "--runs-on", "machine", "--host", "owned" };
    const s = parseArgs(&with_setting).?;
    try std.testing.expectEqualStrings("machine", s.setting.runs_on.?);
    try std.testing.expectEqualStrings("owned", s.setting.host.?);
    const empty_host = build ++ [_][]const u8{ "--host", "" };
    try std.testing.expect(parseArgs(&empty_host) == null);
}

test "--generated <id>=<dir> is repeatable and kept in order; a value without '=' or with an empty side is a usage error" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const base = [_][]const u8{ "build", "--unit", "example/p@1.0.0#mojo1.0.0/lib", "--graph", "g.json", "--out", "o", "--toolchain", "t" };
    try std.testing.expectEqual(@as(usize, 0), (try generatedOf(a, &base)).len);
    const two = base ++ [_][]const u8{ "--generated", "generate:example/p/protos=gen/p", "--src", "w", "--generated", "generate:example/p/schema=gen/s=1" };
    try std.testing.expect(parseArgs(&two) != null);
    const got = try generatedOf(a, &two);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("generate:example/p/protos", got[0].id);
    try std.testing.expectEqualStrings("gen/p", got[0].dir);
    try std.testing.expectEqualStrings("generate:example/p/schema", got[1].id);
    try std.testing.expectEqualStrings("gen/s=1", got[1].dir);
    for ([_][]const u8{ "protos", "=gen", "protos=", "" }) |bad| {
        const args = base ++ [_][]const u8{ "--generated", bad };
        try std.testing.expect(parseArgs(&args) == null);
    }
    const dangling = base ++ [_][]const u8{"--generated"};
    try std.testing.expect(parseArgs(&dangling) == null);
}

test "settingProblem: an unknown place or host, a host off a machine and a machine with no host are usage errors; a lone --host waits for the profile" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    try std.testing.expect((try settingProblem(a, .{})) == null);
    try std.testing.expect((try settingProblem(a, .{ .runs_on = "aws-lambda" })) == null);
    try std.testing.expect((try settingProblem(a, .{ .runs_on = "machine", .host = "shared" })) == null);
    try std.testing.expect((try settingProblem(a, .{ .host = "owned" })) == null);
    try std.testing.expectEqualStrings("--runs-on mars: \"mars\" is not a place mopm knows; use \"aws-lambda\", \"cloud-run\" or \"machine\"", (try settingProblem(a, .{ .runs_on = "mars" })).?);
    try std.testing.expectEqualStrings("--host big: \"big\" is not a host mopm knows; use \"shared\" or \"owned\"", (try settingProblem(a, .{ .host = "big" })).?);
    try std.testing.expectEqualStrings("--host owned: host is only for runs-on = \"machine\"; this build runs on \"cloud-run\"", (try settingProblem(a, .{ .runs_on = "cloud-run", .host = "owned" })).?);
    try std.testing.expectEqualStrings("--runs-on machine: runs-on = \"machine\" needs --host shared or --host owned", (try settingProblem(a, .{ .runs_on = "machine" })).?);
    // Usage errors are reported before any input is read: exit 2 from main, with no graph file at all.
    try std.testing.expectEqual(exit_usage, main(a, &.{ "build", "--unit", "u", "--graph", "no-such-graph.json", "--out", "o", "--toolchain", "t", "--runs-on", "mars" }));
}

// Defect it catches: `mopm unit build` compiling a program whose profile and flags do not make a setting (here a host for a
// Lambda program), instead of refusing it before the compiler starts.
test "a setting the profile and the flags cannot make is refused (exit 4) before the compiler runs; a library unit is not" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const lambda_bin =
        \\{"id": "example/p@1.0.0#mojo1.0.0/bin:p", "package": "example/p", "import": "p", "version": "1.0.0", "kind": "bin", "srcs": [{"path": "src/main.mojo", "sha256": "cde0429ba5478089419b8a36797f74089554914623c732054e04dd6eb2e49afd"}], "deps": [], "natives": [], "profile": {"opt": 3, "assert": "none", "debug": false, "runs_on": "aws-lambda"}, "outputs": ["p"]},
    ++ lib_unit;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("g.json", try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, empty_graph, "@U@", lambda_bin), "@F@", "7"));
    try tmp.dir.makePath("tc");
    try tmp.dir.writeFile("tc/CLOSURE_SHA256", "c\n");
    try tmp.dir.writeFile("tc/mojo_compile", "not executable\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    try tmp.dir.makePath("src/p");
    try tmp.dir.writeFile("src/main.mojo", "def main():\n    pass\n");
    var args = Args{ .verb = .build, .unit = "example/p@1.0.0#mojo1.0.0/bin:p", .graph = try std.fs.path.join(a, &.{ root, "g.json" }), .out = try std.fs.path.join(a, &.{ root, "out" }), .toolchain = try std.fs.path.join(a, &.{ root, "tc" }), .src = root };
    // Every input is there: with the profile's setting alone the run goes on to the wrapper, which cannot be executed here.
    try std.testing.expect(if (run(a, args, null)) |_| false else |e| e != error.Refused);
    // --host owned on a Lambda program: refused, so the same inputs never reach the wrapper.
    args.setting = .{ .host = "owned" };
    try std.testing.expectEqual(exit_refused, try run(a, args, null));
    // The library is built whatever the flags: it is accepted and goes on to the wrapper, which cannot be executed here.
    args.unit = "example/p@1.0.0#mojo1.0.0/lib";
    try std.testing.expect(if (run(a, args, null)) |_| false else |e| e != error.Refused);
}

const empty_graph =
    \\{"unit_graph": @F@, "package": "example/p@1.0.0", "mojo": "1.0.0",
    \\ "toolchain": {"mojo": "1.0.0", "subdir": "linux-64", "cc_target": "x86_64-linux-gnu.2.34", "closure_sha256": "c", "zig": {"version": "0.12.0", "url": "u", "sha256": "f", "size": 1}, "components": []},
    \\ "units": [@U@]}
;

const lib_unit =
    \\{"id": "example/p@1.0.0#mojo1.0.0/lib", "package": "example/p", "import": "p", "version": "1.0.0", "kind": "lib", "root": "src/p", "deps": [], "natives": [], "outputs": ["p.mojoc"]}
;

test "a unit graph of another format is refused with its message; this format is read" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    try std.testing.expect((try formatProblem(a, "g.json", core.unit_graph.format_version)) == null);
    // 7: a graph whose units carry the build setting in their profiles.
    try std.testing.expect((try formatProblem(a, "g.json", core.unit_graph.format_setting)) == null);
    try std.testing.expect((try formatProblem(a, "g.json", 7)) == null);
    // 8: a graph with generate units.
    try std.testing.expect((try formatProblem(a, "g.json", core.unit_graph.format_generated)) == null);
    try std.testing.expect((try formatProblem(a, "g.json", 8)) == null);
    try std.testing.expectEqualStrings("g.json is unit graph format 1; this mopm reads 6, 7 and 8", (try formatProblem(a, "g.json", 1)).?);
    try std.testing.expectEqualStrings("g.json is unit graph format 5; this mopm reads 6, 7 and 8", (try formatProblem(a, "g.json", 5)).?);
    try std.testing.expectEqualStrings("g.json is unit graph format 9; this mopm reads 6, 7 and 8", (try formatProblem(a, "g.json", 9)).?);

    var with_loads = core.unit_graph.Unit{ .id = "example/p@1.0.0#mojo1.0.0/test:tests/test_p.mojo", .package = "example/p", .import = "p", .version = "1.0.0", .kind = "test" };
    try std.testing.expect((try testLoadsProblem(a, with_loads)) == null);
    with_loads.loads = &.{ "libbrotlicommon", "libbrotlidec" };
    const refused = (try testLoadsProblem(a, with_loads)).?;
    try std.testing.expect(std.mem.indexOf(u8, refused, "loads system libraries (libbrotlicommon, libbrotlidec)") != null);

    // `run` stops at a format 5 graph (exit 1) before it looks for the unit, and goes on with a format 6 one (the unit is unknown: exit 4).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const no_units = try std.mem.replaceOwned(u8, a, empty_graph, "@U@", "");
    try tmp.dir.writeFile("old.json", try std.mem.replaceOwned(u8, a, no_units, "@F@", "5"));
    try tmp.dir.writeFile("new.json", try std.mem.replaceOwned(u8, a, no_units, "@F@", "6"));
    try tmp.dir.writeFile("one.json", try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, empty_graph, "@U@", lib_unit), "@F@", "6"));
    try tmp.dir.writeFile("junk.json", "not json");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const base = Args{ .verb = .build, .unit = "example/p@1.0.0#mojo1.0.0/lib", .graph = "", .out = "o", .toolchain = "t" };
    var old = base;
    old.graph = try std.fs.path.join(a, &.{ root, "old.json" });
    try std.testing.expectEqual(@as(u8, 1), try run(a, old, null));
    var new = base;
    new.graph = try std.fs.path.join(a, &.{ root, "new.json" });
    try std.testing.expectEqual(exit_refused, try run(a, new, null));
    try tmp.dir.writeFile("seven.json", try std.mem.replaceOwned(u8, a, no_units, "@F@", "7"));
    try tmp.dir.writeFile("eight.json", try std.mem.replaceOwned(u8, a, no_units, "@F@", "8"));
    try tmp.dir.writeFile("nine.json", try std.mem.replaceOwned(u8, a, no_units, "@F@", "9"));
    var seven = base;
    seven.graph = try std.fs.path.join(a, &.{ root, "seven.json" });
    try std.testing.expectEqual(exit_refused, try run(a, seven, null));
    var eight = base;
    eight.graph = try std.fs.path.join(a, &.{ root, "eight.json" });
    try std.testing.expectEqual(exit_refused, try run(a, eight, null));
    var nine = base;
    nine.graph = try std.fs.path.join(a, &.{ root, "nine.json" });
    try std.testing.expectEqual(@as(u8, 1), try run(a, nine, null));
    // A unit that is there is checked before anything runs: the toolchain directory is missing, so it is refused (4).
    var one = base;
    one.graph = try std.fs.path.join(a, &.{ root, "one.json" });
    one.out = try std.fs.path.join(a, &.{ root, "out" });
    one.toolchain = try std.fs.path.join(a, &.{ root, "no-toolchain" });
    try std.testing.expectEqual(exit_refused, try run(a, one, null));
    // With every input there, the wrapper is run; one that cannot be executed (not an executable file) is an error
    // that is passed on, not a refusal.
    try tmp.dir.makePath("tc");
    try tmp.dir.writeFile("tc/CLOSURE_SHA256", "c\n");
    try tmp.dir.writeFile("tc/mojo_compile", "not executable\n");
    var spawn = one;
    spawn.toolchain = try std.fs.path.join(a, &.{ root, "tc" });
    try std.testing.expect(if (run(a, spawn, null)) |_| false else |e| e != error.Refused);
    // A graph that is not there, or is not a graph: exit 1.
    var gone = base;
    gone.graph = try std.fs.path.join(a, &.{ root, "gone.json" });
    try std.testing.expectEqual(@as(u8, 1), try run(a, gone, null));
    var junk = base;
    junk.graph = try std.fs.path.join(a, &.{ root, "junk.json" });
    try std.testing.expectEqual(@as(u8, 1), try run(a, junk, null));
}

test "--target-cpu: a known level resolves, none resolves to none, anything else is a usage error" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const base = [_][]const u8{ "build", "--unit", "u", "--graph", "g", "--out", "o", "--toolchain", "t" };
    var why: []const u8 = "";
    try std.testing.expect((try cpuOf(a, parseArgs(&base).?, &why)) == null);
    const v3 = base ++ [_][]const u8{ "--target-cpu", "x86-64-v3" };
    try std.testing.expectEqualStrings("x86-64-v3", (try cpuOf(a, parseArgs(&v3).?, &why)).?);
    const bad = base ++ [_][]const u8{ "--target-cpu", "x86-64-v5" };
    try std.testing.expectError(error.Usage, cpuOf(a, parseArgs(&bad).?, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "unknown --target-cpu 'x86-64-v5'") != null);
    const arm = base ++ [_][]const u8{ "--target-cpu", "armv8.2-a" };
    try std.testing.expectError(error.Usage, cpuOf(a, parseArgs(&arm).?, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "no verified Mojo spelling") != null);
}

// Defect it catches: `mopm unit test` running a test that loads system libraries against the machine's own libraries (the graph's
// libraries are not on the loader path), or `mopm unit build` refusing the same unit.
test "unit test refuses a unit that loads system libraries, before it looks at the toolchain; unit build does not" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const loading_unit =
        \\{"id": "example/p@1.0.0#mojo1.0.0/test:tests/test_p.mojo", "package": "example/p", "import": "p", "version": "1.0.0", "kind": "test", "root": "src/p", "deps": [], "natives": [], "outputs": [], "loads": ["libbrotlicommon"]}
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("loads.json", try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, empty_graph, "@U@", loading_unit), "@F@", "6"));
    try tmp.dir.makePath("tc");
    try tmp.dir.writeFile("tc/CLOSURE_SHA256", "c\n");
    try tmp.dir.writeFile("tc/mojo_compile", "not executable\n");
    const root = try tmp.dir.realpathAlloc(a, ".");
    var args = Args{ .verb = .@"test", .unit = "example/p@1.0.0#mojo1.0.0/test:tests/test_p.mojo", .graph = try std.fs.path.join(a, &.{ root, "loads.json" }), .out = try std.fs.path.join(a, &.{ root, "out" }), .toolchain = try std.fs.path.join(a, &.{ root, "tc" }) };
    // The toolchain is complete, so only the loads refuse the test.
    try std.testing.expectEqual(exit_refused, try run(a, args, null));
    // The same unit as a build is not refused for its loads: the run goes on to the wrapper, which here cannot be executed.
    args.verb = .build;
    try std.testing.expect(if (run(a, args, null)) |_| false else |e| e != error.Refused);
}

// Defect it catches: `mopm unit` putting any string from a graph file after -Xlinker as -l<string>.
test "a graph file whose link has a name outside the list, or a repeated name, is refused" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var units = [_]core.unit_graph.Unit{.{ .id = "example/p@1.0.0#mojo1.0.0/lib", .package = "example/p", .import = "p", .version = "1.0.0", .kind = "lib", .link = &.{ "c++", "m" } }};
    const g = core.unit_graph.Graph{ .package = "example/p@1.0.0", .mojo = "1.0.0", .toolchain = undefined, .units = &units };
    try std.testing.expect((try linkProblem(a, "g.json", g)) == null);
    units[0].link = &.{ "c++", "-Wl,-z,execstack" };
    try std.testing.expectEqualStrings("g.json: unit example/p@1.0.0#mojo1.0.0/lib: link: '-Wl,-z,execstack' is not a system library a native may link; the allowed ones are c++, dl, m and pthread", (try linkProblem(a, "g.json", g)).?);
    units[0].link = &.{ "m", "m" };
    try std.testing.expect(std.mem.indexOf(u8, (try linkProblem(a, "g.json", g)).?, "'m' is named twice") != null);
}

// Defect it catches: a graph file whose unit has no import name reaching `mopm unit`, which would stage the sources of a
// library in a directory named "" and name its `.mojoc` ".mojoc".
test "a graph file with a unit that has no import name is refused, naming the unit; exit 1 before the unit is looked up" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var units = [_]core.unit_graph.Unit{.{ .id = "example/p@1.0.0#mojo1.0.0/lib", .package = "example/p", .import = "p", .version = "1.0.0", .kind = "lib" }};
    const g = core.unit_graph.Graph{ .package = "example/p@1.0.0", .mojo = "1.0.0", .toolchain = undefined, .units = &units };
    try std.testing.expect((try importProblem(a, "g.json", g)) == null);
    units[0].import = "";
    try std.testing.expectEqualStrings("g.json: unit example/p@1.0.0#mojo1.0.0/lib has no import name", (try importProblem(a, "g.json", g)).?);

    const bare_unit =
        \\{"id": "example/p@1.0.0#mojo1.0.0/lib", "package": "example/p", "version": "1.0.0", "kind": "lib", "root": "src/p", "deps": [], "natives": [], "outputs": ["p.mojoc"]}
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("bare.json", try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, empty_graph, "@U@", bare_unit), "@F@", "6"));
    const root = try tmp.dir.realpathAlloc(a, ".");
    const args = Args{ .verb = .build, .unit = "example/p@1.0.0#mojo1.0.0/lib", .graph = try std.fs.path.join(a, &.{ root, "bare.json" }), .out = "o", .toolchain = "t" };
    try std.testing.expectEqual(@as(u8, 1), try run(a, args, null));
}

test "dirsOf: the defines of the unit's profile under the flags reach the build's directories; a library's are none" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var units = [_]core.unit_graph.Unit{
        .{ .id = "example/p@1.0.0#mojo1.0.0/bin:p", .package = "example/p", .import = "p", .version = "1.0.0", .kind = "bin", .profile = .{ .opt = 3, .assert = "none", .debug = false, .runs_on = "machine", .host = "owned" } },
        .{ .id = "example/p@1.0.0#mojo1.0.0/lib", .package = "example/p", .import = "p", .version = "1.0.0", .kind = "lib", .profile = .{ .opt = 1, .assert = "all", .debug = false } },
    };
    var g = core.unit_graph.Graph{ .package = "example/p@1.0.0", .mojo = "1.0.0", .toolchain = undefined, .units = &units };
    g.toolchain.subdir = "linux-64";
    const base = Args{ .verb = .build, .unit = "", .graph = "g.json", .out = "o/", .toolchain = "t" };
    var why: []const u8 = "";
    const d = try dirsOf(a, base, g, 0, "x86-64-v3", &why);
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned", try std.mem.join(a, " ", d.defines));
    try std.testing.expectEqualStrings("x86-64-v3", d.target_cpu.?);
    try std.testing.expectEqualStrings("o.stage", d.stage);
    var flagged = base;
    flagged.setting = .{ .runs_on = "cloud-run" };
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=cloud-run", try std.mem.join(a, " ", (try dirsOf(a, flagged, g, 0, null, &why)).defines));
    try std.testing.expectEqual(@as(usize, 0), (try dirsOf(a, flagged, g, 1, null, &why)).defines.len);
    flagged.setting = .{ .runs_on = "cloud-run", .host = "owned" };
    try std.testing.expectError(error.Refused, dirsOf(a, flagged, g, 0, null, &why));
    try std.testing.expectEqualStrings("--host owned: host is only for runs-on = \"machine\"; this build runs on \"cloud-run\"", why);
}

/// The compiler arguments `mopm unit build` gave the stand-in wrapper for unit `unit` of the graph in `root`, run through
/// `main` with `extra` after the required options; fails unless `main` exits 0.
fn builtWith(a: Allocator, root: []const u8, unit: []const u8, extra: []const []const u8) ![]const u8 {
    var args = std.ArrayList([]const u8).init(a);
    try args.appendSlice(&.{ "build", "--unit", unit, "--graph", try std.fs.path.join(a, &.{ root, "g.json" }), "--out", try std.fs.path.join(a, &.{ root, "out" }), "--toolchain", try std.fs.path.join(a, &.{ root, "tc" }), "--src", root, "--deps", try std.fs.path.join(a, &.{ root, "deps" }), "--natives", try std.fs.path.join(a, &.{ root, "natives" }) });
    try args.appendSlice(extra);
    try std.testing.expectEqual(@as(u8, 0), main(a, args.items));
    const out = try std.fs.path.join(a, &.{ root, "out", "p.args" });
    defer std.fs.cwd().deleteFile(out) catch {};
    return std.fs.cwd().readFileAlloc(a, out, 1 << 16);
}

// Defect it catches: `mopm unit build` reading --runs-on and --host, or a graph's profile, without the defines reaching the
// compiler command it runs, or with the profile winning over the flag.
test "mopm unit build, run from its options: the profile's setting, and the flag over it, reach the compiler right after -D ASSERT" {
    const child = std.posix.getenv("MOPM_TEST_CHILD") orelse {
        std.debug.print("skipped: MOPM_TEST_CHILD (the stand-in wrapper, tests/drivers/proc_child.zig) is not set; the Buck2 target //:cli_test sets it\n", .{});
        return error.SkipZigTest;
    };
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const bin =
        \\{"id": "example/p@1.0.0#mojo1.0.0/bin:p", "package": "example/p", "import": "p", "version": "1.0.0", "kind": "bin", "srcs": [{"path": "src/main.mojo", "sha256": "cde0429ba5478089419b8a36797f74089554914623c732054e04dd6eb2e49afd"}], "deps": [], "natives": [], "profile": {"opt": 3, "assert": "none", "debug": false, "runs_on": "machine", "host": "owned"}, "outputs": ["p"]}
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("g.json", try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, empty_graph, "@U@", bin), "@F@", "7"));
    try tmp.dir.makePath("src");
    try tmp.dir.writeFile("src/main.mojo", "def main():\n    pass\n");
    try tmp.dir.makePath("tc");
    try tmp.dir.writeFile("tc/CLOSURE_SHA256", "c\n");
    try std.fs.cwd().copyFile(child, tmp.dir, "tc/mojo_compile", .{});
    const root = try tmp.dir.realpathAlloc(a, ".");
    const unit = "example/p@1.0.0#mojo1.0.0/bin:p";

    const cases = [_]struct { flags: []const []const u8, want: []const u8 }{
        // The profile alone.
        .{ .flags = &.{}, .want = "build -D ASSERT=none -D MOPM_RUNS_ON=machine -D MOPM_HOST=owned --optimization-level 3 " },
        // --runs-on replaces the profile's setting, its host with it.
        .{ .flags = &.{ "--runs-on", "aws-lambda" }, .want = "build -D ASSERT=none -D MOPM_RUNS_ON=aws-lambda --optimization-level 3 " },
        // --host alone keeps the profile's runs_on.
        .{ .flags = &.{ "--host", "shared" }, .want = "build -D ASSERT=none -D MOPM_RUNS_ON=machine -D MOPM_HOST=shared --optimization-level 3 " },
        .{ .flags = &.{ "--runs-on", "machine", "--host", "shared" }, .want = "build -D ASSERT=none -D MOPM_RUNS_ON=machine -D MOPM_HOST=shared --optimization-level 3 " },
    };
    for (cases) |c| {
        const got = try builtWith(a, root, unit, c.flags);
        if (!std.mem.startsWith(u8, got, c.want)) {
            std.debug.print("the compiler was given: {s}\nwant it to start: {s}\n", .{ got, c.want });
            return error.TestUnexpectedResult;
        }
    }
    // A refused setting runs nothing: no output is written.
    const refused = [_][]const u8{ "build", "--unit", unit, "--graph", try std.fs.path.join(a, &.{ root, "g.json" }), "--out", try std.fs.path.join(a, &.{ root, "out" }), "--toolchain", try std.fs.path.join(a, &.{ root, "tc" }), "--src", root, "--runs-on", "cloud-run", "--host", "owned" };
    try std.testing.expectEqual(exit_usage, main(a, &refused));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile("out/p.args"));
}
