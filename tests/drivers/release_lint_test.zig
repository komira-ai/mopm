//! //:release_workflow: the release pipeline's lint rules (tests/drivers/release_lint.zig) over the
//! real .github/workflows/release.yml, release-beta-user.yml, and release-build.yml, and each rule shown able to fail: a
//! copy of the real file with one known defect must report the matching message.
//!
//! What the rules protect: only `publish` holds `contents: write` (to create the release of an existing tag, with
//! `--verify-tag`), and `tag` creates the tag through a token of the release bot App for this repository alone,
//! both under the exact push-to-main `if:`, so a manual run cannot tag or publish; only `attest` may write the attestation
//! scopes; `attest` needs `beta-user`, which needs `build`, so a red platform leg of the user-level beta stops
//! the release before anything is signed, and `tag` needs `verify`, so a failing attest, signature or verify
//! leaves no orphan tag; `publish` needs `verify`, `verify` needs `build`; the version
//! that is built and tested is the version that is tagged and released; `publish` releases the verified
//! files and nothing else; every platform leg of the user beta is required; and the path filter skips
//! docs and CI only.
//!
//! The last stage, `bump`, writes to komira-internal through an App token: it holds `contents: read` here, is the
//! only job that names the token, pins the action, and nothing needs it (a failed bump un-releases nothing); the
//! variants at the end of this file inject each way of breaking that.

const std = @import("std");
const c = @import("lint_common.zig");
const rl = @import("release_lint.zig");
const Allocator = std.mem.Allocator;

const release_path = ".github/workflows/release.yml";
const user_path = ".github/workflows/release-beta-user.yml";
const build_path = ".github/workflows/release-build.yml";
const ci_path = ".github/workflows/ci.yml";
const farm_macos_path = ".github/workflows/farm-macos.yml";
const image_path = ".github/workflows/release-image.yml";

fn real(a: Allocator, path: []const u8) ![]u8 {
    const tree = try c.loadTree(a);
    return tree.read(a, path);
}

fn problemsOf(a: Allocator, path: []const u8, text: []const u8) ![]const []const u8 {
    var out = c.Out.init(a);
    if (std.mem.eql(u8, path, user_path)) {
        try rl.userBetaProblems(a, text, &out);
    } else if (std.mem.eql(u8, path, image_path)) {
        try rl.imageProblems(a, text, &out);
    } else if (std.mem.eql(u8, path, build_path)) {
        try rl.buildDebProblems(a, text, &out);
    } else if (std.mem.eql(u8, path, ci_path)) {
        try rl.ciMinosProblems(a, text, &out);
        try rl.ciSwitchProblems(a, text, &out);
    } else if (std.mem.eql(u8, path, farm_macos_path)) {
        try rl.farmMacosSwitchProblems(a, text, &out);
    } else try rl.problems(a, text, &out);
    return out.items;
}

test "the real release.yml, release-beta-user.yml, release-image.yml, release-build.yml, ci.yml and farm-macos.yml pass every rule" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ release_path, user_path, image_path, build_path, ci_path, farm_macos_path }) |p| {
        const got = try problemsOf(a, p, try real(a, p));
        for (got) |l| std.debug.print("{s}\n", .{l});
        try std.testing.expectEqual(@as(usize, 0), got.len);
    }
}

/// Injects `to` where `from` is in `path` (it must apply, once) and requires a problem containing `needle`.
fn defectIn(path: []const u8, name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(path, "", name, from, to, needle);
}

/// Like defectIn, but `from` is looked for after `anchor` (a job's header); with no anchor it is the LAST
/// occurrence, which is `bump`'s when its token step spells what `tag`'s does (`bump` is the last job), and it
/// must apply at least once. With an anchor it is the first occurrence after it.
fn defectAfter(path: []const u8, anchor: []const u8, name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, path);
    const start = if (anchor.len == 0) 0 else (std.mem.indexOf(u8, text, anchor) orelse {
        std.debug.print("variant '{s}' does not apply: the anchor {s} is not in {s}\n", .{ name, anchor, path });
        return error.TestUnexpectedResult;
    });
    const at = (if (anchor.len == 0) std.mem.lastIndexOf(u8, text, from) else std.mem.indexOfPos(u8, text, start, from)) orelse {
        std.debug.print("variant '{s}' does not apply: {s} is not in {s}\n", .{ name, from, path });
        return error.TestUnexpectedResult;
    };
    const faulty = try std.mem.concat(a, u8, &.{ text[0..at], to, text[at + from.len ..] });
    const got = try problemsOf(a, path, faulty);
    var found = false;
    for (got) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) found = true;
    }
    std.debug.print("{s} defect: {s} ({d} problem(s))\n", .{ if (found) "red " else "NOT RED", name, got.len });
    if (!found) {
        for (got) |l| std.debug.print("  {s}\n", .{l});
        return error.TestUnexpectedResult;
    }
}

fn variant(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectIn(release_path, name, from, to, needle);
}

/// A variant inside the `tag` job (the first occurrence after its header).
fn tagDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, "\n  tag:\n", name, from, to, needle);
}

fn userDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectIn(user_path, name, from, to, needle);
}

const push_main = "if: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}";
const tag_head = "  tag:\n    needs: [plan, build, beta-user, verify, image]\n    ";
/// The headers of build and beta-user as release.yml spells them, with the `if:` that skips them for a release that is complete.
const not_complete_if = "    if: ${{ needs.plan.outputs.complete != 'true' }}\n";
const build_if_head = "  build:\n    needs: plan\n" ++ not_complete_if;
const user_if_head = "  beta-user:\n    needs: [plan, build]\n" ++ not_complete_if;

test "defect: publish does not need verify" {
    try variant("publish without verify", "  publish:\n    needs: [tag, verify]", "  publish:\n    needs: [tag]", "publish must need verify");
}

test "defect: verify does not need build" {
    try variant("verify without build", "    needs: [plan, build, attest]\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      attestations: read", "    needs: [plan, attest]\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      attestations: read", "verify must need build");
}

test "defect: tag does not need the user-level beta, or the plan" {
    try variant("tag without beta-user", tag_head, "  tag:\n    needs: [plan, build]\n    ", "tag must need beta-user");
    try variant("tag without verify (an orphan tag when attest, sign or verify fails)", tag_head, "  tag:\n    needs: [plan, build, beta-user]\n    ", "tag must need verify");
    try variant("tag without plan", tag_head, "  tag:\n    needs: [build, beta-user]\n    ", "tag must need plan");
    try variant("tag without any need", tag_head, "  tag:\n    needs: []\n    ", "tag must need beta-user");
    try variant("tag without image (a tag for a release whose image failed its smoke test)", tag_head, "  tag:\n    needs: [plan, build, beta-user, verify]\n    ", "tag must need image");
}

test "defect: the user-level beta does not gate on the build, or the plan on the lint" {
    try variant("beta-user without build", "  beta-user:\n    needs: [plan, build]", "  beta-user:\n    needs: [plan]", "beta-user must need build");
    try variant("plan without lint", "    needs: [beta, lint, beta-macos]", "    needs: [beta, beta-macos]", "plan must need lint");
    try variant("plan without beta", "    needs: [beta, lint, beta-macos]", "    needs: [lint, beta-macos]", "plan must need beta");
    try variant("plan without the macOS checks on the farm", "    needs: [beta, lint, beta-macos]", "    needs: [beta, lint]", "plan must need beta-macos");
}

test "defect: the stages call the right workflows" {
    try variant("beta-user calls the build", "    uses: ./.github/workflows/release-beta-user.yml", "    uses: ./.github/workflows/release-build.yml", "beta-user must call ./.github/workflows/release-beta-user.yml");
    try variant("lint calls ci", "    uses: ./.github/workflows/lint.yml", "    uses: ./.github/workflows/ci.yml", "lint must call ./.github/workflows/lint.yml");
    try variant("beta calls lint", "    uses: ./.github/workflows/ci.yml", "    uses: ./.github/workflows/lint.yml", "beta must call ./.github/workflows/ci.yml");
    try variant("beta-macos calls farm.yml (the linux farm build, which a pull request runs)", "    uses: ./.github/workflows/farm-macos.yml", "    uses: ./.github/workflows/farm.yml", "beta-macos must call ./.github/workflows/farm-macos.yml");
}

/// The header of beta-macos as release.yml spells it: the id-token grant for farm-connect in the workflow it calls.
const macos_head = "  beta-macos:\n    permissions:\n      contents: read\n      id-token: write\n";

test "defect: the macOS checks on the farm (beta-macos) lose their grant, gain a write, a skip or an error budget, or go" {
    try variant("beta-macos without id-token (farm-connect cannot join the farm)", macos_head, "  beta-macos:\n    permissions:\n      contents: read\n", "beta-macos: needs id-token: write");
    try variant("beta-macos writes contents", macos_head, "  beta-macos:\n    permissions:\n      contents: write\n      id-token: write\n", "beta-macos: contents: write is not allowed here");
    try variant("beta-macos with an if (a release that skips its macOS checks)", macos_head, macos_head ++ "    if: ${{ github.event_name == 'push' }}\n", "beta-macos must not have an if:");
    try variant("beta-macos with continue-on-error", macos_head, macos_head ++ "    continue-on-error: true\n", "beta-macos must not set continue-on-error");
    try variant("no beta-macos job", macos_head ++ "    uses: ./.github/workflows/farm-macos.yml\n", "", "jobs are");
}

test "defect: contents: write in verify" {
    try variant("verify writes contents", "      contents: read\n      attestations: read", "      contents: write\n      attestations: read", "verify: contents: write is not allowed here");
}

test "defect: tag runs on a manual run" {
    try variant("tag on dispatch", tag_head ++ push_main, "  tag:\n    needs: [plan, build, beta-user, verify, image]\n    if: ${{ github.event_name == 'push' || github.event_name == 'workflow_dispatch' }}", "tag must run only under if");
    try variant("tag with no if", tag_head ++ push_main ++ "\n", "  tag:\n    needs: [plan, build, beta-user, verify, image]\n", "tag must run only under if");
}

test "defect: publish runs on a manual run, or has no if" {
    try variant("publish with no if", "    needs: [tag, verify]\n    " ++ push_main ++ "\n", "    needs: [tag, verify]\n", "publish must run only under if");
    try variant("publish on any branch", "    needs: [tag, verify]\n    " ++ push_main, "    needs: [tag, verify]\n    if: ${{ github.event_name == 'push' }}", "publish must run only under if");
}

test "defect: publish behind an approval, or with more scopes than contents" {
    try variant("publish with an environment", "    needs: [tag, verify]\n    " ++ push_main ++ "\n", "    needs: [tag, verify]\n    " ++ push_main ++ "\n    environment: prod\n", "publish must not use an environment");
    try variant("publish with id-token", "    timeout-minutes: 15\n    permissions:\n      contents: write\n", "    timeout-minutes: 15\n    permissions:\n      contents: write\n      id-token: write\n", "publish: id-token: write is not allowed here");
    try variant("publish without contents write", "    timeout-minutes: 15\n    permissions:\n      contents: write\n", "    timeout-minutes: 15\n    permissions:\n      contents: read\n", "publish: needs contents: write");
}

test "defect: attest loses or gains a scope" {
    try variant("attest without attestations", "      id-token: write\n      attestations: write\n", "      id-token: write\n", "attest: needs attestations: write");
    try defectAfter(release_path, "\n  attest:\n", "attest with contents write", "    permissions:\n      contents: read\n      id-token: write", "    permissions:\n      contents: write\n      id-token: write", "attest: contents: write is not allowed here");
    try variant("the user-level beta with a scope", user_if_head ++ "    permissions:\n      contents: read\n", user_if_head ++ "    permissions:\n      contents: read\n      id-token: write\n", "beta-user: id-token: write is not allowed here");
}

test "defect: a bare write-all, a continue-on-error, an if where none belongs" {
    try variant("verify with write-all", "    permissions:\n      contents: read\n      attestations: read\n", "    permissions: write-all\n", "grants every scope");
    try variant("beta continue-on-error", "  beta:\n    permissions:\n      contents: read\n", "  beta:\n    continue-on-error: true\n    permissions:\n      contents: read\n", "beta must not set continue-on-error");
    try variant("beta-user continue-on-error", "  beta-user:\n    needs: [plan, build]\n", "  beta-user:\n    needs: [plan, build]\n    continue-on-error: true\n", "beta-user must not set continue-on-error");
    try variant("build with another if", build_if_head, "  build:\n    needs: plan\n    if: ${{ always() }}\n", "build must run only under if:");
    try variant("beta-user with another if", user_if_head, "  beta-user:\n    needs: [plan, build]\n    if: ${{ github.event_name == 'push' }}\n", "beta-user must run only under if:");
    try variant("plan with an if", "  plan:\n    needs: [beta, lint, beta-macos]\n", "  plan:\n    needs: [beta, lint, beta-macos]\n    if: ${{ github.event_name == 'workflow_dispatch' }}\n", "plan must not have an if:");
}

test "defect: the order of the stages" {
    try variant("build without plan", "  build:\n    needs: plan", "  build:\n    needs: beta", "build must need plan");
    try variant("attest without build", "  attest:\n    needs: [plan, build, beta-user]", "  attest:\n    needs: [plan, beta-user]", "attest must need build");
    try variant("attest without beta-user (it would sign untested files)", "  attest:\n    needs: [plan, build, beta-user]", "  attest:\n    needs: [plan, build]", "attest must need beta-user");
}

test "release.yml: a release the plan found complete is not built or tested again, and the stages after the build wait for it" {
    // build and beta-user: that `if:` exactly, so neither runs for a complete release nor is skipped for another reason
    try variant("build without the if", build_if_head, "  build:\n    needs: plan\n", "build must run only under if:");
    try variant("beta-user without the if", user_if_head, "  beta-user:\n    needs: [plan, build]\n", "beta-user must run only under if:");
    try variant("build skipped for an incomplete release", build_if_head, "  build:\n    needs: plan\n    if: ${{ needs.plan.outputs.complete == 'true' }}\n", "build must run only under if:");
    try variant("beta-user skipped for an incomplete release", user_if_head, "  beta-user:\n    needs: [plan, build]\n    if: ${{ needs.plan.outputs.complete == 'false' }}\n", "beta-user must run only under if:");
    // the plan says whether the release is complete, and is able to find out
    try variant("plan does not output complete", "      complete: ${{ steps.plan.outputs.complete }}\n", "", "plan must output complete");
    try variant("plan is not given the directory to hold the release in", " --held-dir \"$RUNNER_TEMP/held\"", "", "plan must pass --held-dir");
    // nothing after the build can run without it: each stage waits for the one before, and none has an if: that could run it anyway
    try variant("attest without build", "  attest:\n    needs: [plan, build, beta-user]", "  attest:\n    needs: [plan, beta-user]", "attest must need build");
    try variant("verify without attest", "  verify:\n    needs: [plan, build, attest]", "  verify:\n    needs: [plan, build]", "verify must need attest");
    try defectAfter(release_path, "\n  publish:\n", "publish with an if of its own", push_main, "if: ${{ always() }}", "publish must run only under if:");
}

