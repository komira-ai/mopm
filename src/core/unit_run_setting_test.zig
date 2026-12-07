//! The build setting of `mopm unit build|test` (docs/design/build-settings.md, sections 3 and 4): a `bin` or `test` unit's
//! profile (`runs_on`, `host`) under `--runs-on` and `--host`, merged by the one resolver (src/core/build_setting.zig), is
//! the defines of the unit's `mojo build`, right after `-D ASSERT`. A `lib` unit gets none. In a file of its own so
//! unit_run.zig stays small; mopm_core.zig runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ug = @import("unit_graph.zig");
const unit_run = @import("unit_run.zig");

const id_lib = "example/app@1.0.0#mojo1.0.0/lib";
const id_bin = "example/app@1.0.0#mojo1.0.0/bin:app";
const id_test = "example/app@1.0.0#mojo1.0.0/test:tests/test_app.mojo";

/// A library, a program and a test of it; the program's and the test's profiles name `runs_on` and `host` (null: left out),
/// for a graph of `subdir`.
fn graphOf(a: Allocator, subdir: []const u8, runs_on: ?[]const u8, host: ?[]const u8) !ug.Graph {
    const units = try a.dupe(ug.Unit, &.{
        .{
            .id = id_bin,
            .package = "example/app",
            .import = "app",
            .version = "1.0.0",
            .kind = "bin",
            .srcs = &.{.{ .path = "src/main.mojo", .sha256 = "b" ** 64 }},
            .deps = &.{id_lib},
            .profile = .{ .opt = 3, .assert = "none", .debug = false, .runs_on = runs_on, .host = host },
            .outputs = &.{"app"},
        },
        .{
            .id = id_lib,
            .package = "example/app",
            .import = "app",
            .version = "1.0.0",
            .kind = "lib",
            .root = "src/app",
            .srcs = &.{.{ .path = "src/app/__init__.mojo", .sha256 = "a" ** 64 }},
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
            .profile = .{ .opt = 1, .assert = "all", .debug = false, .runs_on = runs_on, .host = host },
            .outputs = &.{"test_app.pass"},
        },
    });
    return .{
        .unit_graph = if (runs_on != null or host != null) ug.format_setting else ug.format_version,
        .package = "example/app@1.0.0",
        .mojo = "1.0.0",
        .toolchain = .{
            .mojo = "1.0.0",
            .subdir = subdir,
            .cc_target = "x86_64-linux-gnu.2.34",
            .closure_sha256 = "c" ** 64,
            .zig = .{ .version = "0.12.0", .url = "https://example.invalid/zig", .sha256 = "f" ** 64, .size = 1 },
            .components = &.{},
        },
        .units = units,
    };
}

const dirs = unit_run.Dirs{ .src = "/s", .deps = "/d", .toolchain = "/t", .natives = "/n", .out = "/o", .stage = "/g" };

/// The defines of unit `id` under `flags`, or the refusal's message prefixed "refused: ".
fn definesOf(a: Allocator, g: ug.Graph, id: []const u8, flags: unit_run.SettingFlags) ![]const u8 {
    var why: []const u8 = "";
    const defs = unit_run.settingDefines(a, g, g.find(id).?, flags, &why) catch |e| {
        if (e != error.Refused) return e;
        return std.fmt.allocPrint(a, "refused: {s}", .{why});
    };
    return std.mem.join(a, " ", defs);
}

/// The wrapper's command line for unit `id` with the defines of `flags`.
fn argvOf(a: Allocator, g: ug.Graph, id: []const u8, flags: unit_run.SettingFlags) ![]const u8 {
    var why: []const u8 = "";
    var d = dirs;
    d.defines = try unit_run.settingDefines(a, g, g.find(id).?, flags, &why);
    return std.mem.join(a, " ", (try unit_run.argv(a, g, g.find(id).?, d)).argv);
}

