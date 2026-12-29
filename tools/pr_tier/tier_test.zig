//! The pull request tier (tier.zig) against a fake that expects an exact sequence of command lines and answers each: which
//! real-Mojo targets a change reaches and why, the list farm.yml builds and the report, the base read and the head restored,
//! and each way a step can fail.

const std = @import("std");
const tier = @import("tier.zig");
const Allocator = std.mem.Allocator;
const Ran = tier.Ran;

const Step = struct { line: []const u8, ran: Ran = .{ .ok = true, .stdout = "" }, spawn_fails: bool = false };

const Fake = struct {
    steps: []const Step,
    next: usize = 0,
    unexpected: ?[]const u8 = null,

    fn run(ctx: *anyopaque, a: Allocator, argv: []const []const u8) anyerror!Ran {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const line = try std.mem.join(a, " ", argv);
        if (f.next >= f.steps.len or !std.mem.eql(u8, f.steps[f.next].line, line)) {
            if (f.unexpected == null) f.unexpected = line;
            return .{ .ok = false, .stdout = "" };
        }
        f.next += 1;
        if (f.steps[f.next - 1].spawn_fails) return error.FileNotFound;
        return f.steps[f.next - 1].ran;
    }

    /// Every expected command ran, in order, and nothing else.
    fn expectDone(f: *const Fake) !void {
        if (f.unexpected) |line| {
            std.debug.print("unexpected command: {s}\n(expected: {s})\n", .{ line, if (f.next < f.steps.len) f.steps[f.next].line else "nothing" });
            return error.TestUnexpectedResult;
        }
        if (f.next != f.steps.len) {
            std.debug.print("not run: {s}\n", .{f.steps[f.next].line});
            return error.TestUnexpectedResult;
        }
    }
};

fn out(text: []const u8) Ran {
    return .{ .ok = true, .stdout = text };
}
const failed = Ran{ .ok = false, .stdout = "" };

const compiler = "toolchains//:mc";
const btm = "mopm//:build_targets_mojo";
const probe = "mopm//:mojo_probe";

const rev_head = "git rev-parse --verify HEAD^{commit}";
const rev_base = "git rev-parse --verify HEAD^1^{commit}";
const q_unit = "./buck2 uquery //... - rdeps(//..., toolchains//:mc)";
const q_mojo = "./buck2 uquery //... ^ rdeps(//..., toolchains//:mc)";
const hash_both = "./buck2 targets --show-target-hash --target-hash-file-mode=paths_and_contents --target-hash-recursive=true " ++ btm ++ " " ++ probe;
const config = "./buck2 audit config --all-cells";
const version = "./buck2 --version";
const diff = "git diff --name-only --no-renames b h";
const q_files = "./buck2 uquery buildfile(deps(//... ^ rdeps(//..., toolchains//:mc)))";
const ls_files = "git ls-files -- BUCK buildrules-ext/rules/zig/BUCK toolchains/BUCK";
const includes = "./buck2 audit includes BUCK toolchains/BUCK";
const toplevel = "git rev-parse --show-toplevel";
const to_base = "git checkout -q --detach b";
const to_head = "git checkout -q --detach h";

const unit_list = "mopm//:mopm\nmopm//:cli_test\n";
const head_hashes = btm ++ " 1111\n" ++ probe ++ " 2222\n";

/// The head read, up to and with the changed files `changed`.
fn headSteps(comptime changed: []const u8) [9]Step {
    return .{
        .{ .line = rev_head, .ran = out("h\n") },
        .{ .line = rev_base, .ran = out("b\n") },
        .{ .line = q_unit, .ran = out(unit_list) },
        .{ .line = q_mojo, .ran = out(btm ++ "\n" ++ probe ++ "\n") },
        .{ .line = hash_both, .ran = out(head_hashes) },
        .{ .line = config, .ran = out("[cells]\n") },
        .{ .line = version, .ran = out("buck2 1\n") },
        .{ .line = diff, .ran = out(changed) },
        .{ .line = q_files, .ran = out("BUCK\nbuildrules-ext/rules/zig/BUCK\ntoolchains/BUCK\n") },
    };
}

/// The rule files: what the build files load (the rules of buildrules.bzl and of the compiler's toolchain).
const rule_steps = [_]Step{
    .{ .line = ls_files, .ran = out("BUCK\ntoolchains/BUCK\n") },
    .{ .line = includes, .ran = out("# BUCK\n\n/r/buildrules.bzl\n# toolchains/BUCK\n\n/r/toolchains/mojo_compiler.bzl\n") },
    .{ .line = toplevel, .ran = out("/r\n") },
};