test "defect: the data flow (the tested version is the tagged and released version)" {
    // The build is given another version than the plan's, so the tested bytes would not be the released ones.
    try variant("build given the tag's version", "    uses: ./.github/workflows/release-build.yml\n    with:\n      version: ${{ needs.plan.outputs.version }}", "    uses: ./.github/workflows/release-build.yml\n    with:\n      version: ${{ needs.tag.outputs.version }}", "build must be given version");
    try variant("beta-user given a literal version", "    uses: ./.github/workflows/release-beta-user.yml\n    with:\n      version: ${{ needs.plan.outputs.version }}", "    uses: ./.github/workflows/release-beta-user.yml\n    with:\n      version: 0.0.0", "beta-user must be given version");
    try variant("tag not told the planned version", " --expect-version \"$PLANNED\"", "", "tag must pass --expect-version");
    try variant("tag at another commit", " tag --sha \"$GITHUB_SHA\"", " tag --sha \"$GITHUB_REF\"", "tag must tag the pushed commit");
    try variant("tag planned from another job", "          PLANNED: ${{ needs.plan.outputs.version }}", "          PLANNED: 0.0.1", "tag must set PLANNED");
    try variant("verify with another version", "          VERSION: ${{ needs.plan.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" verify-dir", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" verify-dir", "verify must set VERSION");
    try variant("plan outputs nothing", "      version: ${{ steps.plan.outputs.version }}", "      other: ${{ steps.plan.outputs.version }}", "plan must output version");
}

test "defect: publish releases something other than the verified files" {
    try defectAfter(release_path, "\n  publish:\n", "publish downloads the unverified assets", "          name: verified-assets\n          path: dist\n", "          name: signed-assets\n          path: dist\n", "publish must download exactly the artifacts verified-assets and notes-pin");
    try variant("publish downloads other notes", "          name: notes-pin\n          path: notes\n", "          name: signed-assets\n          path: notes\n", "publish must download exactly the artifacts verified-assets and notes-pin");
    try variant("verify downloads a build artifact", "          name: signed-assets\n          path: dist\n      - name: Install Zig 0.12.0 (sha256-pinned)\n        run: echo \"$(tools/install_zig.sh \"$RUNNER_TEMP/zig\")\" >> \"$GITHUB_PATH\"\n      - uses: sigstore", "          name: release-linux-x86_64\n          path: dist\n      - name: Install Zig 0.12.0 (sha256-pinned)\n        run: echo \"$(tools/install_zig.sh \"$RUNNER_TEMP/zig\")\" >> \"$GITHUB_PATH\"\n      - uses: sigstore", "verify must download exactly the artifact signed-assets");
}

test "defect: attest signs an unmerged commit" {
    const guard = "    if: github.ref == 'refs/heads/main'\n";
    // A dispatch from a branch would sign and attest a commit nobody merged, and publish a Sigstore entry for it.
    try variant("attest with no main guard", guard, "", "attest must run only under if");
    try variant("attest guarded by the event only", guard, "    if: github.event_name == 'push'\n", "attest must run only under if");
    try variant("attest guarded on any ref", guard, "    if: github.ref != ''\n", "attest must run only under if");
    try variant("an if on verify", "  verify:\n    needs: [plan, build, attest]\n", "  verify:\n    needs: [plan, build, attest]\n    if: ${{ always() }}\n", "verify must not have an if:");
}

test "defect: a dry run's signatures cannot be published or mis-pinned" {
    // verify pins the trigger of the run that signed; a hardcoded `push` would refuse every dry run.
    try variant("verify without --trigger", " --trigger \"$GITHUB_EVENT_NAME\"", "", "verify must pass --trigger");
    try variant("verify with a hardcoded push trigger", " --trigger \"$GITHUB_EVENT_NAME\"", " --trigger push", "verify must pass --trigger");
    // publish must never run on a dispatch, whose signatures verify accepted for a dry run.
    try variant("publish on a dispatch", "    needs: [tag, verify]\n    " ++ push_main, "    needs: [tag, verify]\n    if: ${{ github.event_name == 'push' || github.event_name == 'workflow_dispatch' }}", "publish must run only under if");
}

test "defect: an artifact attest's release-* download would merge into dist" {
    // 'Re-run all jobs' would download these with the build's artifacts and wedge the run.
    try variant("attest uploads release-assets", "          name: signed-assets\n          path: |", "          name: release-assets\n          path: |", "attest's download pattern release-* would also match");
    try variant("verify uploads release-notes", "          name: notes-pin\n          path: notes/", "          name: release-notes\n          path: notes/", "attest's download pattern release-* would also match");
    try variant("attest uploads another name", "          name: signed-assets\n          path: |", "          name: other\n          path: |", "attest must upload exactly the artifact signed-assets");
}

test "defect: no signatures" {
    try variant("attest does not sign", "        run: '\"$RUNNER_TEMP/release\" sign dist'", "        run: '\"$RUNNER_TEMP/release\" check dist'", "attest must sign the files");
    try variant("verify without cosign", "      - uses: sigstore/cosign-installer@6f9f17788090df1f26f669e9d70d6ae9567deba6 # v4.1.2\n        with:\n          cosign-release: 'v3.0.6'\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Verify", "      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Verify", "verify needs cosign");
}

test "release.yml: each install of cosign names the release the retry reads" {
    // The install in `verify` and the one in `attest`: the action's default, another release, and a renamed input are each refused.
    const step = "      - uses: sigstore/cosign-installer@6f9f17788090df1f26f669e9d70d6ae9567deba6 # v4.1.2\n        with:\n          cosign-release: 'v3.0.6'\n";
    const bare = "      - uses: sigstore/cosign-installer@6f9f17788090df1f26f669e9d70d6ae9567deba6 # v4.1.2\n";
    const needle = "installs cosign without `cosign-release: v3.0.6`";
    try defectAfter(release_path, "\n  verify:\n", "verify takes the action's default", step, bare, needle);
    try defectAfter(release_path, "\n  attest:\n", "attest takes the action's default", step, bare, needle);
    try defectAfter(release_path, "\n  verify:\n", "verify installs another release", "cosign-release: 'v3.0.6'", "cosign-release: 'v3.0.5'", needle);
    try defectAfter(release_path, "\n  attest:\n", "attest names the input wrongly", "cosign-release: 'v3.0.6'", "cosign-version: 'v3.0.6'", needle);
}

test "defect: triggers and concurrency" {
    try variant("a tag trigger", "    branches: [main]\n    # A push", "    branches: [main]\n    tags: [\"v*\"]\n    # A push", "push has the key `tags`");
    try variant("any branch", "    branches: [main]\n    # A push", "    branches: [main, dev]\n    # A push", "push must be limited to branches [main]");
    try variant("a pull_request trigger", "  workflow_dispatch:\n\npermissions:", "  workflow_dispatch:\n  pull_request:\n\npermissions:", "not exactly push and workflow_dispatch");
    try variant("cancelling runs", "  cancel-in-progress: false", "  cancel-in-progress: true", "concurrency must be group");
    // The old group: a manual dry run would share it and displace a pending push release.
    try variant("one group for dry runs and releases", "  group: release-${{ github.event_name == 'push' && 'push' || github.run_id }}\n", "  group: release\n", "concurrency must be group");
    try variant("a group per ref", "  group: release-${{ github.event_name == 'push' && 'push' || github.run_id }}\n", "  group: release-${{ github.ref }}\n", "concurrency must be group");
}

test "defect: the path filter" {
    try variant("a filter that skips sources", "      - \".github/**\"\n", "      - \".github/**\"\n      - \"src/**\"\n", "paths-ignore skips src/cli/main.zig");
    try variant("a filter that skips VERSION", "      - \"**.md\"\n", "      - \"**.md\"\n      - \"VERSION\"\n", "paths-ignore skips VERSION");
    try variant("a filter that releases docs", "      - \"docs/**\"\n", "", "paths-ignore does not skip docs/design/overview.txt");
    try variant("a filter that releases a CI change", "      - \".github/**\"\n", "", "paths-ignore does not skip .github/workflows/ci.yml");
    try variant("a filter that releases a markdown change", "      - \"**.md\"\n", "", "paths-ignore does not skip README.md");
    try variant("a `paths` filter instead", "    paths-ignore:\n", "    paths:\n", "push uses `paths`");
}

test "defect: a platform leg of the user-level beta is skipped, optional or missing" {
    try userDefect("no macOS leg", "          - { target: macos-arm64, os: macos-15 }\n", "", "lacks the leg macos-arm64 on macos-15");
    try userDefect("no linux arm64 leg", "          - { target: linux-aarch64, os: ubuntu-24.04-arm }\n", "", "lacks the leg linux-aarch64 on ubuntu-24.04-arm");
    try userDefect("no linux x86_64 leg", "          - { target: linux-x86_64, os: ubuntu-24.04 }\n", "", "lacks the leg linux-x86_64 on ubuntu-24.04");
    try userDefect("a leg on another runner", "{ target: macos-arm64, os: macos-15 }", "{ target: macos-arm64, os: macos-14 }", "lacks the leg macos-arm64 on macos-15");
    try userDefect("an extra leg", "          - { target: macos-arm64, os: macos-15 }\n", "          - { target: macos-arm64, os: macos-15 }\n          - { target: linux-riscv64, os: ubuntu-24.04 }\n", "the matrix has 4 legs");
    try userDefect("an excluded leg", "      matrix:\n        include:", "      matrix:\n        exclude:\n          - { target: macos-arm64 }\n        include:", "the matrix has the key exclude");
    try userDefect("legs that may fail", "    timeout-minutes: 90\n", "    timeout-minutes: 90\n    continue-on-error: true\n", "user must not set continue-on-error");
    try userDefect("legs that run only sometimes", "    timeout-minutes: 90\n", "    timeout-minutes: 90\n    if: ${{ github.event_name == 'push' }}\n", "user must not set if");
    try userDefect("a step that skips macOS", "      - name: Install Zig 0.12.0 (sha256-pinned)\n", "      - name: Install Zig 0.12.0 (sha256-pinned)\n        if: ${{ matrix.os != 'macos-15' }}\n", "must not set if");
    try userDefect("a step that may fail", "      - name: Build the user walk (tests/drivers/user_beta.zig)\n", "      - name: Build the user walk (tests/drivers/user_beta.zig)\n        continue-on-error: true\n", "must not set continue-on-error");
    try userDefect("another trigger", "on:\n  workflow_call:", "on:\n  pull_request:\n  workflow_call:", "not exactly workflow_call");
}

test "defect: the user-level beta tests something other than the candidate, or less than the walk" {
    try userDefect("a fixed artifact", "          name: release-${{ matrix.target }}\n", "          name: release-linux-x86_64\n", "user must download exactly the build's artifact");
    try userDefect("no version check", " --version \"$VERSION\" --tarball", " --tarball", "the walk must be given --version");
    try userDefect("no install path", " --install-sh site/static/install.sh", "", "the walk must be given --install-sh");
    try userDefect("no mojo", " --mojo-env tests/mojo_env/.mopm/env", "", "the walk must be given --mojo-env tests/mojo_env/.mopm/env");
    try userDefect("no registry", " --fake-registry \"$RUNNER_TEMP/mopm-fake-registry\"", "", "the walk must be given --fake-registry");
    try userDefect("the walk not built", "        run: zig build-exe tests/drivers/user_beta.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/user_beta\"", "        run: zig build-exe tools/release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/user_beta\"", "user must build tests/drivers/user_beta.zig");
    try userDefect("write permission", "permissions:\n  contents: read\n\njobs:\n  user:\n", "permissions:\n  contents: read\n\njobs:\n  user:\n    permissions:\n      contents: write\n", "user holds a permission other than read");
    // The walk must really run, in full, on the candidate, and fail the leg when it fails.
    try userDefect("the walk still given --pixi (sync takes none)", " --zig zig --native-fixture", " --pixi pixi --zig zig --native-fixture", "the walk must not be given --pixi");
    // The Mojo environment is made by the candidate's own sync, in tests/mojo_env, before the walk.
    try userDefect("the Mojo environment made by pixi", "        run: '\"$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET/mopm\" sync --locked'", "        run: pixi install --manifest-path tests/e2e/pixi.toml", "user must make the Mojo environment with exactly");
    try userDefect("a pixi install step", "      - name: Unpack the candidate\n", "      - name: Install pixi\n        run: tools/install_pixi.sh \"$RUNNER_TEMP/pixi\"\n      - name: Unpack the candidate\n", "no step may use pixi");
    try userDefect("the Mojo environment made in the wrong directory", "        working-directory: tests/mojo_env\n", "", "user must make the Mojo environment with exactly");
    try userDefect("sync without --locked", " sync --locked'", " sync'", "user must make the Mojo environment with exactly");
    // The native step: without the zig that compiles the C library, or the fixture, the walk would only report it skipped.
    try userDefect("no zig for the native fixture", " --zig zig", "", "the walk must be given --zig zig");
    try userDefect("no native fixture", " --native-fixture tests/e2e/natws/shimlib", "", "the walk must be given --native-fixture tests/e2e/natws/shimlib");
    try userDefect("no --ci (a skipped step stays green)", " --ci'", "'", "the walk must be given --ci");
    try userDefect("a mopm from PATH instead of the candidate", " \"$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET/mopm\" \"$RUNNER_TEMP/walk\"", " mopm \"$RUNNER_TEMP/walk\"", "first argument must be the candidate binary");
    try userDefect("a binary beside the candidate", "\"$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET/mopm\" \"$RUNNER_TEMP/walk\"", "\"$RUNNER_TEMP/candidate/mopm\" \"$RUNNER_TEMP/walk\"", "first argument must be the candidate binary");
    try userDefect("|| true on the walk", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci'", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci || true'", "must not contain |");
    try userDefect("|| : on the walk", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci'", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci || :'", "must not contain |");
    try userDefect("; true on the walk", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci'", " --zig zig --native-fixture tests/e2e/natws/shimlib --ci; true'", "must not contain ;");
    try userDefect("a tarball that is not the candidate", "--tarball \"$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET.tar.gz\"", "--tarball \"$RUNNER_TEMP/other.tar.gz\"", "the walk must be given --tarball");
    // What passed is what is attested.
    try userDefect("the record names another tarball", "record \"$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET.tar.gz\" \"$RUNNER_TEMP/tested\"", "record \"$RUNNER_TEMP/candidate/mopm-$VERSION-linux-x86_64.tar.gz\" \"$RUNNER_TEMP/tested\"", "user must run exactly");
    try userDefect("the record is not uploaded under the leg's name", "          name: tested-${{ matrix.target }}\n", "          name: tested\n", "user must upload the record as the artifact tested-");
    try userDefect("the release tool is not built", "      - name: Build the release tool\n        run: zig build-exe tools/release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/release\"\n", "", "user must build tools/release.zig");
}

test "defect: attest signs files the user beta did not pass" {
    try variant("attest does not compare with the tested records", "        run: '\"$RUNNER_TEMP/release\" tested dist tested'", "        run: '\"$RUNNER_TEMP/release\" check dist'", "attest must run exactly");
    try variant("attest does not download the records", "          pattern: tested-*\n", "          pattern: release-*\n", "attest must download the records");
    try variant("attest checks the records only after writing SHA256SUMS", "        run: '\"$RUNNER_TEMP/release\" tested dist tested'\n      - name: Write SHA256SUMS (exactly the three tarballs and the two .debs) and check it\n        run: '\"$RUNNER_TEMP/release\" sums dist'\n", "        run: '\"$RUNNER_TEMP/release\" sums dist'\n      - name: Write SHA256SUMS (exactly the three tarballs and the two .debs) and check it\n        run: '\"$RUNNER_TEMP/release\" tested dist tested'\n", "attest must check the tested records before it writes SHA256SUMS");
}

test "the glob matcher reads patterns as GitHub does" {
    const t = std.testing;
    try t.expect(rl.globMatch("**.md", "README.md"));
    try t.expect(rl.globMatch("**.md", "spec/a/b.md"));
    try t.expect(!rl.globMatch("**.md", "README.mdx"));
    try t.expect(rl.globMatch("docs/**", "docs/a/b.txt"));
    try t.expect(!rl.globMatch("docs/**", "docsx/a"));
    try t.expect(!rl.globMatch("docs/**", "src/docs/a"));
    try t.expect(rl.globMatch("*.md", "README.md"));
    try t.expect(!rl.globMatch("*.md", "docs/README.md"));
    try t.expect(rl.globMatch(".github/**", ".github/workflows/release.yml"));
    try t.expect(rl.globMatch("VERSION", "VERSION"));
    try t.expect(!rl.globMatch("VERSION", "VERSIONS"));
    try t.expect(!rl.globMatch("", "x"));
}

// ---- bump: the last stage, which writes to komira-internal through the release bot's App token ----

const bump_head = "  bump:\n    needs: [tag, publish]\n    ";
const bump_perms = "    permissions:\n      contents: read\n    steps:\n      - uses: actions/checkout";

/// A variant inside release.yml's `bump` job (the first occurrence after its header): image-push-dockerhub, after bump, spells
/// bump's permissions too.
fn bumpDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, "\n  bump:\n", name, from, to, needle);
}
const app_use = "        uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510 # v3.3.0\n";

test "defect: bump does not need publish, or runs on a manual run" {
    try variant("bump without publish", bump_head ++ push_main, "  bump:\n    needs: [tag]\n    " ++ push_main, "bump must need publish");
    try variant("bump with no if", bump_head ++ push_main ++ "\n", "  bump:\n    needs: [tag, publish]\n", "bump must run only under if");
    try variant("bump on any branch", bump_head ++ push_main, bump_head ++ "if: ${{ github.event_name == 'push' }}", "bump must run only under if");
    try variant("bump on a manual run", bump_head ++ push_main, bump_head ++ "if: ${{ always() }}", "bump must run only under if");
}

test "defect: bump holds a write scope here, or more than contents" {
    try bumpDefect("bump writes contents", bump_perms, "    permissions:\n      contents: write\n    steps:\n      - uses: actions/checkout", "bump: contents: write is not allowed here");
    try bumpDefect("bump writes pull requests", bump_perms, "    permissions:\n      contents: read\n      pull-requests: write\n    steps:\n      - uses: actions/checkout", "bump: pull-requests: write is not allowed here");
    try bumpDefect("bump reads more than contents", bump_perms, "    permissions:\n      contents: read\n      id-token: read\n    steps:\n      - uses: actions/checkout", "bump: permissions must be exactly contents: read");
    try bumpDefect("bump with no permissions", bump_perms, "    steps:\n      - uses: actions/checkout", "bump: permissions must be exactly contents: read");
    try bumpDefect("bump with write-all", bump_perms, "    permissions: write-all\n    steps:\n      - uses: actions/checkout", "grants every scope");
    try bumpDefect("bump that may fail quietly", bump_head ++ push_main ++ "\n", bump_head ++ push_main ++ "\n    continue-on-error: true\n", "bump must not set continue-on-error");
}

test "defect: a failed bump must not stop or un-release anything" {
    try variant("publish needs bump", "  publish:\n    needs: [tag, verify]", "  publish:\n    needs: [tag, verify, bump]", "publish must not need bump");
    try variant("verify needs bump", "    needs: [plan, build, attest]\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      attestations: read", "    needs: [plan, build, attest, bump]\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      attestations: read", "verify must not need bump");
}

test "defect: another job names the App token" {
    try variant("publish mints the token", "  publish:\n    needs: [tag, verify]\n    " ++ push_main ++ "\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: write\n    steps:\n", "  publish:\n    needs: [tag, verify]\n    " ++ push_main ++ "\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: write\n    steps:\n      - uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n", "publish names the release bot's App token");
    try variant("plan reads the key", "          GH_TOKEN: ${{ github.token }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" plan", "          GH_TOKEN: ${{ github.token }}\n          KEY: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" plan", "plan names the release bot's App token");
    try variant("verify reads the app id", "          VERSION: ${{ needs.plan.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" verify-dir", "          VERSION: ${{ needs.plan.outputs.version }}\n          ID: ${{ vars.RELEASE_BOT_APP_ID }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" verify-dir", "verify names the release bot's App token");
    try variant("publish takes the token of bump", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "          VERSION: ${{ needs.tag.outputs.version }}\n          T: ${{ steps.app.outputs.token }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "publish names the release bot's App token");
    try variant("the workflow's env holds the key", "permissions:\n  contents: read\n\n# One release run", "permissions:\n  contents: read\nenv:\n  K: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n\n# One release run", "env names the release bot's App token");
}

test "defect: the App token step of bump" {
    try variant("an unpinned action", "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510", "actions/create-github-app-token@v3", "bump must use actions/create-github-app-token@<full commit sha>");
    try variant("a short sha", "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510", "actions/create-github-app-token@64ab729", "bump must use actions/create-github-app-token@<full commit sha>");
    try variant("another action mints the token", app_use, "        uses: someone/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n", "bump must use actions/create-github-app-token@");
    try variant("no token step", "      - name: Mint the installation token of the release bot, for komira-internal only\n        id: app\n" ++ app_use ++ "        with:\n          app-id: ${{ vars.RELEASE_BOT_APP_ID }}\n          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n          owner: komira-ai\n          repositories: komira-internal\n          permission-contents: write\n          permission-pull-requests: write\n", "", "bump must mint the token with exactly one actions/create-github-app-token step, has 0");
    try variant("the app id from a literal", "          app-id: ${{ vars.RELEASE_BOT_APP_ID }}", "          app-id: 5395718", "the token step must set app-id");
    try variant("another key", "          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}", "          private-key: ${{ secrets.OTHER_KEY }}", "the token step must set private-key");
    try variant("another owner", "          owner: komira-ai\n", "          owner: someone\n", "the token step must set owner");
    try variant("a token for every repository of the owner", "          repositories: komira-internal\n", "", "the token step must set repositories");
    try variant("a token for two repositories", "          repositories: komira-internal\n", "          repositories: komira-internal,mopm\n", "the token step must set repositories");
    try variant("an extra input", "          permission-pull-requests: write\n", "          permission-pull-requests: write\n          permission-issues: write\n", "the token step takes exactly the inputs app-id, private-key, owner, repositories, permission-contents, permission-pull-requests");
    // The token holds only contents and pull-requests write on komira-internal, not every scope the App has.
    try variant("a token with no pull-requests scope named", "          permission-pull-requests: write\n", "", "the token step must set permission-pull-requests");
    try variant("a token with no contents scope named", "          permission-contents: write\n", "", "the token step must set permission-contents");
    try variant("a token with a wider scope", "          permission-contents: write\n", "          permission-contents: admin\n", "the token step must set permission-contents");
    try variant("no step id", "        id: app\n", "", "the token step must have id: app");
}

test "defect: the step that runs the tool" {
    try variant("the token in argv", " --workdir \"$RUNNER_TEMP/bump\"'", " --workdir \"$RUNNER_TEMP/bump\" --token \"$GH_TOKEN\"'", "bump must run exactly");
    try variant("another submodule", " --submodule mopm ", " --submodule komira ", "bump must run exactly");
    try variant("another repository", " --internal-repo komira-ai/komira-internal", " --internal-repo komira-ai/komira", "bump must run exactly");
    try variant("another commit", " --sha \"$GITHUB_SHA\" --internal-repo", " --sha \"$GITHUB_REF\" --internal-repo", "bump must run exactly");
    try variant("another version", " bump-internal --version \"$VERSION\"", " bump-internal --version 0.0.0", "bump must run exactly");
    try variant("version from the plan", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n          VERSION: ${{ needs.tag.outputs.version }}", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n          VERSION: ${{ needs.plan.outputs.version }}", "bump must set VERSION to");
    try variant("the default token", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "          GH_TOKEN: ${{ github.token }}\n", "the step that runs the tool must set GH_TOKEN to");
    try variant("no token", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n          VERSION: ${{ needs.tag.outputs.version }}", "          VERSION: ${{ needs.tag.outputs.version }}", "the step that runs the tool must set GH_TOKEN to");
    try variant("the tool does not run", " bump-internal --version", " bump-nothing --version", "bump must run the tool step containing `bump-internal`");
}

test "defect: where the token lives in bump" {
    // Built after the token exists.
    try variant("the tool built after the token", "      # Built before any step holds the token, so no build runs beside it.\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Mint", "      - name: Mint", "bump: build the tool (zig build-exe tools/cut_release.zig) before the token step");
    // Another step takes the token.
    try variant("checkout with the token", "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          persist-credentials: false\n      - name: Install Zig 0.12.0 (sha256-pinned)\n        run: echo \"$(tools/install_zig.sh \"$RUNNER_TEMP/zig\")\" >> \"$GITHUB_PATH\"\n      # Built before any step holds the token, so no build runs beside it.\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Mint", "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          token: ${{ steps.app.outputs.token }}\n      - name: Install Zig 0.12.0 (sha256-pinned)\n        run: echo \"$(tools/install_zig.sh \"$RUNNER_TEMP/zig\")\" >> \"$GITHUB_PATH\"\n      # Built before any step holds the token, so no build runs beside it.\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Mint", "bump step 0 names the App token");
    // A step after the tool runs with the token still alive.
    const build_step = "      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n";
    const app_step = "      - name: Mint the installation token of the release bot, for komira-internal only\n        id: app\n" ++ app_use ++ "        with:\n          app-id: ${{ vars.RELEASE_BOT_APP_ID }}\n          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n          owner: komira-ai\n          repositories: komira-internal\n          permission-contents: write\n          permission-pull-requests: write\n";
    try variant("the token minted before the tool is built", build_step ++ app_step, app_step ++ build_step, "bump: build the tool (zig build-exe tools/cut_release.zig) before the token step");
    try variant("a step after the tool"," --workdir \"$RUNNER_TEMP/bump\"'\n", " --workdir \"$RUNNER_TEMP/bump\"'\n      - run: echo done\n", "the step that runs the tool must be the last");
}

// ---- tag: the tag is created with a token of the release bot App for this repository alone ----

const tag_perms = "    permissions:\n      contents: read\n    outputs:\n";

test "the real tag job holds contents: read and mints its own token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, release_path);
    const at = std.mem.indexOf(u8, text, "\n  tag:\n").?;
    const end = std.mem.indexOf(u8, text, "\n  publish:\n").?;
    const tag = text[at..end];
    try std.testing.expect(std.mem.indexOf(u8, tag, tag_perms) != null);
    try std.testing.expect(std.mem.indexOf(u8, tag, "repositories: mopm\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, tag, "GH_TOKEN: ${{ steps.tagapp.outputs.token }}") != null);
}

test "defect: tag holds a write scope, or the job token is not read-only" {
    try tagDefect("tag writes contents", tag_perms, "    permissions:\n      contents: write\n    outputs:\n", "tag: contents: write is not allowed here");
    try tagDefect("tag writes contents (exact)", tag_perms, "    permissions:\n      contents: write\n    outputs:\n", "tag: permissions must be exactly contents: read");
    try tagDefect("tag with no permissions", tag_perms, "    outputs:\n", "tag: permissions must be exactly contents: read");
    try tagDefect("tag also reads more", tag_perms, "    permissions:\n      contents: read\n      id-token: read\n    outputs:\n", "tag: permissions must be exactly contents: read");
    try tagDefect("tag with write-all", tag_perms, "    permissions: write-all\n    outputs:\n", "grants every scope");
}

test "defect: the token step of tag" {
    try tagDefect("tag token scoped to komira-internal", "          repositories: mopm\n", "          repositories: komira-internal\n", "tag: the token step must set repositories");
    try tagDefect("tag token widened to two repositories", "          repositories: mopm\n", "          repositories: mopm,komira-internal\n", "tag: the token step must set repositories");
    try tagDefect("tag token for every repository of the owner", "          repositories: mopm\n", "", "tag: the token step must set repositories");
    try tagDefect("tag token with a wider scope", "          permission-contents: write\n", "          permission-contents: admin\n", "tag: the token step must set permission-contents");
    try tagDefect("tag token with an extra scope", "          permission-contents: write\n", "          permission-contents: write\n          permission-pull-requests: write\n", "tag: the token step takes exactly the inputs");
    try tagDefect("tag token of another owner", "          owner: komira-ai\n", "          owner: someone\n", "tag: the token step must set owner");
    try tagDefect("tag token from another key", "          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}", "          private-key: ${{ secrets.OTHER_KEY }}", "tag: the token step must set private-key");
    try tagDefect("tag token from a literal app id", "          app-id: ${{ vars.RELEASE_BOT_APP_ID }}", "          app-id: 5395718", "tag: the token step must set app-id");
    try tagDefect("tag token action unpinned", "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510", "actions/create-github-app-token@v3", "tag must use actions/create-github-app-token@<full commit sha>");
    try tagDefect("tag token step without its id", "        id: tagapp\n", "", "tag: the token step must have id: tagapp");
    try tagDefect("tag token step removed", "      - name: Mint the installation token of the release bot, for this repository only, with contents write for the tag\n        id: tagapp\n" ++ app_use ++ "        with:\n          app-id: ${{ vars.RELEASE_BOT_APP_ID }}\n          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n          owner: komira-ai\n          repositories: mopm\n          permission-contents: write\n", "", "tag must mint the token with exactly one actions/create-github-app-token step, has 0");
}

test "defect: the step that runs the tag tool" {
    try tagDefect("tag with the job token", "          GH_TOKEN: ${{ steps.tagapp.outputs.token }}\n", "          GH_TOKEN: ${{ github.token }}\n", "tag: the step that runs the tool must set GH_TOKEN to");
    try tagDefect("tag with the token of bump", "          GH_TOKEN: ${{ steps.tagapp.outputs.token }}\n", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "tag: the step that runs the tool must set GH_TOKEN to");
    try tagDefect("tag with the token of bump (used outside its job)", "          GH_TOKEN: ${{ steps.tagapp.outputs.token }}\n", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "tag names the token of bump");
    try variant("bump with the token of tag", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "          GH_TOKEN: ${{ steps.tagapp.outputs.token }}\n", "bump names the token of tag");
    try tagDefect("tag token in argv", " --out \"$GITHUB_OUTPUT\"'", " --out \"$GITHUB_OUTPUT\" --token \"$GH_TOKEN\"'", "tag must run exactly");
    try tagDefect("the tool built after the tag token", "      # Built before any step holds the token, so no build runs beside it.\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n      - name: Mint", "      - name: Mint", "tag: build the tool (zig build-exe tools/cut_release.zig) before the token step");
    try tagDefect("a step after the tag tool", " --out \"$GITHUB_OUTPUT\"'\n", " --out \"$GITHUB_OUTPUT\"'\n      - run: echo done\n", "tag: the step that runs the tool must be the last");
}

test "defect: a token named outside its own step" {
    try variant("tag token in publish", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "          VERSION: ${{ needs.tag.outputs.version }}\n          T: ${{ steps.tagapp.outputs.token }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "publish names the release bot's App token");
    try variant("bot key in publish", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "          VERSION: ${{ needs.tag.outputs.version }}\n          K: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "publish names the release bot's App token");
    try variant("a token step in publish", "    permissions:\n      contents: write\n    steps:\n", "    permissions:\n      contents: write\n    steps:\n      - uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n        with:\n          app-id: ${{ vars.RELEASE_BOT_APP_ID }}\n          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n          repositories: mopm\n", "publish names the release bot's App token");
    try tagDefect("tag's checkout takes the bump token", "          persist-credentials: false\n", "          persist-credentials: false\n          token: ${{ steps.app.outputs.token }}\n", "tag names the token of bump");
    try variant("bump token scoped to mopm", "          repositories: komira-internal\n", "          repositories: mopm\n", "bump: the token step must set repositories");
    try variant("a second token step in bump", "      - name: Open the komira-internal pull request", "      - uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n      - name: Open the komira-internal pull request", "bump must mint the token with exactly one actions/create-github-app-token step, has 2");
}

// ---- publish creates the release of the existing tag: `gh release create --verify-tag` ----

const tool_path = "tools/cut_release.zig";

test "the real tool passes --verify-tag to gh release create" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = c.Out.init(a);
    try rl.publishToolProblems(a, try real(a, tool_path), &out);
    for (out.items) |l| std.debug.print("{s}\n", .{l});
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

fn toolDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, tool_path);
    const faulty = try std.mem.replaceOwned(u8, a, text, from, to);
    if (std.mem.eql(u8, faulty, text)) {
        std.debug.print("tool variant '{s}' does not apply\n", .{name});
        return error.TestUnexpectedResult;
    }
    var out = c.Out.init(a);
    try rl.publishToolProblems(a, faulty, &out);
    var found = false;
    for (out.items) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) found = true;
    }
    std.debug.print("{s} defect: {s} ({d} problem(s))\n", .{ if (found) "red " else "NOT RED", name, out.items.len });
    if (!found) return error.TestUnexpectedResult;
}

test "defect: gh release create without --verify-tag" {
    try toolDefect("no --verify-tag", "\"--verify-tag\", ", "", "must be given --verify-tag");
    try toolDefect("a second release create", "args.appendSlice(&.{ \"release\", \"upload\", tag })", "args.appendSlice(&.{ \"release\", \"create\", tag })", "more than one `gh release create` call");
    try toolDefect("no release create", "\"release\", \"create\"", "\"release\", \"edit\"", "no longer calls `gh release create`");
}

const tag_env_lines = "    # The release bot's key lives only in this environment, which is restricted to main (RELEASING.md).\n    environment: release\n";
const bump_env_lines = "    # Same environment as tag: the key is readable only here and in tag (RELEASING.md).\n    environment: release\n";

test "defect: the jobs that read the release bot's key declare environment release, and no other job declares one" {
    try variant("tag without the environment", tag_env_lines, "", "tag reads RELEASE_BOT_* so it must declare `environment: release`, got nil");
    try variant("bump without the environment", bump_env_lines, "", "bump reads RELEASE_BOT_* so it must declare `environment: release`, got nil");
    try variant("tag in the wrong environment", tag_env_lines, "    environment: relase\n", "tag reads RELEASE_BOT_* so it must declare `environment: release`, got \"relase\"");
    try variant("bump in prod", bump_env_lines, "    environment: prod\n", "bump reads RELEASE_BOT_* so it must declare `environment: release`, got \"prod\"");
    try variant("publish in the release environment", "  publish:\n    needs: [tag, verify]\n    " ++ push_main, "  publish:\n    needs: [tag, verify]\n    environment: release\n    " ++ push_main, "publish must not use an environment");
    try variant("verify in the release environment", "  verify:\n    needs: [plan, build, attest]\n", "  verify:\n    needs: [plan, build, attest]\n    environment: release\n", "verify must not use an environment");
}

// ---- the .deb wiring: a variant for each hop a .deb takes from the build to the release and the lint --------------

fn buildDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectIn(build_path, name, from, to, needle);
}


const provenance_tail = "            dist/mopm-*.tar.gz\n            dist/mopm_*.deb\n            dist/SHA256SUMS\n      - uses: actions/upload-artifact";

test "defect: the provenance subjects and the signed-assets upload leave out the .debs" {
    try variant("provenance without the .debs", provenance_tail, "            dist/mopm-*.tar.gz\n            dist/SHA256SUMS\n      - uses: actions/upload-artifact", "attest's build provenance subject-path lists");
    try variant("provenance with a misspelled .deb glob", provenance_tail, "            dist/mopm-*.tar.gz\n            dist/mopm-*.deb\n            dist/SHA256SUMS\n      - uses: actions/upload-artifact", "attest's build provenance subject-path lists");
    try variant("provenance without the sums", provenance_tail, "            dist/mopm-*.tar.gz\n            dist/mopm_*.deb\n      - uses: actions/upload-artifact", "attest's build provenance subject-path lists");
    try variant("signed-assets without the .debs", "            dist/mopm_*.deb\n            dist/SHA256SUMS\n            dist/*.sigstore.json", "            dist/SHA256SUMS\n            dist/*.sigstore.json", "attest's signed-assets artifact path lists");
}

test "defect: the package matrix is not exactly the three release targets" {
    const macos = "          - { target: macos-arm64, zig_target: aarch64-macos.11.7.1, os: macos-15, deb_arch: \"\" }\n";
    try buildDefect("an added macos-x86_64 leg", macos, macos ++ "          - { target: macos-x86_64, zig_target: x86_64-macos, os: macos-13, deb_arch: \"\" }\n", "the package matrix has 4 legs, expected exactly the 3 release targets");
    try buildDefect("an added leg of another kind", macos, macos ++ "          - { target: windows-x86_64, zig_target: x86_64-windows, os: windows-2022, deb_arch: \"\" }\n", "the package matrix has 4 legs");
    try buildDefect("the macos leg dropped", macos, "", "the package matrix has 2 legs");
    try buildDefect("the macos leg dropped (its absence is named)", macos, "", "the package matrix has no leg macos-arm64");
    try buildDefect("an exclude key", "      matrix:\n        include:", "      matrix:\n        exclude:\n          - { target: macos-arm64 }\n        include:", "the package matrix has the key exclude");
    try buildDefect("an include key that adds legs at run time", "      matrix:\n        include:", "      matrix:\n        extra: [1]\n        include:", "the package matrix has the key extra");
    try buildDefect("a leg on another runner", "os: macos-15,", "os: macos-14,", "the package leg macos-arm64 must run on macos-15");
    try buildDefect("a leg for another Zig target", "zig_target: x86_64-linux-musl,", "zig_target: x86_64-linux-gnu,", "the package leg linux-x86_64 must run on ubuntu-24.04 and build x86_64-linux-musl");
}

test "defect: the macOS leg is built for, or checked against, a different minimum than the pinned one" {
    try buildDefect("the Zig target pin raised", "zig_target: aarch64-macos.11.7.1,", "zig_target: aarch64-macos.14.0,", "the package leg macos-arm64 must run on macos-15 and build aarch64-macos.11.7.1");
    try buildDefect("the Zig target pin dropped", "zig_target: aarch64-macos.11.7.1,", "zig_target: aarch64-macos,", "the package leg macos-arm64 must run on macos-15 and build aarch64-macos.11.7.1");
    try buildDefect("the check's limit raised", "--max 11.7.1 \"$RUNNER_TEMP", "--max 14.0 \"$RUNNER_TEMP", "the macOS minos check must take --max 11.7.1");
    try buildDefect("the check dropped", "zig run tools/macho_minos.zig -- --max 11.7.1 \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\"\n", "true\n", "package has no step that runs tools/macho_minos.zig");
    try buildDefect("the check run on every leg", "        if: matrix.target == 'macos-arm64'\n", "", "the macOS minos check must run for the macos-arm64 leg only");
}

test "defect: the minos check reads another file than the tarball's binary, or ci.yml builds for another minimum" {
    try buildDefect("the release check reads the native build", "--max 11.7.1 \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\"", "--max 11.7.1 zig-out/bin/mopm", "the macOS minos check must take --max 11.7.1 and read");
    try defectIn(ci_path, "ci.yml builds for a higher target", "-Dtarget=aarch64-macos.11.7.1 ", "-Dtarget=aarch64-macos.14.0 ", "registry-build must build for -Dtarget=aarch64-macos.11.7.1");
    try defectIn(ci_path, "ci.yml builds with no version", "-Dtarget=aarch64-macos.11.7.1 ", "-Dtarget=aarch64-macos ", "registry-build must build for -Dtarget=aarch64-macos.11.7.1");
    try defectIn(ci_path, "ci.yml limit raised", "--max 11.7.1 zig-pinned/bin/mopm", "--max 14.0 zig-pinned/bin/mopm", "registry-build must check zig-pinned/bin/mopm");
    try defectIn(ci_path, "ci.yml checks the native build", "--max 11.7.1 zig-pinned/bin/mopm", "--max 11.7.1 zig-out/bin/mopm", "registry-build must check zig-pinned/bin/mopm");
    try defectIn(ci_path, "ci.yml check on every leg", "if: runner.os == 'macOS'\n        run: |\n          zig build -Doptimize", "run: |\n          zig build -Doptimize", "the macOS minos step must run on the macOS leg");
}

/// The macOS switch (MACOS_ON_FARM): the matrix expression of ci.yml's switched jobs, as the real file spells it.
const switched_os_line = "        os: " ++ rl.switched_os ++ "\n";
const unswitched_os_line = "        os: ${{ fromJSON((github.event_name == 'pull_request' || github.event_name == 'merge_group') && '[\"ubuntu-24.04\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]') }}\n";

test "defect: the macOS switch drops another leg than macos-15, or is missing from a job the farm covers" {
    try defectAfter(ci_path, "\n  test:\n", "switch on drops linux arm64 too", "'[\"ubuntu-24.04\",\"ubuntu-24.04-arm\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]'", "'[\"ubuntu-24.04\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]'", "test: matrix.os is");
    try defectAfter(ci_path, "\n  registry-build:\n", "switch on keeps macos-15", "'[\"ubuntu-24.04\",\"ubuntu-24.04-arm\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]'", "'[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]'", "registry-build: matrix.os is");
    try defectAfter(ci_path, "\n  test:\n", "switch inverted (macos-15 dropped while the switch is off)", "vars.MACOS_ON_FARM == 'true'", "vars.MACOS_ON_FARM != 'true'", "test: matrix.os is");
    try defectAfter(ci_path, "\n  registry-build:\n", "registry-build without the switch", switched_os_line, unswitched_os_line, "registry-build: matrix.os is");
    try defectAfter(ci_path, "\n  test:\n", "test without the switch: named once", switched_os_line, unswitched_os_line, "is named 1 times outside comments, expected 2");
    try defectAfter(ci_path, "\n  test:\n", "the test job is gone", "\n  test:\n", "\n  unit:\n", "there is no test job, whose macOS leg");
}

test "defect: the macOS switch reaches a beta-tier leg the farm does not run" {
    try defectIn(ci_path, "mojo-e2e switched too", "        os: [ubuntu-24.04, ubuntu-24.04-arm, macos-15]\n", "        os: ${{ fromJSON(vars.MACOS_ON_FARM == 'true' && '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]') }}\n", "is named 3 times outside comments, expected 2");
    try defectAfter(ci_path, "\n  installer:\n", "installer skipped by the switch", "    if: github.event_name != 'pull_request' && github.event_name != 'merge_group'\n", "    if: github.event_name != 'pull_request' && github.event_name != 'merge_group' && vars.MACOS_ON_FARM != 'true'\n", "is named 3 times outside comments, expected 2");
}

test "the macOS switch named in a comment of ci.yml is not counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, ci_path);
    const commented = try std.mem.concat(a, u8, &.{ "# " ++ rl.macos_switch ++ " " ++ rl.macos_switch ++ "\n", text });
    const got = try problemsOf(a, ci_path, commented);
    for (got) |l| std.debug.print("{s}\n", .{l});
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "a ci.yml or farm-macos.yml that is not readable as YAML is refused by the switch rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const broken = "jobs:\n\tx: 1\n";
    var ci = c.Out.init(a);
    try rl.ciSwitchProblems(a, broken, &ci);
    try std.testing.expectEqual(@as(usize, 1), ci.items.len);
    try std.testing.expect(std.mem.indexOf(u8, ci.items[0], "release-lint: ci.yml: not readable as YAML: ") != null);
    var farm = c.Out.init(a);
    try rl.farmMacosSwitchProblems(a, broken, &farm);
    try std.testing.expectEqual(@as(usize, 1), farm.items.len);
    try std.testing.expect(std.mem.indexOf(u8, farm.items[0], "release-lint: farm-macos.yml: not readable as YAML: ") != null);
}

fn farmDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectIn(farm_macos_path, name, from, to, needle);
}

const farm_refuse_step = "      - name: the macOS checks are on the farm, but the macOS workers are not configured\n";

test "defect: farm-macos.yml skips green while the switch has dropped ci.yml's macOS legs" {
    try farmDefect("the notice step not guarded by the switch", "if: " ++ rl.farm_skip_if, "if: ${{ vars.FARM_ADDRESS == '' || vars.FARM_DARWIN_ARM64_PROPERTIES == '' || vars.FARM_DARWIN_MACOS_HOSTS == '' }}", "the step that skips with a notice has if:");
    try farmDefect("the refusal on the switch off", "if: " ++ rl.farm_refuse_if, "if: " ++ rl.farm_skip_if, "the step that refuses has if:");
    try farmDefect("the refusal does not fail", "Set them, or unset MACOS_ON_FARM.\"\n          exit 1\n", "Set them, or unset MACOS_ON_FARM.\"\n", "the step that refuses must end with exit 1");
    try farmDefect("the refusal may fail and continue", farm_refuse_step, farm_refuse_step ++ "        continue-on-error: true\n", "the step that refuses must not set continue-on-error");
    try farmDefect("no refusal step", "::error title=farm-macos::", "::warning title=farm-macos::", "macos has no step that fails, with an ::error");
    try farmDefect("no notice step", "::notice title=farm-macos::", "farm-macos: ", "macos has no step that says, with a ::notice");
}

test "defect: farm-macos.yml builds only when the switch is on, or has no build or no macos job" {
    try farmDefect("build gated on the switch", "if: " ++ rl.farm_build_if ++ "\n        run: |\n          set -o pipefail", "if: ${{ vars.MACOS_ON_FARM == 'true' && vars.FARM_ADDRESS != '' && vars.FARM_DARWIN_ARM64_PROPERTIES != '' && vars.FARM_DARWIN_MACOS_HOSTS != '' }}\n        run: |\n          set -o pipefail", "the buck2 build step has if:");
    try farmDefect("no buck2 build", "./buck2 build \"@$RUNNER_TEMP/targets\"", "./buck2 targets \"@$RUNNER_TEMP/targets\"", "macos has no buck2 build step");
    try farmDefect("the job renamed", "\n  macos:\n", "\n  mac:\n", "there is no macos job");
}

test "defect: the matrix gives a leg the wrong Debian architecture" {
    try buildDefect("amd64 leg without deb_arch", "deb_arch: amd64 }", "deb_arch: \"\" }", "the package leg linux-x86_64 has deb_arch");
    try buildDefect("aarch64 leg with the amd64 architecture", "deb_arch: arm64 }", "deb_arch: amd64 }", "the package leg linux-aarch64 has deb_arch");
    try buildDefect("a macos leg that gets a .deb", "os: macos-15, deb_arch: \"\" }", "os: macos-15, deb_arch: amd64 }", "the package leg macos-arm64 has deb_arch");
}

test "defect: the .deb is not made from the binary of the tarball, for the architecture, at the path the upload takes" {
    try buildDefect("--binary is not the tarball's binary", "--binary \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\"", "--binary \"$RUNNER_TEMP/out/mopm\"", "deb-package must take --binary");
    try buildDefect("the unpacked tarball is another leg's", "mopm-$VERSION-$TARGET.tar.gz\" -C", "mopm-$VERSION-linux-x86_64.tar.gz\" -C", "must first unpack mopm from this leg's tarball");
    try buildDefect("--arch is fixed", "--arch \"$DEB_ARCH\"", "--arch amd64", "deb-package must take --arch");
    try buildDefect("--packaging is another directory", "--packaging packaging/deb", "--packaging packaging", "deb-package must take --packaging packaging/deb");
    try buildDefect("--out is outside the upload", "/out/mopm_${VERSION}_${DEB_ARCH}.deb\"", "/mopm_${VERSION}_${DEB_ARCH}.deb\"", "deb-package must write --out");
    try buildDefect("DEB_ARCH is fixed", "DEB_ARCH: ${{ matrix.deb_arch }}", "DEB_ARCH: amd64", "the .deb step must set DEB_ARCH");
    try buildDefect("the .deb step runs for every leg", "      - name: Package the binary of the tarball as mopm_<version>_<arch>.deb\n        if: matrix.deb_arch != ''\n", "      - name: Package the binary of the tarball as mopm_<version>_<arch>.deb\n", "the .deb step must run only for the legs that have a deb_arch");
    try buildDefect("the channels build runs for every leg", "      - name: Build the channels tool (tools/channels)\n        if: matrix.deb_arch != ''\n", "      - name: Build the channels tool (tools/channels)\n", "the channels build step must run only for the legs that have a deb_arch");
}

test "defect: the build's upload leaves out the .debs" {
    try buildDefect("upload without *.deb", "            ${{ runner.temp }}/out/*.deb\n", "", "the artifact upload path lists");
    try buildDefect("upload that tolerates no files", "if-no-files-found: error", "if-no-files-found: ignore", "the artifact upload must set if-no-files-found: error");
}

test "defect: lintian does not gate on errors, or does not lint the build's .debs" {
    const lint_cmd = "lintian --version && lintian --fail-on error --tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb";
    try buildDefect("lintian without --fail-on error", lint_cmd, "lintian --version && lintian --tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb", "package must run `lintian --fail-on error`");
    try buildDefect("lintian that may not fail", "--tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb", "--tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb || true", "lintian must not be allowed to fail");
    try buildDefect("lintian that lints another directory", "--tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb", "--tag-display-limit 0 dist/*.deb", "lintian must lint \"$RUNNER_TEMP\"/out/*.deb");
    try buildDefect("lintian step that may fail", "      - name: lintian, every tag printed, an error fails\n        if: matrix.deb_arch != ''\n", "      - name: lintian, every tag printed, an error fails\n        continue-on-error: true\n        if: matrix.deb_arch != ''\n", "lintian must not be allowed to fail");
    try buildDefect("lintian for every leg (the macos one has no .deb)", "      - name: lintian, every tag printed, an error fails\n        if: matrix.deb_arch != ''\n", "      - name: lintian, every tag printed, an error fails\n", "the lintian step must run only for the legs that have a deb_arch");
    try buildDefect("lintian never installed", "sudo apt-get update -qq && sudo apt-get install -y -qq lintian", "sudo apt-get update -qq", "package must install lintian");
    try buildDefect("lintian install without the legs' condition", "      - name: Install lintian\n        if: matrix.deb_arch != ''\n", "      - name: Install lintian\n", "the lintian install must run only for the legs that have a deb_arch");
}

test "defect: lintian runs before the .deb exists or after the upload" {
    // Lintian moved ahead of the step that makes the .deb: it would lint nothing.
    const make = "      - name: Package the binary of the tarball as mopm_<version>_<arch>.deb\n";
    const lint_step = "      - name: lintian, every tag printed, an error fails\n        if: matrix.deb_arch != ''\n        run: lintian --version && lintian --fail-on error --tag-display-limit 0 \"$RUNNER_TEMP\"/out/*.deb\n";
    try buildDefect("lintian before the .deb is made", make, lint_step ++ make, "lintian must run after the step that makes the .deb");
    // Lintian moved after the upload: an error no longer stops the leg before the .deb is carried on.
    const upload = "      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2\n        with:\n          name: release-${{ matrix.target }}\n          path: |\n            ${{ runner.temp }}/out/*.tar.gz\n            ${{ runner.temp }}/out/*.deb\n          if-no-files-found: error\n          retention-days: 7\n          overwrite: true\n";
    try buildDefect("lintian after the upload", lint_step ++ upload, upload ++ lint_step, "lintian must run before the artifact upload");
}

// ---- tap: the Homebrew formula is rendered from the verified SHA256SUMS and its pull request opened with the third App token ----

/// A variant inside the `tap` job (the first occurrence after its header).
fn tapDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, "\n  tap:\n", name, from, to, needle);
}