test "argv: the profile's setting follows -D ASSERT on a program's and a test's build; the flag wins over the profile; a library gets none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const g = try graphOf(a, "linux-64", "machine", "owned");

    // The profile alone.
    try std.testing.expectEqualStrings(
        "/t/mojo_compile --runpath=$ORIGIN/lib --source-root=/g/src -- build -D ASSERT=none -D MOPM_RUNS_ON=machine -D MOPM_HOST=owned --optimization-level 3 -I/g/deps/app /g/src/src/main.mojo -o /o/app",
        try argvOf(a, g, id_bin, .{}),
    );
    try std.testing.expectEqualStrings(
        "/t/mojo_compile --runpath=$ORIGIN/lib --source-root=/g/src -- build -D ASSERT=all -D MOPM_RUNS_ON=machine -D MOPM_HOST=owned --optimization-level 1 -I/g/deps/app /g/src/tests/test_app.mojo -o /o/test_app",
        try argvOf(a, g, id_test, .{}),
    );
    // --runs-on replaces the profile's whole setting: its host goes with it.
    try std.testing.expectEqualStrings(
        "/t/mojo_compile --runpath=$ORIGIN/lib --source-root=/g/src -- build -D ASSERT=none -D MOPM_RUNS_ON=aws-lambda --optimization-level 3 -I/g/deps/app /g/src/src/main.mojo -o /o/app",
        try argvOf(a, g, id_bin, .{ .runs_on = "aws-lambda" }),
    );
    // --host alone keeps the profile's runs_on and replaces only the host.
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared", try definesOf(a, g, id_test, .{ .host = "shared" }));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=cloud-run", try definesOf(a, g, id_test, .{ .runs_on = "cloud-run" }));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared", try definesOf(a, g, id_bin, .{ .runs_on = "machine", .host = "shared" }));

    // A library's precompile is the same for every setting, flags or not.
    const lib_argv = "/t/mojo_compile --source-root=/g/src/app -- precompile /g/src/app -o /o/app.mojoc";
    try std.testing.expectEqualStrings(lib_argv, try argvOf(a, g, id_lib, .{}));
    try std.testing.expectEqualStrings(lib_argv, try argvOf(a, g, id_lib, .{ .runs_on = "cloud-run" }));
    try std.testing.expectEqualStrings("", try definesOf(a, g, id_lib, .{ .runs_on = "machine", .host = "owned" }));
}

test "argv: no setting in the profile and no flag is no define, the command as before; a flag alone gives its defines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const g = try graphOf(a, "linux-64", null, null);
    try std.testing.expectEqualStrings(
        "/t/mojo_compile --runpath=$ORIGIN/lib --source-root=/g/src -- build -D ASSERT=none --optimization-level 3 -I/g/deps/app /g/src/src/main.mojo -o /o/app",
        try argvOf(a, g, id_bin, .{}),
    );
    try std.testing.expectEqualStrings("", try definesOf(a, g, id_test, .{}));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=aws-lambda", try definesOf(a, g, id_bin, .{ .runs_on = "aws-lambda" }));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned", try definesOf(a, g, id_test, .{ .runs_on = "machine", .host = "owned" }));
    // A lone --host has no place to complete: the resolver's own message.
    try std.testing.expectEqualStrings(
        "refused: --host owned: host is only for runs-on = \"machine\"; this build names no place (pass --runs-on machine)",
        try definesOf(a, g, id_test, .{ .host = "owned" }),
    );
}

test "a profile whose setting mopm would not write is refused, naming the unit, whatever the flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { runs_on: ?[]const u8, host: ?[]const u8, want: []const u8 }{
        .{ .runs_on = "lambda", .host = null, .want = "refused: " ++ id_bin ++ ": the profile's runs_on \"lambda\" is not a place mopm knows; mopm writes \"aws-lambda\", \"cloud-run\" or \"machine\"" },
        .{ .runs_on = "machine", .host = "all", .want = "refused: " ++ id_bin ++ ": the profile's host \"all\" is not a host mopm knows; mopm writes \"shared\" or \"owned\"" },
        .{ .runs_on = "cloud-run", .host = "owned", .want = "refused: " ++ id_bin ++ ": the profile's host \"owned\" is only for runs_on \"machine\"" },
        .{ .runs_on = null, .host = "owned", .want = "refused: " ++ id_bin ++ ": the profile's host \"owned\" is only for runs_on \"machine\"" },
        .{ .runs_on = "machine", .host = null, .want = "refused: " ++ id_bin ++ ": the profile's runs_on \"machine\" has no host; mopm writes host \"shared\" or \"owned\" with it" },
    };
    for (cases) |c| {
        const g = try graphOf(a, "linux-64", c.runs_on, c.host);
        try std.testing.expectEqualStrings(c.want, try definesOf(a, g, id_bin, .{}));
        // A flag does not mend the graph: the profile is checked first.
        try std.testing.expectEqualStrings(c.want, try definesOf(a, g, id_bin, .{ .runs_on = "machine", .host = "shared" }));
    }
}