/// The base read with the hashes `hashes`, and the head checked out again.
fn baseSteps(comptime hashes: []const u8) [7]Step {
    return .{
        .{ .line = to_base },
        .{ .line = q_mojo, .ran = out(btm ++ "\n" ++ probe ++ "\n") },
        .{ .line = hash_both, .ran = out(hashes) },
        .{ .line = config, .ran = out("[cells]\n") },
        .{ .line = version, .ran = out("buck2 1\n") },
        .{ .line = to_head },
        .{ .line = rev_head, .ran = out("h\n") },
    };
}

const data_change = "tests/e2e/pathdep/app/main.mojo\n";
const one_differs = btm ++ " 0000\n" ++ probe ++ " 2222\n";

/// The steps of `parts`, one after the other, in a list the test may change.
fn cat(a: Allocator, parts: []const []const Step) ![]Step {
    return std.mem.concat(a, Step, parts);
}

const Result = struct { tier: tier.Tier, targets: []const u8, report: []const u8 };

fn planned(a: Allocator, steps: []const Step) !Result {
    var f = Fake{ .steps = steps };
    const o = try tier.plan(a, .{ .ctx = &f, .runFn = Fake.run }, "HEAD^1", compiler);
    try f.expectDone();
    switch (o) {
        .ok => |t| return .{ .tier = t, .targets = try t.targets(a), .report = try t.report(a) },
        .bad => |why| {
            std.debug.print("expected a tier, got: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    }
}

fn refused(a: Allocator, steps: []const Step) ![]const u8 {
    var f = Fake{ .steps = steps };
    const o = try tier.plan(a, .{ .ctx = &f, .runFn = Fake.run }, "HEAD^1", compiler);
    try f.expectDone();
    switch (o) {
        .ok => {
            std.debug.print("expected a refusal, got a tier\n", .{});
            return error.TestUnexpectedResult;
        },
        .bad => |why| return why,
    }
}

/// The reason of each real-Mojo target, in order ("-" for one not built).
fn whys(a: Allocator, t: tier.Tier) ![]const u8 {
    var s = std.ArrayList(u8).init(a);
    for (t.mojo) |m| try s.writer().print("{s}: {s}\n", .{ m.label, m.why orelse "-" });
    return s.items;
}

test "a change under one real-Mojo target's data builds that target with the unit tier, and not the others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try planned(a, try cat(a, &.{ &headSteps(data_change), &rule_steps, &baseSteps(one_differs) }));
    try std.testing.expectEqualStrings(unit_list ++ btm ++ "\n", r.targets);
    try std.testing.expectEqualStrings(
        \\pr-tier: the base is b, the head h
        \\pr-tier: 2 targets do not depend on toolchains//:mc: all of them are built
        \\pr-tier: mopm//:build_targets_mojo: built: it, or something it depends on, differs from the base
        \\pr-tier: mopm//:mojo_probe: not built: it and everything it depends on are as at the base
        \\pr-tier: 1 of the 2 real-Mojo targets are built
        \\
    , r.report);
}

test "a change every real-Mojo target depends on builds them all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try planned(a, try cat(a, &.{ &headSteps("src/cli/generated_tree.zig\n"), &rule_steps, &baseSteps(btm ++ " 0000\n" ++ probe ++ " 0000\n") }));
    try std.testing.expectEqualStrings(unit_list ++ btm ++ "\n" ++ probe ++ "\n", r.targets);
}

test "a change that reaches no real-Mojo target builds the unit tier alone, as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try planned(a, try cat(a, &.{ &headSteps("README.md\n"), &rule_steps, &baseSteps(head_hashes) }));
    try std.testing.expectEqualStrings(unit_list, r.targets);
    try std.testing.expectEqualStrings(btm ++ ": -\n" ++ probe ++ ": -\n", try whys(a, r.tier));
    try std.testing.expect(std.mem.endsWith(u8, r.report, "pr-tier: 0 of the 2 real-Mojo targets are built\n"));
}

test "a real-Mojo target the base does not have is built" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The base has the probe alone.
    const steps = try cat(a, &.{ &headSteps("BUCK\n"), &rule_steps, &baseSteps(probe ++ " 2222\n") });
    steps[13] = .{ .line = q_mojo, .ran = out(probe ++ "\n") };
    steps[14] = .{ .line = "./buck2 targets --show-target-hash --target-hash-file-mode=paths_and_contents --target-hash-recursive=true " ++ probe, .ran = out(probe ++ " 2222\n") };
    const r = try planned(a, steps);
    try std.testing.expectEqualStrings(btm ++ ": the base has no such target\n" ++ probe ++ ": -\n", try whys(a, r.tier));
    // A base with no real-Mojo target at all: nothing to hash there, and each is new.
    const none = try cat(a, &.{ &headSteps("BUCK\n"), &rule_steps, &baseSteps("") });
    none[13] = .{ .line = q_mojo, .ran = out("") };
    const s = try cat(a, &.{ none[0..14], none[15..] });
    const r2 = try planned(a, s);
    try std.testing.expectEqualStrings(btm ++ ": the base has no such target\n" ++ probe ++ ": the base has no such target\n", try whys(a, r2.tier));
}