const tap_head = "  tap:\n    needs: [tag, publish, verify]\n    ";
const tap_perms = "    permissions:\n      contents: read\n    steps:\n";
const tap_env_lines = "    # Same environment as tag and bump: the key is readable only there (RELEASING.md).\n    environment: release\n";
const tap_app_step = "      - name: Mint the installation token of the release bot, for homebrew-tap only\n        id: tapapp\n" ++ app_use ++ "        with:\n          app-id: ${{ vars.RELEASE_BOT_APP_ID }}\n          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n          owner: komira-ai\n          repositories: homebrew-tap\n          permission-contents: write\n          permission-pull-requests: write\n";
const tap_render_step = "      - name: Render Formula/mopm.rb from the verified SHA256SUMS, with the flags the tap's guard expects\n        env:\n          VERSION: ${{ needs.tag.outputs.version }}\n        run: '" ++ rl.render_run ++ "'\n";
const tap_build_renderer = "      - name: Build the formula renderer\n        run: zig build-exe tools/channels/main.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/channels\"\n";
const tap_build_cut = "      # Built before any step holds the token, so no build runs beside it.\n      - name: Build the release tool\n        run: zig build-exe tools/cut_release.zig -O ReleaseSafe -femit-bin=\"$RUNNER_TEMP/cut_release\"\n";

