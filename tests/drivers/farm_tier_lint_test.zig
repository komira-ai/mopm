//! The farm tier lint (tests/drivers/farm_tier_lint.zig) over the repository's farm.yml and BUCK, which must pass, and over faulty
//! variants of them, one per rule, each of which must be refused with its reason. Run with the hygiene scan (//:hygiene), which
//! reads both files.

const std = @import("std");
const c = @import("lint_common.zig");
const ft = @import("farm_tier_lint.zig");
const Allocator = std.mem.Allocator;

/// `text` with `from` (it must occur exactly once) replaced by `to`; empty `from` leaves it as it is.
fn replaced(a: Allocator, what: []const u8, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0) return text;
    if (std.mem.count(u8, text, from) != 1) {
        std.debug.print("the variant does not apply to {s} once: {s}\n", .{ what, from });
        return error.TestUnexpectedResult;
    }
    return std.mem.replaceOwned(u8, a, text, from, to);
}

fn problemsOf(a: Allocator, buck: []const u8, farm: []const u8) ![]const []const u8 {
    var out = c.Out.init(a);
    try ft.problems(a, buck, farm, &out);
    return out.items;
}

/// The real farm.yml and BUCK, each with one change: the lint must print `want`, one finding each.
fn expectVariant(farm_from: []const u8, farm_to: []const u8, buck_from: []const u8, buck_to: []const u8, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try c.loadTree(a);
    const farm = try replaced(a, "farm.yml", try tree.read(a, ".github/workflows/farm.yml"), farm_from, farm_to);
    const buck = try replaced(a, "BUCK", try tree.read(a, "BUCK"), buck_from, buck_to);
    try c.expectLines("farm tier", try problemsOf(a, buck, farm), want);
}

fn expectFarm(from: []const u8, to: []const u8, want: []const []const u8) !void {
    return expectVariant(from, to, "", "", want);
}

const tool_run = "\"$RUNNER_TEMP/pr-tier\" --base HEAD^1 --compiler toolchains//:mojo_compiler_1.3.0 --out \"$RUNNER_TEMP/targets\"";

test "the real farm.yml and BUCK: a pull request builds the list //:pr-tier writes, a push to main builds every target" {
    try expectVariant("", "", "", "", &.{});
}

test "the pull request branch: a line that drops a reached real-Mojo target, or builds a hand list, is a finding" {
    // Defect caught: the list //:pr-tier wrote is edited before the build, so a reached target is not built.
    try expectFarm(tool_run ++ "\n", tool_run ++ "\n            sed -i '/build_targets_mojo/d' \"$RUNNER_TEMP/targets\"\n", &.{"the pull request build runs `sed -i '/build_targets_mojo/d' \"$RUNNER_TEMP/targets\"`: it builds the list //:pr-tier writes and nothing else"});
    // Defect caught: the hand list of the real-Mojo targets comes back in place of the tool's list.
    try expectFarm(ft.list_build_line, "./buck2 uquery '//... - set(//:build_targets_mojo)' > \"$RUNNER_TEMP/targets\"\n            " ++ ft.list_build_line, &.{"the pull request build runs `./buck2 uquery '//... - set(//:build_targets_mojo)' > \"$RUNNER_TEMP/targets\"`"});
    // Defect caught: the tool is built but not run, so the list is whatever the file held; or its list is not built at all.
    try expectFarm(tool_run ++ "\n", "", &.{"the pull request build lacks `" ++ tool_run ++ "`"});
    try expectFarm(ft.list_build_line, "./buck2 build --skip-incompatible-targets //:mopm 2>&1 | tee \"$RUNNER_TEMP/build.log\"", &.{
        "the pull request build lacks `" ++ ft.list_build_line ++ "`",
        "the pull request build runs `./buck2 build --skip-incompatible-targets //:mopm 2>&1 | tee \"$RUNNER_TEMP/build.log\"`",
    });
    // Defect caught: the list is built before the tool writes it.
    try expectFarm(ft.tool_build_line ++ "\n            " ++ tool_run ++ "\n            " ++ ft.list_build_line, ft.tool_build_line ++ "\n            " ++ ft.list_build_line ++ "\n            " ++ tool_run, &.{"the pull request build runs its lines out of order or more than once"});
    // Defect caught: a line twice, so the list is built before the tool writes it as well as after.
    try expectFarm(ft.tool_build_line ++ "\n", ft.tool_build_line ++ "\n            " ++ ft.list_build_line ++ "\n", &.{"the pull request build runs its lines out of order or more than once"});
    // Defect caught: the tool's build writes a log of its own, which the `local: 0` step does not read.
    try expectFarm(ft.tool_build_line ++ "\n", ft.tool_build_line ++ " 2>&1 | tee \"$RUNNER_TEMP/tool.log\"\n", &.{ "the pull request build lacks `" ++ ft.tool_build_line ++ "`", "the pull request build runs `" ++ ft.tool_build_line ++ " 2>&1 | tee" });
    // Defect caught: the tool is asked about another base than the merge commit's first parent.
    try expectFarm("--base HEAD^1", "--base HEAD", &.{ "the pull request build lacks `" ++ tool_run ++ "`", "the pull request build runs `\"$RUNNER_TEMP/pr-tier\" --base HEAD --compiler" });
}

