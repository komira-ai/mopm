//! Where a `-D` define given to a program's `mojo build` takes effect in a library precompiled to a `.mojoc` with no
//! define (docs/design/build-settings.md, section 2, and step 2 of section 8).
//!
//! The fixture is tests/e2e/define_reach: the package `reach` (a library only, `src/reach`) reads the define `REACH_X`
//! three ways:
//!   * `body_read`, in a function body: `get_defined_string["REACH_X", "unset"]()`;
//!   * `module_read`, a module-level `comptime` with the same read;
//!   * `generic_read[T]`, a generic function: `comptime assert is_defined["REACH_X"]()`, a `comptime if` on the string
//!     with the arms `a` and `b`, and `comptime assert False` in the last arm.
//! The program `prog/main.mojo` prints the three. It is built against the `.mojoc` alone (its `-I` names a directory
//! that holds only `reach.mojoc`, no sources), with `-D REACH_X=a`, with `-D REACH_X=b`, with `-D REACH_X=c`, and with
//! no define. mopm passes no define today, so the driver gives the program's `mojo build` its `-D` itself; the
//! library's `.mojoc` is the one `mopm build` makes, with no define.
//!
//! What it checks:
//!   1. The library's own precompile with no define succeeds: `mopm build` of `reach` prints (after its
//!      `MODULAR_HOME=` word) and runs one `mojo precompile` with no `-D` and writes `target/build/reach.mojoc`,
//!      though `generic_read` holds two `comptime assert`s that fail without the define.
//!   2. `-D REACH_X=a` and then `-D REACH_X=b`, against the same `.mojoc`: the function-body read prints the program's
//!      value (`a`, then `b`), the module-level read prints it too (not the precompile's `unset`), and the generic
//!      function takes the arm of that value. So no read is settled when the library is precompiled.
//!   3. No define: the program's build fails with the message of the `is_defined` assert, and writes no program.
//!   4. `-D REACH_X=c`, a value with no arm: the build fails with the message of the last arm's `comptime assert
//!      False`, and writes no program.
//!
//! One tier only, the real Mojo: a stand-in compiler would check nothing here. `//:define_reach_mojo` runs it on the
//! farm (beta tier: on a pull request when the change reaches it, tools/pr_tier.zig), and `zig build test-define-reach -Dmojo-env=<prefix>` natively on a
//! GitHub runner (ci.yml, job `mojo e2e`: Linux x86_64, Linux arm64, macOS arm64). MOPM is the built CLI and
//! MOJO_TOOLCHAIN the real Mojo.

const std = @import("std");
const h = @import("harness.zig");
const mojo_env = @import("mojo_env.zig");
const Allocator = std.mem.Allocator;

/// The message of `generic_read`'s `is_defined` assert (tests/e2e/define_reach/reach/src/reach/__init__.mojo).
const needs_define = "generic_read() needs the define REACH_X: build the program with -D REACH_X=a or -D REACH_X=b";
/// The message of the `comptime assert False` in `generic_read`'s last arm.
const unknown_value = "unknown REACH_X: the program may set a or b";

const Ctx = struct {
    a: Allocator,
    rep: *h.Report,
    m: *const mojo_env.Mojo,
    prefix: []const u8,
    /// The directory that holds only `reach.mojoc`: the program's one `-I`.
    imports: []const u8,
    /// tests/e2e/define_reach/prog/main.mojo, copied.
    main: []const u8,
    /// Where the programs go.
    out_dir: []const u8,

    /// `mojo build [-D REACH_X=<value>] -I <imports> -o <out_dir>/prog_<name> main.mojo`.
    fn build(c: *Ctx, define: ?[]const u8, name: []const u8) !struct { ran: h.Ran, out: []const u8 } {
        const out = try h.join(c.a, &.{ c.out_dir, try h.fmt(c.a, "prog_{s}", .{name}) });
        var args = std.ArrayList([]const u8).init(c.a);
        try args.append("build");
        if (define) |d| try args.appendSlice(&.{ "-D", try h.fmt(c.a, "REACH_X={s}", .{d}) });
        try args.appendSlice(&.{ "-I", c.imports, "-o", out, c.main });
        return .{ .ran = try c.m.run(c.prefix, args.items, c.out_dir), .out = out };
    }

    /// Built with `-D REACH_X=<value>`, the program runs in an empty environment and prints exactly `want`.
    fn builtWith(c: *Ctx, value: []const u8, want: []const u8) !void {
        const a = c.a;
        const b = try c.build(value, value);
        c.rep.check(try h.fmt(a, "-D REACH_X={s}: the program builds against the precompiled reach.mojoc", .{value}), !b.ran.signaled and b.ran.code == 0, try h.fmt(a, "exit {d}: {s}", .{ b.ran.code, b.ran.text }));
        if (b.ran.signaled or b.ran.code != 0) return;
        var empty = std.process.EnvMap.init(a);
        const r = try h.run(a, &.{b.out}, &empty, .{ .capture = .stdout });
        c.rep.check(try h.fmt(a, "-D REACH_X={s}: the program exits 0", .{value}), !r.signaled and r.code == 0, try h.fmt(a, "exit {d}: {s}", .{ r.code, r.text }));
        c.rep.same(try h.fmt(a, "-D REACH_X={s}: the body read, the module-level read and the generic arm all print the program's value {s}", .{ value, value }), want, r.text);
    }

    /// Without a define (`null`) or with one no arm takes, the program's build fails with `message` and writes nothing.
    fn refused(c: *Ctx, define: ?[]const u8, name: []const u8, what: []const u8, message: []const u8) !void {
        const a = c.a;
        const b = try c.build(define, name);
        c.rep.check(try h.fmt(a, "{s}: the program's build fails with the message of the assert", .{what}), !b.ran.signaled and b.ran.code != 0 and h.contains(b.ran.text, message), try h.fmt(a, "exit {d}, want the message \"{s}\": {s}", .{ b.ran.code, message, b.ran.text }));
        c.rep.check(try h.fmt(a, "{s}: and writes no program", .{what}), !exists(b.out), b.out);
    }
};