test "the real tap job holds contents: read, renders with render_run and runs tap_run last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, release_path);
    const at = std.mem.indexOf(u8, text, "\n  tap:\n").?;
    const end = std.mem.indexOf(u8, text, "\n  bump:\n").?;
    const tap = text[at..end];
    try std.testing.expect(std.mem.indexOf(u8, tap, tap_perms) != null);
    try std.testing.expect(std.mem.indexOf(u8, tap, tap_render_step) != null);
    try std.testing.expect(std.mem.indexOf(u8, tap, tap_app_step) != null);
    try std.testing.expect(std.mem.indexOf(u8, tap, "run: '" ++ rl.tap_run ++ "'\n") != null);
}

test "defect: tap does not need publish, verify or tag, or runs on a manual run" {
    try variant("tap without publish", tap_head ++ push_main, "  tap:\n    needs: [tag, verify]\n    " ++ push_main, "tap must need publish");
    try variant("tap without verify", tap_head ++ push_main, "  tap:\n    needs: [tag, publish]\n    " ++ push_main, "tap must need verify");
    try variant("tap without tag (the version comes from its output)", tap_head ++ push_main, "  tap:\n    needs: [publish, verify]\n    " ++ push_main, "tap must need tag");
    try variant("tap with no if", tap_head ++ push_main ++ "\n", "  tap:\n    needs: [tag, publish, verify]\n", "tap must run only under if");
    try variant("tap on any branch", tap_head ++ push_main, tap_head ++ "if: ${{ github.event_name == 'push' }}", "tap must run only under if");
    try variant("tap on a manual run", tap_head ++ push_main, tap_head ++ "if: ${{ always() }}", "tap must run only under if");
    try variant("tap that may fail quietly", tap_head ++ push_main ++ "\n", tap_head ++ push_main ++ "\n    continue-on-error: true\n", "tap must not set continue-on-error");
}