test "the compiler: farm.yml hands //:pr-tier the MOJO_TOOLCHAIN of BUCK's _MOJO_TOOLS" {
    // Defect caught: BUCK moves the real-Mojo targets to another compiler and farm.yml still names the old one.
    try expectVariant("", "", "\"MOJO_TOOLCHAIN\": \"toolchains//:mojo_compiler_1.3.0\",", "\"MOJO_TOOLCHAIN\": \"toolchains//:mojo_compiler_1.4.0\",", &.{
        "the pull request build lacks `\"$RUNNER_TEMP/pr-tier\" --base HEAD^1 --compiler toolchains//:mojo_compiler_1.4.0 --out \"$RUNNER_TEMP/targets\"`",
        "the pull request build runs `" ++ tool_run ++ "`",
    });
    try expectVariant("", "", "\"MOJO_TOOLCHAIN\": \"toolchains//:mojo_compiler_1.3.0\",", "", &.{
        "farm tier: BUCK: _MOJO_TOOLS names no MOJO_TOOLCHAIN",
        "the pull request build lacks `\"$RUNNER_TEMP/pr-tier\" --base HEAD^1 --compiler <the MOJO_TOOLCHAIN of _MOJO_TOOLS>",
        "the pull request build runs `" ++ tool_run ++ "`",
    });
    // The reader on its own: the block, the key, and each way it can be cut short.
    try std.testing.expectEqualStrings("toolchains//:m", ft.mojoCompiler("x\n_MOJO_TOOLS = {\n    \"MOJO_TOOLCHAIN\": \"toolchains//:m\",\n}\n").?);
    try std.testing.expect(ft.mojoCompiler("_MOJO_TOOLS = {\n    \"MOJO_TOOLCHAIN\": \"t\",\n}\n") == null);
    try std.testing.expect(ft.mojoCompiler("x\n_MOJO_TOOLS = {\n    \"MOJO_TOOLCHAIN\": \"t\",\n") == null);
    try std.testing.expect(ft.mojoCompiler("x\n_MOJO_TOOLS = {\n    \"MOJO\": \"t\",\n}\n") == null);
    try std.testing.expect(ft.mojoCompiler("x\n_MOJO_TOOLS = {\n    \"MOJO_TOOLCHAIN\": \"t\n}\n") == null);
    try std.testing.expect(ft.mojoCompiler("x\nOTHER = {\n    \"MOJO_TOOLCHAIN\": \"t\",\n}\n_MOJO_TOOLS = {\n}\n") == null);
}

test "a push to main builds every target, and the step stops at the first failure" {
    // Defect caught: a push to main builds the pull request's list (a target is dropped from the build after the merge).
    try expectFarm("          else\n            " ++ ft.push_line, "          else\n            ./buck2 build \"@$RUNNER_TEMP/targets\" 2>&1 | tee \"$RUNNER_TEMP/build.log\"", &.{"a push to main must build every target with exactly `" ++ ft.push_line ++ "`, got [\"./buck2 build \\\"@$RUNNER_TEMP/targets\\\""});
    // Defect caught: without -e, a failed //:pr-tier leaves the build of whatever list the file held.
    try expectFarm("          " ++ ft.set_line ++ "\n", "          set -o pipefail\n", &.{"the build step must start with `set -eo pipefail`"});
    // Defect caught: a line after the branches.
    try expectFarm("          fi\n", "          fi\n          ./buck2 build //:mopm\n", &.{"the build step runs [\"./buck2 build //:mopm\"] after its `fi`"});
}