test "a changed file the build files load (a rule) builds every real-Mojo target, without reading the base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try planned(a, try cat(a, &.{ &headSteps("README.md\ntoolchains/mojo_compiler.bzl\n"), &rule_steps }));
    try std.testing.expectEqualStrings(unit_list ++ btm ++ "\n" ++ probe ++ "\n", r.targets);
    const why = "toolchains/mojo_compiler.bzl changed, and the build files of the real-Mojo targets load it";
    try std.testing.expectEqualStrings(btm ++ ": " ++ why ++ "\n" ++ probe ++ ": " ++ why ++ "\n", try whys(a, r.tier));
    // A .bzl the build files do not load is not a rule of theirs.
    const r2 = try planned(a, try cat(a, &.{ &headSteps("tests/compat/other.bzl\n"), &rule_steps, &baseSteps(head_hashes) }));
    try std.testing.expectEqualStrings(unit_list, r2.targets);
}

test "no changed file, or no build file in this checkout: nothing to look up among the rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = headSteps("");
    const r = try planned(a, try cat(a, &.{ h[0..8], &baseSteps(head_hashes) }));
    try std.testing.expectEqualStrings(unit_list, r.targets);
    const r2 = try planned(a, try cat(a, &.{ &headSteps("BUCK\n"), &.{.{ .line = ls_files, .ran = out("") }}, &baseSteps(one_differs) }));
    try std.testing.expectEqualStrings(unit_list ++ btm ++ "\n", r2.targets);
}

test "another buck2 or another buckconfig at the base builds every real-Mojo target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try cat(a, &.{ &headSteps("tools/buck2\n"), &rule_steps, &baseSteps(head_hashes) });
    v[16] = .{ .line = version, .ran = out("buck2 0\n") };
    const r = try planned(a, v);
    try std.testing.expectEqualStrings(btm ++ ": buck2 at the base is another version\n" ++ probe ++ ": buck2 at the base is another version\n", try whys(a, r.tier));
    const cfg = try cat(a, &.{ &headSteps(".buckconfig\n"), &rule_steps, &baseSteps(head_hashes) });
    cfg[15] = .{ .line = config, .ran = out("[cells]\n  old = x\n") };
    const r2 = try planned(a, cfg);
    const why = "the buckconfig differs from the base's (the external cells' pins are in it)";
    try std.testing.expectEqualStrings(btm ++ ": " ++ why ++ "\n" ++ probe ++ ": " ++ why ++ "\n", try whys(a, r2.tier));
}

test "a base that cannot be read builds every real-Mojo target, and the head is checked out again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The base's query fails: the rest of its read is skipped, the head comes back.
    const h = try cat(a, &.{ &headSteps(data_change), &rule_steps });
    const r = try planned(a, try cat(a, &.{ h, &.{
        .{ .line = to_base },
        .{ .line = q_mojo, .ran = failed },
        .{ .line = to_head },
        .{ .line = rev_head, .ran = out("h\n") },
    } }));
    const why = "the base could not be read (`./buck2 uquery //... ^ rdeps(//..., toolchains//:mc)` failed), so every real-Mojo target is built";
    try std.testing.expectEqualStrings(btm ++ ": " ++ why ++ "\n" ++ probe ++ ": " ++ why ++ "\n", try whys(a, r.tier));
    // The checkout of the base fails.
    const r2 = try planned(a, try cat(a, &.{ h, &.{
        .{ .line = to_base, .ran = failed },
        .{ .line = to_head },
        .{ .line = rev_head, .ran = out("h\n") },
    } }));
    try std.testing.expectEqualStrings(unit_list ++ btm ++ "\n" ++ probe ++ "\n", r2.targets);
    try std.testing.expect(std.mem.indexOf(u8, r2.tier.mojo[0].why.?, "(`git checkout -q --detach b` failed)") != null);
}

test "a head that cannot be checked out again, or another commit after, is a failure: nothing is built from the base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const back = try cat(a, &.{ &headSteps(data_change), &rule_steps, &baseSteps(one_differs) });
    back[17] = .{ .line = to_head, .ran = failed };
    try std.testing.expectEqualStrings("`git checkout -q --detach h` failed", try refused(a, back[0..18]));
    const elsewhere = try cat(a, &.{ &headSteps(data_change), &rule_steps, &baseSteps(one_differs) });
    elsewhere[18] = .{ .line = rev_head, .ran = out("b\n") };
    try std.testing.expectEqualStrings("after reading the base the checkout is at b, not at h: nothing is built", try refused(a, elsewhere));
}