fn exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

test "define_reach: a -D on the program's build, read in a library precompiled with no define" {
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
    const cwd = std.fs.cwd();
    const m = try mojo_env.Mojo.init(a);
    const work = try h.join(a, &.{ m.work, "define_reach" });
    try cwd.makePath(work);
    const mopm = try h.toolPathAbs(a, "MOPM");

    // The environment: a prefix with the compiler, no packages installed.
    const prefix = try h.join(a, &.{ work, "env" });
    try m.prefix(prefix, true);
    const env_real = try cwd.realpathAlloc(a, prefix);

    const proj = try h.join(a, &.{ work, "proj" });
    try h.copyTree(a, try h.join(a, &.{ m.work, "tests/e2e/define_reach" }), proj);
    const root = try cwd.realpathAlloc(a, proj);
    const reach = try h.join(a, &.{ root, "reach" });
    var env = try m.freshEnv();
    env.remove("MOPM_TOKEN");

    // 1. The library's own precompile, as mopm runs it: no define.
    var r = try h.run(a, &.{ mopm, "build", "--print-cmd", "--prefix", prefix }, &env, .{ .cwd = reach });
    // The printed line is the environment words (MODULAR_HOME=...) and then the argv.
    const want_cmd = try h.fmt(a, "{s}/bin/mojo precompile src/reach -o target/build/reach.mojoc\n", .{env_real});
    const one_line = std.mem.indexOfScalar(u8, r.text, '\n') == r.text.len -| 1;
    rep.check("precompile: mopm build of the library prints one command, mojo precompile of src/reach, with no -D", !r.signaled and r.code == 0 and one_line and std.mem.endsWith(u8, r.text, want_cmd) and !h.contains(r.text, " -D "), r.text);
    r = try h.run(a, &.{ mopm, "build", "--prefix", prefix }, &env, .{ .cwd = reach });
    rep.check("precompile: the library's precompile with no define succeeds (the comptime asserts of generic_read do not fail it)", !r.signaled and r.code == 0, try h.fmt(a, "exit {d}: {s}", .{ r.code, r.text }));
    const mojoc = try h.join(a, &.{ reach, "target/build/reach.mojoc" });
    const st = cwd.statFile(mojoc) catch null;
    rep.check("precompile: target/build/reach.mojoc is written", st != null and st.?.size > 0, "missing or empty");
    if (st == null) return error.Fatal;

    // The program sees the library through the .mojoc alone: a directory with nothing else in it.
    const imports = try h.join(a, &.{ work, "imports" });
    try cwd.makePath(imports);
    try cwd.copyFile(mojoc, cwd, try h.join(a, &.{ imports, "reach.mojoc" }), .{});
    const out_dir = try h.join(a, &.{ work, "out" });
    try cwd.makePath(out_dir);
    var c = Ctx{ .a = a, .rep = rep, .m = &m, .prefix = prefix, .imports = imports, .main = try h.join(a, &.{ root, "prog/main.mojo" }), .out_dir = out_dir };

    // 2. The program's value, a then b, against the same .mojoc.
    try c.builtWith("a", "body: a\nmodule: a\ngeneric: a\n");
    try c.builtWith("b", "body: b\nmodule: b\ngeneric: b\n");

    // 3. and 4. The two asserts of generic_read, where the program is built.
    try c.refused(null, "none", "no define", needs_define);
    try c.refused("c", "c", "-D REACH_X=c (no arm)", unknown_value);
}