test "defect: tap holds a write scope here, or more than contents" {
    try tapDefect("tap writes contents", tap_perms, "    permissions:\n      contents: write\n    steps:\n", "tap: contents: write is not allowed here");
    try tapDefect("tap writes pull requests", tap_perms, "    permissions:\n      contents: read\n      pull-requests: write\n    steps:\n", "tap: pull-requests: write is not allowed here");
    try tapDefect("tap reads more than contents", tap_perms, "    permissions:\n      contents: read\n      id-token: read\n    steps:\n", "tap: permissions must be exactly contents: read");
    try tapDefect("tap with no permissions", tap_perms, "    steps:\n", "tap: permissions must be exactly contents: read");
    try tapDefect("tap with write-all", tap_perms, "    permissions: write-all\n    steps:\n", "grants every scope");
}

test "defect: nothing may need tap, and no other job names its token or the key" {
    try variant("publish needs tap", "  publish:\n    needs: [tag, verify]", "  publish:\n    needs: [tag, verify, tap]", "publish must not need tap");
    try variant("bump needs tap", bump_head ++ push_main, "  bump:\n    needs: [tag, publish, tap]\n    " ++ push_main, "bump must not need tap");
    try variant("publish takes the token of tap", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "          VERSION: ${{ needs.tag.outputs.version }}\n          T: ${{ steps.tapapp.outputs.token }}\n        run: '\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" publish", "publish names the release bot's App token");
    try variant("bump with the token of tap", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n", "bump names the token of tap");
    try tapDefect("tap with the token of bump", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n", "          GH_TOKEN: ${{ steps.app.outputs.token }}\n", "tap names the token of bump");
    try tapDefect("tap with the token of tag", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n", "          GH_TOKEN: ${{ steps.tagapp.outputs.token }}\n", "tap names the token of tag");
    try tagDefect("tag's checkout takes the tap token", "          persist-credentials: false\n", "          persist-credentials: false\n          token: ${{ steps.tapapp.outputs.token }}\n", "tag names the token of tap");
}

test "defect: the key is named exactly three times" {
    try tapDefect("a fourth reference to the key in the render step", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/channels\"", "          VERSION: ${{ needs.tag.outputs.version }}\n          K: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n        run: '\"$RUNNER_TEMP/channels\"", "RELEASE_BOT_PRIVATE_KEY is named 4 times, expected exactly 3");
    try tapDefect("the tap token step without the key", "          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}\n", "", "RELEASE_BOT_PRIVATE_KEY is named 2 times, expected exactly 3");
    try tapDefect("the tap token step with another key", "          private-key: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}", "          private-key: ${{ secrets.OTHER_KEY }}", "tap: the token step must set private-key");
}

test "defect: the App token step of tap" {
    try tapDefect("tap action unpinned", "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510", "actions/create-github-app-token@v3", "tap must use actions/create-github-app-token@<full commit sha>");
    try tapDefect("tap action with a short sha", "actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510", "actions/create-github-app-token@64ab729", "tap must use actions/create-github-app-token@<full commit sha>");
    try tapDefect("tap another action mints the token", app_use, "        uses: someone/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n", "tap must use actions/create-github-app-token@");
    try tapDefect("tap token step removed", tap_app_step, "", "tap must mint the token with exactly one actions/create-github-app-token step, has 0");
    try tapDefect("a second token step in tap", "      - name: Open the homebrew-tap pull request", "      - uses: actions/create-github-app-token@64ab729a6294000f5aa4a4bc0b73d1f32bc45510\n      - name: Open the homebrew-tap pull request", "tap must mint the token with exactly one actions/create-github-app-token step, has 2");
    try tapDefect("tap app id from a literal", "          app-id: ${{ vars.RELEASE_BOT_APP_ID }}", "          app-id: 5395718", "tap: the token step must set app-id");
    try tapDefect("tap token of another owner", "          owner: komira-ai\n", "          owner: someone\n", "tap: the token step must set owner");
    try tapDefect("tap token for every repository of the owner", "          repositories: homebrew-tap\n", "", "tap: the token step must set repositories");
    try tapDefect("tap token for two repositories", "          repositories: homebrew-tap\n", "          repositories: homebrew-tap,mopm\n", "tap: the token step must set repositories");
    try tapDefect("tap token scoped to mopm", "          repositories: homebrew-tap\n", "          repositories: mopm\n", "tap: the token step must set repositories");
    try tapDefect("tap token scoped to komira-internal", "          repositories: homebrew-tap\n", "          repositories: komira-internal\n", "tap: the token step must set repositories");
    try tapDefect("tap token with an extra scope", "          permission-pull-requests: write\n", "          permission-pull-requests: write\n          permission-workflows: write\n", "tap: the token step takes exactly the inputs");
    try tapDefect("tap token without the pull-requests scope", "          permission-pull-requests: write\n", "", "tap: the token step must set permission-pull-requests");
    try tapDefect("tap token without the contents scope", "          permission-contents: write\n", "", "tap: the token step must set permission-contents");
    try tapDefect("tap token with a wider scope", "          permission-contents: write\n", "          permission-contents: admin\n", "tap: the token step must set permission-contents");
    try tapDefect("tap token step without its id", "        id: tapapp\n", "", "tap: the token step must have id: tapapp");
}

test "defect: the step that runs the tap tool" {
    try tapDefect("the token in argv", " --workdir \"$RUNNER_TEMP/tap-clone\"'", " --workdir \"$RUNNER_TEMP/tap-clone\" --token \"$GH_TOKEN\"'", "tap must run exactly");
    try tapDefect("another tap repository", " --tap-repo komira-ai/homebrew-tap", " --tap-repo komira-ai/mopm", "tap must run exactly");
    try tapDefect("another formula", " --formula mopm ", " --formula buildrules ", "tap must run exactly");
    try tapDefect("another formula file", " --formula-file \"$RUNNER_TEMP/tap/mopm.rb\"", " --formula-file \"$RUNNER_TEMP/other.rb\"", "tap must run exactly");
    try tapDefect("another version", " tap --version \"$VERSION\"", " tap --version 0.0.0", "tap must run exactly");
    try tapDefect("version from the plan", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n          VERSION: ${{ needs.tag.outputs.version }}", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n          VERSION: ${{ needs.plan.outputs.version }}", "tap: the step that runs the tool must set VERSION");
    try tapDefect("the default token", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n", "          GH_TOKEN: ${{ github.token }}\n", "tap: the step that runs the tool must set GH_TOKEN to");
    try tapDefect("no token", "          GH_TOKEN: ${{ steps.tapapp.outputs.token }}\n          VERSION: ${{ needs.tag.outputs.version }}", "          VERSION: ${{ needs.tag.outputs.version }}", "tap: the step that runs the tool must set GH_TOKEN to");
    try tapDefect("the tool does not run", " tap --version", " tap-nothing --version", "tap must run the tool step containing ` tap --version`");
}

test "defect: where the token lives in tap" {
    try tapDefect("the tool built after the token", tap_build_cut ++ tap_build_renderer ++ tap_render_step ++ tap_app_step, tap_build_renderer ++ tap_render_step ++ tap_app_step ++ tap_build_cut, "tap: build the tool (zig build-exe tools/cut_release.zig) before the token step");
    try tapDefect("the token minted before the formula is rendered", tap_render_step ++ tap_app_step, tap_app_step ++ tap_render_step, "tap: render the formula before the token step");
    try tapDefect("checkout with the token", "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          persist-credentials: false\n", "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          token: ${{ steps.tapapp.outputs.token }}\n", "tap step 0 names the App token");
    try tapDefect("a step after the tool", " --workdir \"$RUNNER_TEMP/tap-clone\"'\n", " --workdir \"$RUNNER_TEMP/tap-clone\"'\n      - run: echo done\n", "tap: the step that runs the tool must be the last");
}

test "defect: tap renders the formula with other flags than the tap's guard expects, or from other sums" {
    try tapDefect("no --repo (no release url)", " --repo \"$GITHUB_REPOSITORY\" --no-explicit-version --out", " --no-explicit-version --out", "tap must render the formula with exactly");
    try tapDefect("another url base", " --repo \"$GITHUB_REPOSITORY\" --no-explicit-version --out", " --url-base https://example.com/dl --no-explicit-version --out", "tap must render the formula with exactly");
    try tapDefect("the version line is rendered again", " --no-explicit-version --out", " --out", "tap must render the formula with exactly");
    try tapDefect("another name", " --name mopm --version", " --name mopm-edge --version", "tap must render the formula with exactly");
    try tapDefect("another version", " --version \"$VERSION\" --desc", " --version 0.0.0 --desc", "tap must render the formula with exactly");
    try tapDefect("sums that were not downloaded from the verified artifact", " --sums dist/SHA256SUMS", " --sums SHA256SUMS", "tap must render the formula with exactly");
    try tapDefect("render step without the version of the tag", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/channels\"", "          VERSION: ${{ needs.plan.outputs.version }}\n        run: '\"$RUNNER_TEMP/channels\"", "tap: the render step must set VERSION");
    try tapDefect("no render step", tap_render_step, "", "tap must render the formula with `channels formula --sums`");
    try tapDefect("the renderer is not built", tap_build_renderer, "", "tap: build the renderer (zig build-exe tools/channels/main.zig) before the step that renders");
    try tapDefect("tap downloads the signed files, not the verified ones", "          name: verified-assets\n", "          name: signed-assets\n", "tap must download exactly the artifact verified-assets");
    try tapDefect("tap downloads nothing", "      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2\n        with:\n          name: verified-assets\n          path: dist\n", "", "tap must download exactly the artifact verified-assets");
}

test "defect: the environment of tap" {
    try tapDefect("tap without the environment", tap_env_lines, "", "tap reads RELEASE_BOT_* so it must declare `environment: release`, got nil");
    try tapDefect("tap in the wrong environment", tap_env_lines, "    environment: relase\n", "tap reads RELEASE_BOT_* so it must declare `environment: release`, got \"relase\"");
    try tapDefect("tap in prod", tap_env_lines, "    environment: prod\n", "tap reads RELEASE_BOT_* so it must declare `environment: release`, got \"prod\"");
}

// ---- the apt jobs: read (the role), index (the signing key), write (the role), three attempts; a variant for each rule ----

const gate_if = "        if: steps.gate.outputs.enabled == 'true'\n";
const read_head = "  apt-deploy-read:\n";
const index_head = "  apt-index:\n";
const write_head = "  apt-deploy-write:\n";

fn aptDefect(anchor: []const u8, name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, anchor, name, from, to, needle);
}

test "defect: the apt jobs' environments" {
    try aptDefect(read_head, "the read without its environment", "    environment: apt-publish\n", "", "apt-deploy-read holds the publish role so it must declare `environment: apt-publish`");
    try aptDefect(write_head, "the write in the signing environment", "    environment: apt-publish\n", "    environment: apt-signing\n", "apt-deploy-write holds the publish role so it must declare `environment: apt-publish`");
    try aptDefect(index_head, "the index without its environment", "    environment: apt-signing\n", "", "apt-index holds the signing key so it must declare `environment: apt-signing`");
    try aptDefect(index_head, "the index in the publish environment", "    environment: apt-signing\n", "    environment: apt-publish\n", "apt-index holds the signing key so it must declare `environment: apt-signing`");
    try aptDefect("  apt-deploy-read-3:\n", "the third read in the release environment", "    environment: apt-publish\n", "    environment: release\n", "apt-deploy-read-3 holds the publish role so it must declare `environment: apt-publish`");
    try aptDefect("\n  plan:\n", "plan in an environment", "    timeout-minutes: 10\n", "    timeout-minutes: 10\n    environment: apt-publish\n", "plan must not use an environment");
}

test "defect: id-token only in the OIDC jobs and attest" {
    try aptDefect(index_head, "the index with id-token", "    permissions:\n      contents: read\n    outputs:\n", "    permissions:\n      contents: read\n      id-token: write\n    outputs:\n", "apt-index: permissions must be exactly contents: read");
    try aptDefect(write_head, "the write without id-token", "      contents: read\n      id-token: write\n", "      contents: read\n", "apt-deploy-write: permissions must be exactly contents: read and id-token: write");
    try aptDefect(read_head, "the read with contents write", "      contents: read\n      id-token: write\n", "      contents: write\n      id-token: write\n", "apt-deploy-read: contents: write is not allowed here");
    try aptDefect("\n  verify:\n", "verify with id-token", "      contents: read\n      attestations: read\n", "      contents: read\n      attestations: read\n      id-token: write\n", "verify: id-token: write is not allowed here");
    try aptDefect("\n  tag:\n", "tag with id-token", "    permissions:\n      contents: read\n", "    permissions:\n      contents: read\n      id-token: write\n", "tag: id-token: write is not allowed here");
    try aptDefect(write_head, "the write with attestations", "      contents: read\n      id-token: write\n", "      contents: read\n      id-token: write\n      attestations: write\n", "apt-deploy-write: attestations: write is not allowed here");
}

test "defect: no job holds both the signing key and the role" {
    const sign_env = "          APT_GPG_PASSPHRASE: ${{ secrets.APT_GPG_PASSPHRASE }}\n";
    try aptDefect(index_head, "the index job takes the role", sign_env, sign_env ++ "          APT_PUBLISH_ROLE_ARN: ${{ vars.APT_PUBLISH_ROLE_ARN }}\n", "apt-index holds both the signing key");
    try aptDefect(index_head, "the index job assumes the role", "      - name: Sign Release", "      - name: Assume\n        run: '\"$RUNNER_TEMP/apt_publish\" assume --env-file \"$GITHUB_ENV\"'\n      - name: Sign Release", "apt-index holds both the signing key");
    try aptDefect(write_head, "the write job takes the key", "          APT_BUCKET: ${{ vars.APT_BUCKET }}\n          APT_DISTRIBUTION_ID", "          APT_GPG_PRIVATE_KEY: ${{ secrets.APT_GPG_PRIVATE_KEY }}\n          APT_BUCKET: ${{ vars.APT_BUCKET }}\n          APT_DISTRIBUTION_ID", "apt-deploy-write holds both the signing key");
    try aptDefect(read_head, "the read job takes the key", "          APT_BUCKET: ${{ vars.APT_BUCKET }}\n        run: '\"$RUNNER_TEMP/apt_publish\" read", "          APT_BUCKET: ${{ vars.APT_BUCKET }}\n          APT_GPG_PASSPHRASE: ${{ secrets.APT_GPG_PASSPHRASE }}\n        run: '\"$RUNNER_TEMP/apt_publish\" read", "apt-deploy-read holds both the signing key");
    try aptDefect("\n  plan:\n", "plan names the key", "          GH_TOKEN: ${{ github.token }}\n", "          GH_TOKEN: ${{ github.token }}\n          K: ${{ secrets.APT_GPG_PRIVATE_KEY }}\n", "plan names the signing key (APT_GPG_*); only the apt-index jobs may");
    try aptDefect("\n  verify:\n", "verify names the role", "          VERSION: ${{ needs.plan.outputs.version }}\n", "          VERSION: ${{ needs.plan.outputs.version }}\n          R: ${{ vars.APT_PUBLISH_ROLE_ARN }}\n", "verify names the publish role");
    try aptDefect("\n  attest:\n", "attest (which holds id-token) names the key", "      - uses: sigstore/cosign-installer", "      - env:\n          K: ${{ secrets.APT_GPG_PRIVATE_KEY }}\n        run: 'true'\n      - uses: sigstore/cosign-installer", "attest holds both the signing key");
    try variant("the workflow's env holds the key", "permissions:\n  contents: read\n\n# One release run", "permissions:\n  contents: read\nenv:\n  K: ${{ secrets.APT_GPG_PRIVATE_KEY }}\n\n# One release run", "env names the apt signing key or the publish role");
    try variant("the workflow's env holds the role", "permissions:\n  contents: read\n\n# One release run", "permissions:\n  contents: read\nenv:\n  R: ${{ vars.APT_PUBLISH_ROLE_ARN }}\n\n# One release run", "env names the apt signing key or the publish role");
}

test "defect: the fail-safe gate (without the owner's settings an apt job does nothing and ends green)" {
    const assume = "      - name: Assume the publish role through OIDC\n" ++ gate_if;
    try aptDefect(read_head, "the assume step without the gate", assume, "      - name: Assume the publish role through OIDC\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(read_head, "the read step without the gate", "        " ++ "if: steps.gate.outputs.enabled == 'true'\n        env:\n          APT_BUCKET", "        env:\n          APT_BUCKET", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(read_head, "the upload without the gate", "      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2\n" ++ gate_if, "      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(index_head, "the signing step without the gate", "        id: sign\n" ++ gate_if, "        id: sign\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(index_head, "the merge without the gate", "      - name: Merge the .debs into the index that was read (the index of every product is kept)\n" ++ gate_if, "      - name: Merge the .debs into the index that was read (the index of every product is kept)\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(write_head, "the write step without the gate", "        id: write\n" ++ gate_if, "        id: write\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(write_head, "the write's assume step without the gate", assume, "      - name: Assume the publish role through OIDC\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect("  apt-deploy-write-3:\n", "the last write step with another condition", "        id: write\n" ++ gate_if, "        id: write\n        if: always()\n", "after the gate must carry `if: steps.gate.outputs.enabled == 'true'`");
    try aptDefect(read_head, "no gate step", "        id: gate\n", "        id: gate2\n", "apt-deploy-read: has no step with id `gate`");
    try aptDefect(index_head, "a gate that does not run the tool's gate", "gate --label \"apt index\"", "version --label \"apt index\"", "apt-index: the step `gate` must run `apt_publish gate`");
    try aptDefect(read_head, "a gate that skips a variable", "--env APT_DISTRIBUTION_ID --env APT_HOSTNAME'", "--env APT_DISTRIBUTION_ID'", "apt-deploy-read: the gate must check --env APT_HOSTNAME");
    try aptDefect(read_head, "a gate that skips the role", "--env APT_PUBLISH_ROLE_ARN --env APT_BUCKET", "--env APT_BUCKET", "apt-deploy-read: the gate must check --env APT_PUBLISH_ROLE_ARN");
    try aptDefect(index_head, "a gate that skips the key", " --true HAVE_KEY", "", "apt-index: the gate must check --true HAVE_KEY");
    try aptDefect(index_head, "a gate that skips the read", "--true READ_ENABLED --true HAVE_KEY", "--true HAVE_KEY", "apt-index: the gate must check --true READ_ENABLED");
    try aptDefect(write_head, "a write gate that skips the signing", " --true INDEX_SIGNED", "", "apt-deploy-write: the gate must check --true INDEX_SIGNED");
    try aptDefect(write_head, "a write gate that ignores the read", "READ_ENABLED: ${{ needs.apt-deploy-read.outputs.enabled }}", "READ_ENABLED: ${{ needs.apt-index.outputs.enabled }}", "apt-deploy-write: the gate must be given READ_ENABLED");
    try aptDefect(write_head, "a write gate that ignores the signing", "INDEX_SIGNED: ${{ needs.apt-index.outputs.signed }}", "INDEX_SIGNED: ${{ needs.apt-deploy-read.outputs.signed }}", "apt-deploy-write: the gate must be given READ_ENABLED");
    try aptDefect(index_head, "a gate that reads the key itself", "HAVE_KEY: ${{ secrets.APT_GPG_PRIVATE_KEY != '' }}", "HAVE_KEY: ${{ secrets.APT_GPG_PRIVATE_KEY }}", "apt-index: the gate must be given HAVE_KEY");
    // A step before the gate that already reads a setting or reaches the cloud.
    try aptDefect(read_head, "an early assume", "      - name: Build the apt publish tool\n", "      - name: Early\n        run: '\"$RUNNER_TEMP/apt_publish\" assume --env-file \"$GITHUB_ENV\"'\n      - name: Build the apt publish tool\n", "runs before the gate but reads a setting, a secret or the cloud");
    try aptDefect(index_head, "an early secret", "      - name: Build the apt publish tool\n", "      - name: Early\n        env:\n          K: ${{ secrets.APT_GPG_PASSPHRASE }}\n        run: 'true'\n      - name: Build the apt publish tool\n", "runs before the gate but reads a setting, a secret or the cloud");
    try aptDefect(write_head, "an early variable", "      - name: Build the apt publish tool\n", "      - name: Early\n        env:\n          B: ${{ vars.APT_BUCKET }}\n        run: 'true'\n      - name: Build the apt publish tool\n", "runs before the gate but reads a setting, a secret or the cloud");
    // The assume comes after the gate and before the read or write that needs it.
    try aptDefect(write_head, "a write that never assumes the role", "      - name: Assume the publish role through OIDC\n" ++ gate_if ++ "        env:\n          APT_PUBLISH_ROLE_ARN: ${{ vars.APT_PUBLISH_ROLE_ARN }}\n        run: '\"$RUNNER_TEMP/apt_publish\" assume --env-file \"$GITHUB_ENV\"'\n", "", "apt-deploy-write: must assume the publish role");
}

test "defect: the order and the retries of the apt jobs" {
    try aptDefect(read_head, "the read runs on a manual run", "    needs: [publish]\n    if: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}\n", "    needs: [publish]\n", "apt-deploy-read must run only under if");
    try aptDefect(read_head, "the read without publish", "    needs: [publish]\n", "    needs: [verify]\n", "apt-deploy-read must need publish");
    try aptDefect("  apt-deploy-read-2:\n", "a retry that always runs", "    if: ${{ needs.apt-deploy-write.outputs.conflict == 'true' }}\n", "    if: ${{ always() }}\n", "apt-deploy-read-2 must run only under if");
    try aptDefect("  apt-deploy-read-3:\n", "a retry that starts on the wrong attempt", "    if: ${{ needs.apt-deploy-write-2.outputs.conflict == 'true' }}\n", "    if: ${{ needs.apt-deploy-write.outputs.conflict == 'true' }}\n", "apt-deploy-read-3 must run only under if");
    try aptDefect("  apt-deploy-read-2:\n", "a retry that does not wait for the write", "    needs: [apt-deploy-write]\n", "    needs: [publish]\n", "apt-deploy-read-2 must need apt-deploy-write");
    try aptDefect(write_head, "a write that does not wait for the index", "    needs: [apt-deploy-read, apt-index]\n", "    needs: [apt-deploy-read]\n", "apt-deploy-write must need apt-index");
    try aptDefect(index_head, "an index that does not wait for the read", "    needs: [apt-deploy-read]\n", "    needs: [publish]\n", "apt-index must need apt-deploy-read");
    try aptDefect("\n  bump:\n", "bump waits for an apt job", "    needs: [tag, publish]\n", "    needs: [tag, publish, apt-deploy-write]\n", "bump must not need apt-deploy-write");
    try aptDefect("\n  publish:\n", "publish waits for an apt job", "    needs: [tag, verify]\n", "    needs: [tag, verify, apt-index]\n", "publish must not need apt-index");
    try aptDefect(index_head, "an apt job that may fail quietly", "    environment: apt-signing\n", "    environment: apt-signing\n    continue-on-error: true\n", "apt-index must not set continue-on-error");
    try aptDefect(write_head, "an apt job with an if of its own", "    environment: apt-publish\n", "    environment: apt-publish\n    if: ${{ always() }}\n", "apt-deploy-write must not have an if:");
    try aptDefect("  apt-deploy-write-3:\n", "the last write without --last", " --out \"$GITHUB_OUTPUT\" --last'", " --out \"$GITHUB_OUTPUT\"'", "`--last` belongs to the write of the last attempt only");
    try aptDefect(write_head, "the first write with --last", " --out \"$GITHUB_OUTPUT\"'", " --out \"$GITHUB_OUTPUT\" --last'", "`--last` belongs to the write of the last attempt only");
}

test "defect: what the apt jobs pass on" {
    try aptDefect("  apt-deploy-read-2:\n", "a read that uploads another name", "          name: apt-current-2\n", "          name: apt-current\n", "apt-deploy-read-2: must upload exactly the artifact apt-current-2");
    try aptDefect("  apt-index-2:\n", "an index that downloads the first read", "          name: apt-current-2\n", "          name: apt-current\n", "apt-index-2: must download exactly the artifacts apt-current-2 and verified-assets");
    try aptDefect(index_head, "an index that merges other .debs", "          name: verified-assets\n", "          name: signed-assets\n", "apt-index: must download exactly the artifacts apt-current and verified-assets");
    try aptDefect(index_head, "an index that uploads another name", "          name: apt-next\n", "          name: release-apt\n", "apt-index: must upload exactly the artifact apt-next");
    try aptDefect(write_head, "a write that uploads the .debs of another run", "          name: verified-assets\n", "          name: notes-pin\n", "apt-deploy-write: must download exactly the artifacts apt-next and verified-assets");
    try aptDefect(write_head, "a write that reads the next attempt's index", "          name: apt-next\n", "          name: apt-next-2\n", "apt-deploy-write: must download exactly the artifacts apt-next and verified-assets");
    try aptDefect(read_head, "a read that does not output the gate", "      enabled: ${{ steps.gate.outputs.enabled }}\n", "      enabled: ${{ steps.read.outputs.enabled }}\n", "apt-deploy-read: must output enabled");
    try aptDefect(index_head, "an index that does not output signed", "      signed: ${{ steps.sign.outputs.signed }}\n", "      signed: 'true'\n", "apt-index: must output signed");
    try aptDefect(write_head, "a write that does not output the conflict", "      conflict: ${{ steps.write.outputs.conflict }}\n", "      conflict: 'false'\n", "apt-deploy-write: must output conflict");
    try aptDefect(index_head, "a merge after the signing", "      - name: Merge the .debs into the index that was read (the index of every product is kept)\n" ++ gate_if ++ "        env:\n          OWNER: ${{ github.repository_owner }}\n        run: '\"$RUNNER_TEMP/apt_publish\" index", "      - name: Sign first\n" ++ gate_if ++ "        run: '\"$RUNNER_TEMP/apt_publish\" sign --dir x --work y --fingerprint z'\n      - name: Merge the .debs into the index that was read (the index of every product is kept)\n" ++ gate_if ++ "        env:\n          OWNER: ${{ github.repository_owner }}\n        run: '\"$RUNNER_TEMP/apt_publish\" index", "apt-index: must merge the index");
}

// ---- tools/apt_publish.zig: the puts the publish role allows ----

const apt_tool_path = "tools/apt_publish.zig";

test "the real apt tool makes exactly the puts the role allows, in the right order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = c.Out.init(a);
    try rl.aptToolProblems(a, try real(a, apt_tool_path), &out);
    for (out.items) |l| std.debug.print("{s}\n", .{l});
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

fn aptToolDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, apt_tool_path);
    const faulty = try std.mem.replaceOwned(u8, a, text, from, to);
    if (std.mem.eql(u8, faulty, text)) {
        std.debug.print("apt tool variant '{s}' does not apply\n", .{name});
        return error.TestUnexpectedResult;
    }
    var out = c.Out.init(a);
    try rl.aptToolProblems(a, faulty, &out);
    var found = false;
    for (out.items) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) found = true;
    }
    std.debug.print("{s} defect: {s} ({d} problem(s))\n", .{ if (found) "red " else "NOT RED", name, out.items.len });
    if (!found) return error.TestUnexpectedResult;
}

test "defect: the apt tool's puts" {
    try aptToolDefect("a .deb put without If-None-Match", "deb_path, .{ \"--if-none-match\", \"*\" })", "deb_path, .{ \"--if-match\", \"x\" })", "a .deb must be put with If-None-Match");
    try aptToolDefect("an index put that never uses If-Match", "else .{ \"--if-match\", tag.? }", "else .{ \"--if-none-match\", \"*\" }", "the condition of an index put must be If-Match on the ETag that was read");
    try aptToolDefect("an index put that always creates", "if (tag == null or std.mem.eql(u8, tag.?, state.absent))", "if (true)", "the condition of an index put must be If-Match on the ETag that was read");
    try aptToolDefect("an index put that drops its condition", "cond[0], cond[1] }", "}", "`put` must pass its condition to put-object");
    try aptToolDefect("an index object put without the condition", "try std.fs.path.join(a, &.{ root, rel }), cond)", "try std.fs.path.join(a, &.{ root, rel }), .{ \"--if-none-match\", \"*\" })", "every object of the index must be put with the condition `cond`");
    try aptToolDefect("a second put-object call", "\"cloudfront\", \"create-invalidation\"", "\"s3api\", \"put-object\"", "there must be exactly one put-object call");
    try aptToolDefect("the index read through something else", "\"get-object\"", "\"head-object\"", "the index must be read with s3api get-object");
    try aptToolDefect("no invalidation", "\"create-invalidation\"", "\"list-invalidations\"", "the index must be invalidated after the write");
    try aptToolDefect("an invalidation before the index", "// The pool first:", "_ = aws(a, aws_exe, &.{ \"cloudfront\", \"create-invalidation\" });\n    // The pool first:", "the invalidation must come after the index is written");
    try aptToolDefect("no by-hash files", "state.byHashKey(a, rel, &hash)", "state.poolKey(a, rel, &hash)", "the Packages files must be written by their hash");
    try aptToolDefect("a by-hash file put without If-None-Match", "put(a, aws_exe, bucket, key, file_path, .{ \"--if-none-match\", \"*\" })", "put(a, aws_exe, bucket, key, file_path, .{ \"--if-match\", \"x\" })", "a by-hash file must be put with If-None-Match");
    try aptToolDefect("the by-hash files after the index", "// The by-hash copies of every Packages", "// try std.fs.path.join(a, &.{ root, rel }), cond)\n    // The by-hash copies of every Packages", "the by-hash files must be put before the plain files of the index");
    try aptToolDefect("the by-hash files before the .debs", "// The pool first:", "// state.byHashKey(a, rel, &hash)\n    // The pool first:", "the .debs must be put before the by-hash files");
    try aptToolDefect("the index before the .debs", "// The pool first:", "// try std.fs.path.join(a, &.{ root, rel }), cond)\n    // The pool first:", "the .debs must be put before the index");
}

// ---- the container image: release.yml's image, image-push and image-push-dockerhub, and release-image.yml ----

const image_head = "  image:\n    needs: [plan, build, beta-user, verify]\n";
const image_push_head = "  image-push:\n    needs: [tag, publish, image]\n    ";
const image_push_perms = "    permissions:\n      contents: read\n      packages: write\n";

/// A variant inside release.yml's `image-push` job (the first occurrence after its header).
fn imagePushDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, "\n  image-push:\n", name, from, to, needle);
}

fn imageDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectIn(image_path, name, from, to, needle);
}