test "the flags under a profile: a host off a machine and an unknown place are the resolver's refusals; macOS refuses a program for the cloud, not a test" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const lambda = try graphOf(a, "linux-64", "aws-lambda", null);
    try std.testing.expectEqualStrings(
        "refused: --host owned: host is only for runs-on = \"machine\"; this build runs on \"aws-lambda\"",
        try definesOf(a, lambda, id_bin, .{ .host = "owned" }),
    );
    try std.testing.expectEqualStrings(
        "refused: --runs-on mars: \"mars\" is not a place mopm knows; use \"aws-lambda\", \"cloud-run\" or \"machine\"",
        try definesOf(a, lambda, id_test, .{ .runs_on = "mars" }),
    );
    try std.testing.expectEqualStrings(
        "refused: --runs-on machine: runs-on = \"machine\" needs --host shared or --host owned",
        try definesOf(a, lambda, id_bin, .{ .runs_on = "machine" }),
    );

    // The graph's subdir is the system the unit is built for.
    const mac = try graphOf(a, "osx-arm64", "cloud-run", null);
    try std.testing.expectEqualStrings(
        "refused: mopm.toml: [build] runs-on = \"cloud-run\": Cloud Run runs Linux programs; build this on Linux (linux-64 or linux-aarch64)",
        try definesOf(a, mac, id_bin, .{}),
    );
    try std.testing.expectEqualStrings(
        "refused: --runs-on aws-lambda: AWS Lambda runs Linux programs; build this on Linux (linux-64 or linux-aarch64)",
        try definesOf(a, mac, id_bin, .{ .runs_on = "aws-lambda" }),
    );
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=cloud-run", try definesOf(a, mac, id_test, .{}));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=owned", try definesOf(a, mac, id_bin, .{ .runs_on = "machine", .host = "owned" }));
    // The same unit on Linux is built.
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=cloud-run", try definesOf(a, try graphOf(a, "linux-aarch64", "cloud-run", null), id_bin, .{}));
}

test "a program or test unit with no profile has no setting of its own; the flags alone give its defines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const g = try graphOf(a, "linux-64", "machine", "owned");
    const units = try a.dupe(ug.Unit, g.units);
    for (units) |*u| u.profile = null;
    var bare = g;
    bare.units = units;
    try std.testing.expectEqualStrings("", try definesOf(a, bare, id_bin, .{}));
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=aws-lambda", try definesOf(a, bare, id_test, .{ .runs_on = "aws-lambda" }));
    // With no profile there is no -D ASSERT either: the defines come right after `build`.
    var d = dirs;
    var why: []const u8 = "";
    d.defines = try unit_run.settingDefines(a, bare, bare.find(id_bin).?, .{ .runs_on = "aws-lambda" }, &why);
    try std.testing.expectEqualStrings(
        "/t/mojo_compile --runpath=$ORIGIN/lib --source-root=/g/src -- build -D MOPM_RUNS_ON=aws-lambda -I/g/deps/app /g/src/src/main.mojo -o /o/app",
        try std.mem.join(a, " ", (try unit_run.argv(a, bare, bare.find(id_bin).?, d)).argv),
    );
}

test "absolute: the defines are kept with the directories the build runs with" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("w");
    try tmp.dir.makePath("tc");
    const root = try tmp.dir.realpathAlloc(a, ".");
    const join = std.fs.path.join;
    const d = unit_run.Dirs{
        .src = try join(a, &.{ root, "w" }),
        .deps = try join(a, &.{ root, "deps" }),
        .toolchain = try join(a, &.{ root, "tc" }),
        .natives = try join(a, &.{ root, "natives" }),
        .out = try join(a, &.{ root, "out" }),
        .stage = try join(a, &.{ root, "stage" }),
        .defines = &.{ "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=shared" },
    };
    const abs = try unit_run.absolute(a, d);
    try std.testing.expectEqualStrings("-D MOPM_RUNS_ON=machine -D MOPM_HOST=shared", try std.mem.join(a, " ", abs.defines));
}