test "the head's own reads failing, or a base that is not here, is a failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("`git rev-parse --verify HEAD^{commit}` failed", try refused(a, &.{.{ .line = rev_head, .ran = failed }}));
    try std.testing.expectEqualStrings(
        "the base HEAD^1 is not a commit of this checkout (farm.yml checks out with fetch-depth: 2, so that HEAD^1 is here)",
        try refused(a, &.{ .{ .line = rev_head, .ran = out("h\n") }, .{ .line = rev_base, .ran = failed } }),
    );
    const h = headSteps(data_change);
    try std.testing.expectEqualStrings("`./buck2 uquery //... - rdeps(//..., toolchains//:mc)` failed", try refused(a, try cat(a, &.{ h[0..2], &.{.{ .line = q_unit, .ran = failed }} })));
    // A hash missing for a target of the head, and lines that are not a target and its hash.
    var missing = h;
    missing[4] = .{ .line = hash_both, .ran = out(btm ++ " 1111\n") };
    try std.testing.expectEqualStrings("`buck2 targets --show-target-hash` printed no hash for mopm//:mojo_probe", try refused(a, missing[0..7]));
    var one_word = h;
    one_word[4] = .{ .line = hash_both, .ran = out(btm ++ "\n") };
    try std.testing.expectEqualStrings("`buck2 targets --show-target-hash` printed mopm//:build_targets_mojo, not a target and its hash", try refused(a, one_word[0..5]));
    var three_words = h;
    three_words[4] = .{ .line = hash_both, .ran = out(btm ++ " 1 2\n") };
    try std.testing.expectEqualStrings("`buck2 targets --show-target-hash` printed mopm//:build_targets_mojo 1 2, not a target and its hash", try refused(a, three_words[0..5]));
}

test "a program that cannot be started is an error of the run, wherever it happens, and the base is never left checked out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try cat(a, &.{ &headSteps(data_change), &rule_steps });
    const cases = [_][]const Step{
        &.{ .{ .line = rev_head, .ran = out("h\n") }, .{ .line = rev_base, .spawn_fails = true } },
        try cat(a, &.{ h, &.{ .{ .line = to_base, .spawn_fails = true }, .{ .line = to_head }, .{ .line = rev_head, .ran = out("h\n") } } }),
        try cat(a, &.{ h, &.{ .{ .line = to_base }, .{ .line = q_mojo, .spawn_fails = true }, .{ .line = to_head }, .{ .line = rev_head, .ran = out("h\n") } } }),
        // The restore fails too: the run's own error is the one returned.
        try cat(a, &.{ h, &.{ .{ .line = to_base }, .{ .line = q_mojo, .spawn_fails = true }, .{ .line = to_head, .ran = failed } } }),
    };
    for (cases) |steps| {
        var f = Fake{ .steps = steps };
        try std.testing.expectError(error.FileNotFound, tier.plan(a, .{ .ctx = &f, .runFn = Fake.run }, "HEAD^1", compiler));
        try f.expectDone();
    }
}

test "no target depends on the compiler: the unit tier is everything, and the report says to check the label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try planned(a, &.{
        .{ .line = rev_head, .ran = out("h\n") },
        .{ .line = rev_base, .ran = out("b\n") },
        .{ .line = q_unit, .ran = out(unit_list) },
        .{ .line = q_mojo, .ran = out("\n") },
    });
    try std.testing.expectEqualStrings(unit_list, r.targets);
    try std.testing.expectEqualStrings(
        \\pr-tier: the base is b, the head h
        \\pr-tier: 2 targets do not depend on toolchains//:mc: all of them are built
        \\pr-tier: no target depends on toolchains//:mc; is it the MOJO_TOOLCHAIN of BUCK's _MOJO_TOOLS?
        \\
    , r.report);
}

test "the command line: each flag once, with a value, in any order" {
    const ok = tier.parseArgs(&.{ "--out", "o", "--base", "HEAD^1", "--compiler", "t//:c" }).?;
    try std.testing.expectEqualStrings("HEAD^1", ok.base);
    try std.testing.expectEqualStrings("t//:c", ok.compiler);
    try std.testing.expectEqualStrings("o", ok.out);
    try std.testing.expect(tier.parseArgs(&.{}) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--base", "b", "--compiler", "c" }) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--base", "b", "--out", "o" }) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--compiler", "c", "--out", "o" }) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--base", "b", "--compiler", "c", "--out" }) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--base", "b", "--base", "b", "--compiler", "c", "--out", "o" }) == null);
    try std.testing.expect(tier.parseArgs(&.{ "--base", "b", "--compiler", "c", "--out", "o", "--other", "x" }) == null);
}