test "defect: the image stage comes before the tag, reads only, has no if, and calls release-image.yml with the planned version" {
    try variant("image without verify (an image of files nobody verified)", image_head, "  image:\n    needs: [plan, build, beta-user]\n", "image must need verify");
    try variant("image without the user beta", image_head, "  image:\n    needs: [plan, build, verify]\n", "image must need beta-user");
    try variant("image with an if (a release whose image is skipped)", image_head, image_head ++ "    if: ${{ github.event_name == 'push' }}\n", "image must not have an if:");
    try variant("image with continue-on-error", image_head, image_head ++ "    continue-on-error: true\n", "image must not set continue-on-error");
    try variant("image with packages: write (a push before the release)", image_head ++ "    permissions:\n      contents: read\n", image_head ++ "    permissions:\n      contents: read\n      packages: write\n", "image: packages: write is not allowed here");
    try variant("image calls another workflow", "    uses: ./.github/workflows/release-image.yml\n", "    uses: ./.github/workflows/release-beta-user.yml\n", "image must call ./.github/workflows/release-image.yml");
    try defectAfter(release_path, image_head, "image builds another version", "      version: ${{ needs.plan.outputs.version }}\n", "      version: ${{ github.sha }}\n", "image must be given version: ${{ needs.plan.outputs.version }}");
    try variant("no image job", image_head, "  image-gone:\n    needs: [plan, build, beta-user, verify]\n", "jobs are");
}

