//! The pull request tier of farm.yml's build, held to what //:pr-tier (tools/pr_tier.zig) selects.
//!
//! A pull request (and a merge group, which is handed to the build step as one) builds every target that does not depend on the
//! Mojo compiler, and the real-Mojo targets (those that do) whose inputs the change reaches; a push to main builds every target.
//! //:pr-tier works the list out with buck2 and writes it; the build step builds that list and nothing else. So, in job `build`:
//!   - the checkout fetches the base (`fetch-depth: 2`): //:pr-tier compares the pull request's merge commit with HEAD^1;
//!   - the build step's script is exactly `build_step_lines`: `set -eo pipefail` (a failed //:pr-tier stops the step, so no older
//!     list is built), on a pull request the build of //:pr-tier, its run, and the build of the list it wrote, and on a push to
//!     main `./buck2 build //...`. Any other line on the pull request branch is a finding: a hand list of targets, or a build of
//!     anything but the list, is how a reached real-Mojo target would stop being built before the merge;
//!   - the compiler //:pr-tier is given is the one BUCK's `_MOJO_TOOLS` gives the real-Mojo targets (MOJO_TOOLCHAIN).

const std = @import("std");
const c = @import("lint_common.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Out = c.Out;

const prefix = "farm tier: ";

/// The build step's condition: whenever the farm is configured.
pub const build_if = "${{ vars.FARM_ADDRESS != '' }}";
pub const pr_branch_open = "if [ \"$EVENT\" = pull_request ]; then";
pub const set_line = "set -eo pipefail";
pub const push_line = "./buck2 build //... 2>&1 | tee \"$RUNNER_TEMP/build.log\"";
pub const tool_build_line = "./buck2 build //:pr-tier --out \"$RUNNER_TEMP/pr-tier\" 2>&1 | tee \"$RUNNER_TEMP/tool.log\"";
pub const list_build_line = "./buck2 build --skip-incompatible-targets \"@$RUNNER_TEMP/targets\" 2>&1 | tee \"$RUNNER_TEMP/build.log\"";

/// The line that runs //:pr-tier with `compiler`, the label of the Mojo compiler.
pub fn toolRunLine(a: Allocator, compiler: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "\"$RUNNER_TEMP/pr-tier\" --base HEAD^1 --compiler {s} --out \"$RUNNER_TEMP/targets\"", .{compiler});
}

/// The build step's script, one trimmed line each, for the compiler `compiler`.
pub fn buildStepLines(a: Allocator, compiler: []const u8) ![]const []const u8 {
    const lines = try a.alloc([]const u8, 8);
    lines[0] = set_line;
    lines[1] = pr_branch_open;
    lines[2] = tool_build_line;
    lines[3] = try toolRunLine(a, compiler);
    lines[4] = list_build_line;
    lines[5] = "else";
    lines[6] = push_line;
    lines[7] = "fi";
    return lines;
}

/// The label BUCK's `_MOJO_TOOLS` gives as MOJO_TOOLCHAIN, or null.
pub fn mojoCompiler(buck: []const u8) ?[]const u8 {
    const open = "\n_MOJO_TOOLS = {\n";
    const at = std.mem.indexOf(u8, buck, open) orelse return null;
    const body_end = std.mem.indexOfPos(u8, buck, at + open.len, "\n}") orelse return null;
    const body = buck[at + open.len .. body_end];
    const key = "\"MOJO_TOOLCHAIN\": \"";
    const k = std.mem.indexOf(u8, body, key) orelse return null;
    const end = std.mem.indexOfScalarPos(u8, body, k + key.len, '"') orelse return null;
    return body[k + key.len .. end];
}

/// The non-blank lines of a `run:` script, trimmed.
fn scriptLines(a: Allocator, run: []const u8) ![]const []const u8 {
    var lines = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, run, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len != 0) try lines.append(t);
    }
    return lines.items;
}

fn indexOf(lines: []const []const u8, line: []const u8) ?usize {
    for (lines, 0..) |l, i| if (std.mem.eql(u8, l, line)) return i;
    return null;
}

/// The step of `job` whose `env` sets EVENT: the build step.
fn buildStep(job: Value) ?Value {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items) |st| if (c.get(c.get(st, "env"), "EVENT") != null) return st;
    return null;
}

fn fetchesBase(depth: ?Value) bool {
    const v = depth orelse return false;
    return switch (v) {
        .integer => |n| n == 2,
        .string => |s| std.mem.eql(u8, std.mem.trim(u8, s, " "), "2"),
        else => false,
    };
}