test "the build step itself: it runs whenever the farm is configured, and its failure fails the job" {
    const name = "      - name: buck2 build (the pull request tier on a pull request or a merge group, every target on a push to main)\n";
    // Defect caught: a failed //:pr-tier, or a failed build of its list, would leave the job green.
    try expectFarm(name, name ++ "        continue-on-error: true\n", &.{"the build step must not set continue-on-error"});
    try expectFarm(name, name ++ "        working-directory: tests\n", &.{"the build step must not set working-directory"});
    try expectFarm(name, name ++ "        shell: sh\n", &.{"the build step must not set shell"});
    // Defect caught: the step is skipped on a pull request.
    try expectFarm(name ++ "        if: ${{ vars.FARM_ADDRESS != '' }}\n", name ++ "        if: ${{ vars.FARM_ADDRESS != '' && github.event_name == 'push' }}\n", &.{"the build step has if: \"${{ vars.FARM_ADDRESS != '' && github.event_name == 'push' }}\", expected"});
}

test "the checkout fetches the base //:pr-tier compares with" {
    try expectFarm("          persist-credentials: false\n          fetch-depth: 2\n", "          persist-credentials: false\n", &.{"the checkout has fetch-depth nil; it must be 2"});
    try expectFarm("          fetch-depth: 2\n", "          fetch-depth: 1\n", &.{"the checkout has fetch-depth 1; it must be 2"});
    try expectFarm("          fetch-depth: 2\n", "          fetch-depth: \"2\"\n", &.{});
    try expectFarm("          fetch-depth: 2\n", "          fetch-depth: [2]\n", &.{"the checkout has fetch-depth ["});
    try expectFarm("      - uses: actions/checkout@", "      - uses: actions/checkoutx@", &.{"farm tier: farm.yml: job build: no step checks out the repository"});
}

test "a farm.yml the lint cannot follow is a finding, not a pass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const buck = "x\n_MOJO_TOOLS = {\n    \"MOJO_TOOLCHAIN\": \"t\",\n}\n";
    try c.expectLines("unreadable", try problemsOf(a, buck, "on:\n\t- x\n"), &.{"farm tier: farm.yml: not readable as YAML"});
    try c.expectLines("no job", try problemsOf(a, buck, "jobs:\n  other: {}\n"), &.{"farm tier: farm.yml: there is no job build"});
    const head = "jobs:\n  build:\n    steps:\n      - uses: actions/checkout@x\n        with:\n          fetch-depth: 2\n";
    try c.expectLines("no steps", try problemsOf(a, buck, "jobs:\n  build:\n    runs-on: x\n"), &.{ "no step checks out the repository", "no step sets EVENT" });
    try c.expectLines("steps not a list", try problemsOf(a, buck, "jobs:\n  build:\n    steps: x\n"), &.{ "no step checks out the repository", "no step sets EVENT" });
    try c.expectLines("no build step", try problemsOf(a, buck, head), &.{"farm tier: farm.yml: job build: no step sets EVENT"});
    const step = "      - if: ${{ vars.FARM_ADDRESS != '' }}\n        env:\n          EVENT: x\n        run: |\n";
    try c.expectLines("empty script", try problemsOf(a, buck, head ++ "      - if: ${{ vars.FARM_ADDRESS != '' }}\n        env:\n          EVENT: x\n"), &.{ "must start with `set -eo pipefail`", "has no `if [ \"$EVENT\" = pull_request ]; then` branch" });
    try c.expectLines("no else", try problemsOf(a, buck, head ++ step ++ "          set -eo pipefail\n          if [ \"$EVENT\" = pull_request ]; then\n          fi\n"), &.{"has no `else` (the push to main)"});
    try c.expectLines("no fi", try problemsOf(a, buck, head ++ step ++ "          set -eo pipefail\n          if [ \"$EVENT\" = pull_request ]; then\n          else\n"), &.{"the build step's `if` has no `fi`"});
    // The whole script, written out for the compiler `t`, passes.
    var script = std.ArrayList(u8).init(a);
    try script.appendSlice(head ++ step);
    for (try ft.buildStepLines(a, "t")) |l| try script.writer().print("          {s}\n", .{l});
    try c.expectLines("whole", try problemsOf(a, buck, script.items), &.{});
}