test "defect: image-push runs after publish under a push to main, holds exactly packages: write and contents: read, and nothing needs it" {
    try variant("image-push before publish", image_push_head, "  image-push:\n    needs: [tag, image]\n    ", "image-push must need publish");
    try variant("image-push without the image stage", image_push_head, "  image-push:\n    needs: [tag, publish]\n    ", "image-push must need image");
    try variant("image-push on a manual run", image_push_head ++ push_main, "  image-push:\n    needs: [tag, publish, image]\n    if: ${{ github.ref == 'refs/heads/main' }}", "image-push must run only under if");
    try variant("image-push with no if", image_push_head ++ push_main ++ "\n", "  image-push:\n    needs: [tag, publish, image]\n", "image-push must run only under if");
    try variant("image-push without packages: write", image_push_perms, "    permissions:\n      contents: read\n", "image-push: needs packages: write");
    try variant("image-push with contents: write", image_push_perms, "    permissions:\n      contents: write\n      packages: write\n", "image-push: contents: write is not allowed here");
    try variant("image-push with a third scope", image_push_perms, image_push_perms ++ "      actions: read\n", "image-push: permissions must be exactly contents: read and packages: write");
    try variant("image-push with no contents: read", image_push_perms, "    permissions:\n      packages: write\n", "image-push: permissions must be exactly contents: read and packages: write");
    try variant("packages: write in publish", "    timeout-minutes: 15\n    permissions:\n      contents: write\n", "    timeout-minutes: 15\n    permissions:\n      contents: write\n      packages: write\n", "publish: packages: write is not allowed here");
    try variant("bump needs image-push (a red push would stop it)", "  bump:\n    needs: [tag, publish]", "  bump:\n    needs: [tag, publish, image-push]", "bump needs image-push; nothing but image-push-dockerhub may");
    try variant("no image-push job", image_push_head, "  image-gone:\n    needs: [tag, publish, image]\n    ", "jobs are");
}

test "defect: image-push pushes the tested archives with the job token and the tag's version, and nothing else pushes to a registry" {
    try imagePushDefect("image-push reads a secret", "          GH_TOKEN: ${{ github.token }}\n", "          GH_TOKEN: ${{ secrets.GHCR_TOKEN }}\n", "image-push names a secret");
    try imagePushDefect("image-push gives the token to an earlier step", "      - name: Build the push tool\n", "      - name: Build the push tool\n        env:\n          GH_TOKEN: ${{ github.token }}\n", "is given the token; only the push step is");
    try imagePushDefect("image-push pushes a rebuilt image (downloads other artifacts)", "          name: image-arm64\n", "          name: verified-assets\n", "image-push must download exactly the artifacts image-amd64 and image-arm64");
    try imagePushDefect("image-push tags with the planned version", "          VERSION: ${{ needs.tag.outputs.version }}\n        run: '\"$RUNNER_TEMP/image_push\"", "          VERSION: ${{ needs.plan.outputs.version }}\n        run: '\"$RUNNER_TEMP/image_push\"", "image-push must set VERSION to ${{ needs.tag.outputs.version }}");
    try imagePushDefect("image-push to another repository", "--repository ghcr.io/komira-ai/mopm ", "--repository ghcr.io/komira-ai/other ", "image-push must run exactly");
    try imagePushDefect("image-push with no token", "          GH_TOKEN: ${{ github.token }}\n", "", "image-push must give the push step GH_TOKEN: ${{ github.token }}");
    try imagePushDefect("image-push runs a step after the push", "--summary \"$GITHUB_STEP_SUMMARY\"'\n", "--summary \"$GITHUB_STEP_SUMMARY\"'\n      - run: echo done\n", "image-push must push in its last step");
    try imagePushDefect("image-push does not build the tool", "        run: zig build-exe tools/image_push.zig -O ReleaseSafe", "        run: zig build-exe tools/other.zig -O ReleaseSafe", "image-push must build tools/image_push.zig");
    try variant("publish pushes an image", "      - name: Create the release from exactly the verified files", "      - run: docker push ghcr.io/komira-ai/mopm:latest\n      - name: Create the release from exactly the verified files", "publish step 5 pushes to a registry (docker push); only image-push and image-push-dockerhub may");
    try variant("bump copies an image to a registry", "      - name: Mint the installation token of the release bot, for komira-internal only", "      - run: skopeo copy oci:x docker://ghcr.io/komira-ai/mopm:1\n      - name: Mint the installation token of the release bot, for komira-internal only", "pushes to a registry (skopeo copy)");
}

const hub_head = "  image-push-dockerhub:\n    needs: [tag, image, image-push]\n    ";
const hub_perms = "    timeout-minutes: 45\n    permissions:\n      contents: read\n";
const hub_token = "          DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}\n";

/// A variant inside release.yml's `image-push-dockerhub` job (the first occurrence after its header).
fn hubDefect(name: []const u8, from: []const u8, to: []const u8, needle: []const u8) !void {
    return defectAfter(release_path, "\n  image-push-dockerhub:\n", name, from, to, needle);
}