/// Every problem of farm.yml (`farm`) against the pull request tier, with BUCK (`buck`) for the compiler.
pub fn problems(a: Allocator, buck: []const u8, farm: []const u8, out: *Out) !void {
    const compiler = mojoCompiler(buck) orelse blk: {
        try c.problem(a, out, prefix ++ "BUCK: _MOJO_TOOLS names no MOJO_TOOLCHAIN, so the compiler farm.yml hands //:pr-tier cannot be checked", .{});
        break :blk "<the MOJO_TOOLCHAIN of _MOJO_TOOLS>";
    };
    const doc = c.load(a, farm) catch |err| return c.problem(a, out, prefix ++ "farm.yml: not readable as YAML: {s}", .{@errorName(err)});
    const job = c.get(c.get(doc, "jobs"), "build") orelse return c.problem(a, out, prefix ++ "farm.yml: there is no job build", .{});

    // The checkout: the base commit is fetched with the merge commit.
    var checkout: ?Value = null;
    if (c.get(job, "steps")) |steps| if (steps == .array) for (steps.array.items) |st| {
        const uses = c.str(c.get(st, "uses")) orelse continue;
        if (std.mem.startsWith(u8, uses, "actions/checkout@")) checkout = st;
    };
    if (checkout) |st| {
        if (!fetchesBase(c.get(c.get(st, "with"), "fetch-depth"))) try c.problem(a, out, prefix ++ "farm.yml: job build: the checkout has fetch-depth {s}; it must be 2, so that //:pr-tier can read the base (HEAD^1)", .{try c.inspect(a, c.get(c.get(st, "with"), "fetch-depth"))});
    } else try c.problem(a, out, prefix ++ "farm.yml: job build: no step checks out the repository", .{});

    const step = buildStep(job) orelse return c.problem(a, out, prefix ++ "farm.yml: job build: no step sets EVENT, so there is no build step to check", .{});
    // The step itself: it runs whenever the farm is configured, from the checkout's root, in the default shell, and its failure fails the job.
    if (!c.isStr(c.get(step, "if"), build_if)) try c.problem(a, out, prefix ++ "farm.yml: job build: the build step has if: {s}, expected {s}", .{ try c.inspect(a, c.get(step, "if")), build_if });
    for ([_][]const u8{ "continue-on-error", "working-directory", "shell" }) |k| {
        if (c.get(step, k) != null) try c.problem(a, out, prefix ++ "farm.yml: job build: the build step must not set {s}", .{k});
    }
    const got = try scriptLines(a, c.str(c.get(step, "run")) orelse "");
    const want = try buildStepLines(a, compiler);

    if (got.len == 0 or !std.mem.eql(u8, got[0], set_line)) try c.problem(a, out, prefix ++ "farm.yml: job build: the build step must start with `" ++ set_line ++ "`: without -e a failed //:pr-tier would not stop the build of an older list", .{});
    const open = indexOf(got, pr_branch_open) orelse return c.problem(a, out, prefix ++ "farm.yml: job build: the build step has no `" ++ pr_branch_open ++ "` branch", .{});
    const else_at = indexOfAfter(got, open, "else") orelse return c.problem(a, out, prefix ++ "farm.yml: job build: the pull request branch of the build step has no `else` (the push to main)", .{});
    const fi_at = indexOfAfter(got, else_at, "fi") orelse return c.problem(a, out, prefix ++ "farm.yml: job build: the build step's `if` has no `fi`", .{});

    // The pull request branch: exactly the build of //:pr-tier, its run, and the build of its list, in that order.
    const pr_got = got[open + 1 .. else_at];
    const pr_want = want[2..5];
    const before = out.items.len;
    for (pr_want) |w| {
        if (indexOf(pr_got, w) == null) try c.problem(a, out, prefix ++ "farm.yml: job build: the pull request build lacks `{s}`", .{w});
    }
    for (pr_got) |g| {
        if (indexOf(pr_want, g) == null) try c.problem(a, out, prefix ++ "farm.yml: job build: the pull request build runs `{s}`: it builds the list //:pr-tier writes and nothing else, or a reached real-Mojo target can be left out", .{g});
    }
    if (out.items.len == before and !c.eqlList(pr_got, pr_want)) try c.problem(a, out, prefix ++ "farm.yml: job build: the pull request build runs its lines out of order or more than once: build //:pr-tier, run it, then build its list, once each", .{});

    // The push to main: every target, and nothing dropped.
    const push_got = got[else_at + 1 .. fi_at];
    if (!c.eqlList(push_got, &.{push_line})) try c.problem(a, out, prefix ++ "farm.yml: job build: a push to main must build every target with exactly `" ++ push_line ++ "`, got {s}", .{try c.inspectList(a, push_got)});
    if (fi_at + 1 != got.len) try c.problem(a, out, prefix ++ "farm.yml: job build: the build step runs {s} after its `fi`", .{try c.inspectList(a, got[fi_at + 1 ..])});
}

fn indexOfAfter(lines: []const []const u8, after: usize, line: []const u8) ?usize {
    const i = indexOf(lines[after + 1 ..], line) orelse return null;
    return after + 1 + i;
}