test "defect: image-push-dockerhub runs after image-push under a push to main, with no environment, holds contents: read alone, and nothing needs it" {
    try variant("the copy before the push to ghcr.io", hub_head, "  image-push-dockerhub:\n    needs: [tag, image]\n    ", "image-push-dockerhub must need image-push");
    try variant("the copy without the image stage", hub_head, "  image-push-dockerhub:\n    needs: [tag, image-push]\n    ", "image-push-dockerhub must need image");
    try variant("the copy on a manual run", hub_head ++ push_main, "  image-push-dockerhub:\n    needs: [tag, image, image-push]\n    if: ${{ github.ref == 'refs/heads/main' }}", "image-push-dockerhub must run only under if");
    try variant("the copy with no if", hub_head ++ push_main ++ "\n", "  image-push-dockerhub:\n    needs: [tag, image, image-push]\n", "image-push-dockerhub must run only under if");
    try variant("the copy with packages: write (the job token could write ghcr.io)", hub_perms, hub_perms ++ "      packages: write\n", "image-push-dockerhub: packages: write is not allowed here");
    try variant("the copy with a read scope beside contents", hub_perms, hub_perms ++ "      actions: read\n", "image-push-dockerhub: permissions must be exactly contents: read");
    try variant("the copy with no permissions (the default token)", hub_perms, "    timeout-minutes: 45\n", "image-push-dockerhub: permissions must be exactly contents: read");
    try variant("the copy in an environment of its own", hub_perms, "    timeout-minutes: 45\n    environment: dockerhub\n    permissions:\n      contents: read\n", "image-push-dockerhub must not use an environment");
    try variant("the copy in the release environment (the release bot's key beside Docker Hub's token)", hub_perms, "    timeout-minutes: 45\n    environment: release\n    permissions:\n      contents: read\n", "image-push-dockerhub must not use an environment");
    try variant("bump needs the copy (a red copy would stop it)", "  bump:\n    needs: [tag, publish]", "  bump:\n    needs: [tag, publish, image-push-dockerhub]", "bump needs image-push-dockerhub; nothing may");
    try variant("no image-push-dockerhub job", hub_head, "  image-copy:\n    needs: [tag, image, image-push]\n    ", "jobs are");
}

test "defect: image-push-dockerhub copies the tested archives, reads Docker Hub's token once, only as a variable of its last step, never on the command line" {
    try hubDefect("the copy rebuilds (downloads other artifacts)", "          name: image-arm64\n", "          name: verified-assets\n", "image-push-dockerhub must download exactly the artifacts image-amd64 and image-arm64");
    try hubDefect("the copy tags with the planned version", "          VERSION: ${{ needs.tag.outputs.version }}\n", "          VERSION: ${{ needs.plan.outputs.version }}\n", "image-push-dockerhub must set VERSION to ${{ needs.tag.outputs.version }}");
    try hubDefect("the copy does not check ghcr.io first", "--same-as ghcr.io/komira-ai/mopm ", "", "image-push-dockerhub must run exactly");
    try hubDefect("the copy to another repository", "--repository docker.io/komira/mopm ", "--repository docker.io/komira/other ", "image-push-dockerhub must run exactly");
    try hubDefect("the copy signs in to ghcr.io's scheme", "--auth docker-hub ", "", "image-push-dockerhub must run exactly");
    try hubDefect("the token on the command line", "--username komira ", "--username komira --password \"$DOCKERHUB_TOKEN\" ", "image-push-dockerhub must run exactly");
    try hubDefect("the token not given to the push step", hub_token, "", "image-push-dockerhub must give the push step DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}");
    try hubDefect("the token from another secret", hub_token, "          DOCKERHUB_TOKEN: ${{ secrets.HUB_PAT }}\n", "image-push-dockerhub must give the push step DOCKERHUB_TOKEN");
    try hubDefect("a second secret in the copy", hub_token, hub_token ++ "          EXTRA: ${{ secrets.OTHER }}\n", "image-push-dockerhub names 2 secrets");
    try hubDefect("the token at the job's level", "    timeout-minutes: 45\n", "    timeout-minutes: 45\n    env:\n      DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}\n", "DOCKERHUB is named 4 times in the workflow");
    try hubDefect("the token given to an earlier step", "      - name: Build the push tool\n", "      - name: Build the push tool\n        env:\n" ++ hub_token, "DOCKERHUB is named 4 times in the workflow");
    try hubDefect("the job token given to an earlier step", "      - name: Build the push tool\n", "      - name: Build the push tool\n        env:\n          GH_TOKEN: ${{ github.token }}\n", "image-push-dockerhub step 4 is given the token; only the push step is");
    try hubDefect("no job token for the release list", "          GH_TOKEN: ${{ github.token }}\n", "", "image-push-dockerhub must give the push step GH_TOKEN");
    try hubDefect("a step after the push", "--summary \"$GITHUB_STEP_SUMMARY\"'\n", "--summary \"$GITHUB_STEP_SUMMARY\"'\n      - run: echo done\n", "image-push-dockerhub must push in its last step");
    try hubDefect("the tool not built", "        run: zig build-exe tools/image_push.zig -O ReleaseSafe", "        run: zig build-exe tools/other.zig -O ReleaseSafe", "image-push-dockerhub must build tools/image_push.zig");
    try hubDefect("no push step", "        run: '\"$RUNNER_TEMP/image_push\" --auth docker-hub", "        run: '\"$RUNNER_TEMP/other\" --auth docker-hub", "image-push-dockerhub must run exactly");
    // The token in another job, or at the workflow's level.
    try imagePushDefect("image-push reads Docker Hub's token", "          GH_TOKEN: ${{ github.token }}\n", "          GH_TOKEN: ${{ github.token }}\n" ++ hub_token, "DOCKERHUB is named 4 times in the workflow, 2 in image-push-dockerhub");
    try variant("the token at the workflow's level", "permissions:\n  contents: read\n\n# One release run", "permissions:\n  contents: read\n\nenv:\n  DOCKERHUB_TOKEN: ${{ secrets.DOCKERHUB_TOKEN }}\n\n# One release run", "DOCKERHUB is named 4 times in the workflow, 2 in image-push-dockerhub");
    try variant("the token named with no copy job", hub_head, "  image-copy:\n    needs: [tag, image, image-push]\n    ", "names DOCKERHUB 2 times with no image-push-dockerhub job");
}

test "release.yml reads no Docker Hub token and names no docker.io, in any job or step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, release_path);
    var named = false;
    for (try problemsOf(a, release_path, text)) |l| {
        if (std.mem.indexOf(u8, l, "the image is pushed to ghcr.io alone") != null) {
            std.debug.print("{s}\n", .{l});
            named = true;
        }
    }
    try std.testing.expect(!named);
}

test "defect: Docker Hub's token or docker.io anywhere in release.yml: a step, a job's env or if, the workflow's env" {
    try imagePushDefect("image-push reads secrets.DOCKERHUB_TOKEN in its push step", "          GH_TOKEN: ${{ github.token }}\n", "          GH_TOKEN: ${{ github.token }}\n          HUB: ${{ secrets.DOCKERHUB_TOKEN }}\n", "image-push step 5 names DOCKERHUB_TOKEN; the image is pushed to ghcr.io alone");
    try imagePushDefect("image-push reads the token with the index spelling", "          GH_TOKEN: ${{ github.token }}\n", "          GH_TOKEN: ${{ github.token }}\n          HUB: ${{ secrets['DOCKERHUB_TOKEN'] }}\n", "image-push step 5 names DOCKERHUB_TOKEN; the image is pushed to ghcr.io alone");
    try imagePushDefect("image-push pushes to docker.io", "--repository ghcr.io/komira-ai/mopm ", "--repository docker.io/komira/mopm ", "image-push step 5 names docker.io; the image is pushed to ghcr.io alone");
    try variant("publish copies the image to docker.io", "      - name: Create the release from exactly the verified files", "      - run: skopeo copy oci:x docker://index.docker.io/komira/mopm:1\n      - name: Create the release from exactly the verified files", "publish step 5 names docker.io; the image is pushed to ghcr.io alone");
    try tagDefect("tag holds the token in its job env", "    runs-on: ubuntu-24.04\n", "    runs-on: ubuntu-24.04\n    env:\n      HUB: ${{ secrets.DOCKERHUB_TOKEN }}\n", "tag names DOCKERHUB_TOKEN in its env; the image is pushed to ghcr.io alone");
    try bumpDefect("bump runs only when docker.io is named in its if", push_main, "if: ${{ github.event_name == 'push' && vars.REGISTRY != 'docker.io' }}", "bump names docker.io in its if; the image is pushed to ghcr.io alone");
    try variant("the token at the workflow's level", "permissions:\n  contents: read\n\n# One release run", "permissions:\n  contents: read\n\nenv:\n  HUB: ${{ secrets.DOCKERHUB_TOKEN }}\n\n# One release run", "the workflow's env names DOCKERHUB_TOKEN; the image is pushed to ghcr.io alone");
}

test "defect: release-image.yml has exactly the two linux legs, none skipped or optional" {
    try imageDefect("release-image.yml on a pull request", "on:\n  workflow_call:\n", "on:\n  pull_request:\n  workflow_call:\n", "not exactly workflow_call");
    try imageDefect("the arm64 leg dropped", "          - { arch: arm64, target: linux-aarch64, os: ubuntu-24.04-arm }\n", "", "the matrix lacks the leg arm64 (linux-aarch64) on ubuntu-24.04-arm");
    try imageDefect("the arm64 leg on the x86 runner (an emulated build)", "os: ubuntu-24.04-arm }", "os: ubuntu-24.04 }", "the matrix lacks the leg arm64");
    try imageDefect("the amd64 leg built from the arm64 tarball", "{ arch: amd64, target: linux-x86_64,", "{ arch: amd64, target: linux-aarch64,", "the matrix lacks the leg amd64");
    try imageDefect("a third leg", "os: ubuntu-24.04-arm }\n", "os: ubuntu-24.04-arm }\n          - { arch: riscv64, target: linux-riscv64, os: ubuntu-24.04 }\n", "the matrix has 3 legs, expected exactly 2");
    try imageDefect("an exclude", "      matrix:\n", "      matrix:\n        exclude:\n          - arch: arm64\n", "the matrix has the key exclude");
    try imageDefect("fail-fast left on", "      fail-fast: false\n", "      fail-fast: true\n", "image must set fail-fast: false");
    try imageDefect("fail-fast unset (true by default)", "      fail-fast: false\n", "", "image must set fail-fast: false");
    try imageDefect("an optional leg", "    runs-on: ${{ matrix.os }}\n", "    runs-on: ${{ matrix.os }}\n    continue-on-error: true\n", "image must not set continue-on-error");
    try imageDefect("a skippable leg", "    runs-on: ${{ matrix.os }}\n", "    runs-on: ${{ matrix.os }}\n    if: ${{ inputs.version != '' }}\n", "image must not set if");
    try imageDefect("a fixed runner", "    runs-on: ${{ matrix.os }}\n", "    runs-on: ubuntu-24.04\n", "image must run on ${{ matrix.os }}");
    try imageDefect("a skippable smoke test", "      - name: The smoke tests, with no network", "      - if: ${{ inputs.version == 'skip' }}\n        name: The smoke tests, with no network", "must not set if: no step of a leg may be skipped");
    try imageDefect("a write scope", "permissions:\n  contents: read\n", "permissions:\n  contents: read\n  packages: write\n", "permissions must be exactly contents: read");
    try imageDefect("a write scope on the job", "    timeout-minutes: 60\n", "    timeout-minutes: 60\n    permissions:\n      contents: read\n      packages: write\n", "permissions must be exactly contents: read");
    try imageDefect("a second job", "jobs:\n", "jobs:\n  other:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo\n", "jobs are");
    try imageDefect("not YAML", "jobs:\n", "jobs: [\n", "not readable as YAML");
}

test "defect: release-image.yml builds from the verified files, tests before it uploads, and pushes nothing" {
    try imageDefect("the build's artifact instead of the verified files", "          name: verified-assets\n", "          name: release-linux-x86_64\n", "image must download exactly the artifact verified-assets");
    try imageDefect("SHA256SUMS not checked", "        run: sha256sum --check --strict SHA256SUMS\n", "        run: sha256sum --check --ignore-missing SHA256SUMS\n", "image must run exactly `sha256sum --check --strict SHA256SUMS`");
    try imageDefect("the binary rebuilt, not unpacked from the tarball", "        run: tar -xzf \"dist/mopm-$VERSION-$TARGET.tar.gz\"", "        run: zig build -Doptimize=ReleaseSafe && cp zig-out/bin/mopm packaging/image/mopm && tar -tzf \"dist/mopm-$VERSION-$TARGET.tar.gz\"", "image must take the binary from the leg's verified tarball");
    try imageDefect("the smoke test without the tarball's bytes", " --tarball \"dist/mopm-$VERSION-$TARGET.tar.gz\" --lessons tutorial/lessons", " --lessons tutorial/lessons", "image must run exactly `\"$RUNNER_TEMP/image_smoke\"");
    try imageDefect("the smoke test without the lessons", " --lessons tutorial/lessons --scaffold", " --scaffold", "image must run exactly `\"$RUNNER_TEMP/image_smoke\"");
    try imageDefect("the smoke test without mopm's default Mojo (an image of an older default passes)", " --scaffold src/core/scaffold.zig'", "'", "image must run exactly `\"$RUNNER_TEMP/image_smoke\"");
    try imageDefect("the archive uploaded under a release-* name", "          name: image-${{ matrix.arch }}\n", "          name: release-image-${{ matrix.arch }}\n", "image must upload exactly the artifact image-${{ matrix.arch }}");
    try imageDefect("a push to a registry", "      - name: Load the archive into the runner's Docker", "      - run: docker push \"mopm-image:$VERSION-$ARCH\"\n      - name: Load the archive into the runner's Docker", "pushes to a registry (docker push)");
    try imageDefect("a buildx push", "--provenance=false", "--push --provenance=false", "pushes to a registry (--push)");
}

test "defect: release-image.yml keeps its steps in order: check, unpack, build, smoke test, upload" {
    // The upload moved before the smoke test: an untested image would reach image-push.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try real(a, image_path);
    const smoke_at = std.mem.indexOf(u8, text, "      - name: The smoke tests, with no network").?;
    const up_at = std.mem.indexOf(u8, text, "      - uses: actions/upload-artifact@").?;
    const smoke_step = text[smoke_at..up_at];
    const swapped = try std.mem.concat(a, u8, &.{ text[0..smoke_at], text[up_at..], smoke_step });
    try c.expectLines("upload before smoke", try problemsOf(a, image_path, swapped), &.{"image must upload the image after the smoke test passed"});
    // The sums checked after the unpack, and the build before the unpack.
    const sums_at = std.mem.indexOf(u8, text, "      - name: Check the verified files against their SHA256SUMS").?;
    const zig_at = std.mem.indexOf(u8, text, "      - name: Install Zig").?;
    const unpack_at = std.mem.indexOf(u8, text, "      - name: Put the verified binary").?;
    const builder_at = std.mem.indexOf(u8, text, "      - name: A BuildKit builder").?;
    const late_sums = try std.mem.concat(a, u8, &.{ text[0..sums_at], text[zig_at..builder_at], text[sums_at..zig_at], text[builder_at..] });
    try c.expectLines("sums after unpack", try problemsOf(a, image_path, late_sums), &.{"image must check SHA256SUMS before it unpacks the tarball"});
    const build_at = std.mem.indexOf(u8, text, "      - name: Build the image").?;
    const load_at = std.mem.indexOf(u8, text, "      - name: Load the archive").?;
    const early_build = try std.mem.concat(a, u8, &.{ text[0..unpack_at], text[build_at..load_at], text[unpack_at..build_at], text[load_at..] });
    try c.expectLines("build before unpack", try problemsOf(a, image_path, early_build), &.{"image must unpack the verified binary before the build"});
}
