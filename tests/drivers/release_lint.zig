//! What .github/workflows/release.yml must keep: the release pipeline's scopes and gates as lint rules.
//! `problems` reads the workflow and reports each way it differs; the real file must report none
//! (workflow_lint.zig runs it over release.yml, //:workflows), and release_lint_test.zig injects each
//! defect on it and requires the matching message. `userBetaProblems` does the same for
//! release-beta-user.yml, the matrix of the user-level beta. `ciSwitchProblems` and `farmMacosSwitchProblems` hold the switch
//! (the repository variable MACOS_ON_FARM) that moves the macOS legs of ci.yml's `test` and `registry-build` to farm-macos.yml.
//!
//! The pipeline (RELEASING.md): a push to main that changes more than docs or CI runs `beta` (the
//! whole of ci.yml), `lint` (the whole of lint.yml) and `beta-macos` (farm-macos.yml, the macOS checks on the farm's Mac
//! workers), then `plan` (the version), `build` (the
//! candidate: three targets, at that version), `beta-user` (the candidate tested as a user on every
//! platform), `attest` (SHA256SUMS, cosign signatures and build provenance), `verify` (the checks of the
//! built files, read-only), `tag` (the annotated tag v<version>, the one write before the release) and
//! `publish` (the release, from exactly the verified files). The tag comes AFTER verify, so a failing
//! attest, signature or verify leaves no orphan tag. A manual run does everything up to `verify` and
//! tags and publishes nothing.
//!
//! - **Who may write.** `contents: write` only in `publish` (under the exact push-to-main `if:`; it creates the
//!   release of an existing tag, and the tool passes `--verify-tag`, `publishToolProblems`); `attestations: write` only in
//!   `attest`, and `id-token: write` only in `attest`, in `beta-macos` (for farm-connect in the workflow it calls) and in the apt
//!   jobs that hold the cloud role. No other job holds any write scope, and no job may set `permissions`
//!   to a bare string such as write-all.
//! - **The tokens.** `tag` creates the tag, and `bump` (after `publish`, under the same `if:`) opens the
//!   komira-internal pull request that moves its `mopm` submodule; both write through a token of the App
//!   komira-release-bot, so each holds exactly `contents: read` here. They are the only jobs that may name an App
//!   token (the action, `RELEASE_BOT_*`, `steps.tagapp`, `steps.app`), one token step each, the action pinned by
//!   commit: `tag`'s for `repositories: mopm` with contents write only (the tag ruleset admits the App alone),
//!   `bump`'s for komira-internal with contents and pull-requests write; each token is minted after the tool is
//!   built and goes only to the last step of its job, as GH_TOKEN, never an argument; and no job needs `bump`, so a
//!   failed bump goes red and un-releases nothing.
//! - **The tap.** `tap` (after `publish`, needs `tag`, `publish`, `verify`, under the same `if:`) renders Formula/mopm.rb from the
//!   `verified-assets` SHA256SUMS with `channels formula` and exactly the flags of `render_run` (the ones the Homebrew tap's guard
//!   expects; channels_cli_test.zig renders with that line and compares with the guard's fixture), then opens the tap's pull request
//!   (`cut_release tap`, `tap_run`) with the third App token: `repositories: homebrew-tap`, contents and pull-requests write,
//!   `environment: release`, `RELEASE_BOT_PRIVATE_KEY` named exactly three times in the workflow (tag, tap, bump), nothing needs `tap`.
//! - **The apt jobs.** After `publish`, up to three attempts of `apt-deploy-read` (the cloud role, OIDC), `apt-index` (the archive signing key) and
//!   `apt-deploy-write` (the cloud role), `aptProblems`: no job holds both the key (`APT_GPG_*`) and the role (`APT_PUBLISH_*`, `id-token: write`); the
//!   key is named by the `apt-index` jobs alone (`contents: read`, environment `apt-signing`) and the role by the `apt-deploy` jobs alone (environment
//!   `apt-publish`); `id-token: write` only there and in `attest`; every apt job has a step `gate` after only the setup steps, and every later step carries
//!   `if: steps.gate.outputs.enabled == 'true'`, so a job without the owner's settings does nothing and ends green; the retries start only on a lost
//!   write; nothing needs an apt job. `aptToolProblems` holds the puts of tools/apt_publish.zig: If-None-Match on every .deb, If-Match on the ETag
//!   read (If-None-Match when there was none) on every object of the index, the .debs, then the by-hash files (If-None-Match), then the index, and the invalidation last.
//! - **The image.** `image-push` pushes the image stage's archives to ghcr.io with the job token (`packages: write`, no secret);
//!   `image-push-dockerhub` (after `image-push`, under the same `if:`, `contents: read` only, no environment) copies the same
//!   archives to docker.io/komira/mopm with exactly `image_push_dockerhub_run`, Docker Hub's token named once in the workflow, as an
//!   environment variable of its push step (`dockerHubProblems`). Only those two jobs push to a registry; nothing needs the copy.
//! - **The order.** `plan` needs `beta`, `lint` and `beta-macos`, `build` needs `plan`, `beta-user` needs `build`, `attest`
//!   needs `beta-user` (so a red platform leg stops the release before anything is signed), `verify` needs
//!   `build` and `attest`, `tag` needs `beta-user` and `verify` (no tag without verified files), `publish`
//!   needs `verify` and `tag`: a red stage stops everything after it.
//!   No job may set `continue-on-error`, and only `build` and `beta-user` (`needs.plan.outputs.complete != 'true'`: the plan found the commit's release complete, so nothing is
//!   built again; every stage after them is skipped with them), `attest` (`github.ref == 'refs/heads/main'`: an unmerged
//!   commit is never signed or attested; the stages after it are skipped with it), `tag`, `publish` and `bump` have an `if:`.
//! - **The data flow.** `build` and `beta-user` take the planned version (`needs.plan.outputs.version`),
//!   `tag` is told it (`--expect-version`) and the commit (`--sha "$GITHUB_SHA"`), `verify` checks the
//!   planned version (the tag does not exist yet), `publish` uses `needs.tag.outputs.version`, and `publish` releases the artifacts `verified-assets` and
//!   `notes-pin` and nothing else. `verify` passes `--trigger "$GITHUB_EVENT_NAME"`, so the signatures are pinned to the
//!   event that made them (a dry run signs as workflow_dispatch); `publish` runs only under the push-to-main `if:`, so a
//!   dispatch-signed file is never published. No artifact of `attest` or `verify` is named `release-*`: attest downloads
//!   the build's artifacts by that pattern, and a re-run of all jobs would merge a stale one into dist.
//! - **The triggers.** A push to main, with the `paths-ignore` below, and `workflow_dispatch`; one run
//!   at a time per group: all pushes share one, a manual run has its own (never cancelled).
//! - **The path filter.** A push that changes only docs or CI does not release. The filter is checked
//!   by matching sample paths against it as GitHub does: sources, the VERSION file, the build and the
//!   tools release; docs and workflows skip.

const std = @import("std");
const c = @import("lint_common.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Out = c.Out;

pub const prefix = "release-lint: ";

/// The jobs of the release itself, in the order they run.
pub const base_jobs = [_][]const u8{ "beta", "lint", "beta-macos", "plan", "build", "beta-user", "attest", "verify", "image", "tag", "publish", "tap", "bump", "image-push", "image-push-dockerhub" };

/// The apt jobs (RELEASING.md, "The apt repository"), after `publish`: three attempts of read (the cloud role, OIDC), index (the signing
/// key, no cloud) and write (the cloud role, OIDC). A lost write (412) hands over to the next attempt, which reads again.
pub const apt_read = [_][]const u8{ "apt-deploy-read", "apt-deploy-read-2", "apt-deploy-read-3" };
pub const apt_index = [_][]const u8{ "apt-index", "apt-index-2", "apt-index-3" };
pub const apt_write = [_][]const u8{ "apt-deploy-write", "apt-deploy-write-2", "apt-deploy-write-3" };
pub const apt_jobs = apt_read ++ apt_index ++ apt_write;

/// Every job of release.yml.
pub const jobs = base_jobs ++ apt_jobs;

/// The environment of the jobs that hold the cloud role (the variables of the shared repository, the trust of the role), and of the jobs that hold the signing key.
pub const apt_publish_environment = "apt-publish";
pub const apt_signing_environment = "apt-signing";

/// The `if:` of every step of an apt job after its gate: the gate found every setting the job needs.
pub const apt_gate_if = "steps.gate.outputs.enabled == 'true'";

/// The `concurrency` group: every push shares one, a manual dry run has a group of its own (its run id),
/// so a dry run cannot displace the one pending push release.
pub const concurrency_group = "release-${{ github.event_name == 'push' && 'push' || github.run_id }}";

/// The platforms of the user-level beta: (target, runner). Every one is required.
pub const user_legs = [_][2][]const u8{
    .{ "linux-x86_64", "ubuntu-24.04" },
    .{ "linux-aarch64", "ubuntu-24.04-arm" },
    .{ "macos-arm64", "macos-15" },
};

/// The candidate the user beta walks, as release-beta-user.yml spells it: the binary inside the unpacked tarball,
/// and the tarball itself. Both under the artifact download of this run.
pub const candidate_binary = "$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET/mopm";
pub const candidate_tarball = "$RUNNER_TEMP/candidate/mopm-$VERSION-$TARGET.tar.gz";
/// The Mojo environment of the user-level beta: what the candidate's `mopm sync --locked` makes in `user_mojo_dir`.
pub const user_mojo_dir = "tests/mojo_env";
pub const user_mojo_env = user_mojo_dir ++ "/.mopm/env";

/// The `if:` of `tag` and `publish`: a push to main, never a manual run.
pub const push_to_main = "${{ github.event_name == 'push' && github.ref == 'refs/heads/main' }}";

/// The `if:` of `attest`: only a commit on main is signed and attested (a dispatch from another branch stops there).
pub const main_only = "github.ref == 'refs/heads/main'";

/// build and beta-user run unless the plan found the commit's release complete (cut_release plan --held-dir): a second run for a commit that is released builds nothing.
/// Every job after them waits for them (the order below), so it is skipped with them; none of those has a status function that would run it anyway.
pub const not_complete = "${{ needs.plan.outputs.complete != 'true' }}";

/// The `(job, scope)` pairs that may be `write`.
pub const writers = [_][2][]const u8{
    .{ "attest", "id-token" },
    // farm-connect's token, in the workflow beta-macos calls (farm-macos.yml): it joins the farm's network, and writes nothing.
    .{ "beta-macos", "id-token" },
    .{ "attest", "attestations" },
    // The job token's push of the tested image to ghcr.io/komira-ai/mopm; image-push holds exactly this and contents: read.
    .{ "image-push", "packages" },
    .{ "publish", "contents" },
};

/// What each job must (directly) need.
const needs = [_]struct { job: []const u8, needs: []const []const u8 }{
    .{ .job = "plan", .needs = &.{ "beta", "lint", "beta-macos" } },
    .{ .job = "build", .needs = &.{"plan"} },
    .{ .job = "beta-user", .needs = &.{ "plan", "build" } },
    .{ .job = "attest", .needs = &.{ "plan", "build", "beta-user" } },
    .{ .job = "verify", .needs = &.{ "plan", "build", "attest" } },
    .{ .job = "image", .needs = &.{ "plan", "build", "beta-user", "verify" } },
    .{ .job = "tag", .needs = &.{ "plan", "build", "beta-user", "verify", "image" } },
    .{ .job = "publish", .needs = &.{ "tag", "verify" } },
    .{ .job = "tap", .needs = &.{ "tag", "publish", "verify" } },
    .{ .job = "bump", .needs = &.{ "tag", "publish" } },
    .{ .job = "image-push", .needs = &.{ "tag", "publish", "image" } },
    .{ .job = "image-push-dockerhub", .needs = &.{ "tag", "image", "image-push" } },
    .{ .job = "apt-deploy-read", .needs = &.{"publish"} },
    .{ .job = "apt-deploy-read-2", .needs = &.{"apt-deploy-write"} },
    .{ .job = "apt-deploy-read-3", .needs = &.{"apt-deploy-write-2"} },
    .{ .job = "apt-index", .needs = &.{"apt-deploy-read"} },
    .{ .job = "apt-index-2", .needs = &.{"apt-deploy-read-2"} },
    .{ .job = "apt-index-3", .needs = &.{"apt-deploy-read-3"} },
    .{ .job = "apt-deploy-write", .needs = &.{ "apt-deploy-read", "apt-index" } },
    .{ .job = "apt-deploy-write-2", .needs = &.{ "apt-deploy-read-2", "apt-index-2" } },
    .{ .job = "apt-deploy-write-3", .needs = &.{ "apt-deploy-read-3", "apt-index-3" } },
};

/// The paths a push may change without releasing: documentation and CI.
pub const paths_ignore = [_][]const u8{ "**.md", "docs/**", ".github/**" };

/// Paths that are part of what a release builds or how: a push changing one of them must release.
pub const releases = [_][]const u8{
    "src/cli/main.zig",
    "src/cli/build_options.zig",
    "src/core/semver.zig",
    "VERSION",
    "build.zig",
    "build.zig.zon",
    "BUCK",
    "LICENSE",
    "packaging/image/Dockerfile",
    "tools/release.zig",
    "tools/cut_release.zig",
    "tests/drivers/golden_test.zig",
    "site/static/install.sh",
    "registry/fake/main.zig",
};

/// Paths that are documentation or CI: a push changing only these must not release.
pub const skips = [_][]const u8{
    "README.md",
    "CONTRIBUTING.md",
    "RELEASING.md",
    "docs/design/overview.txt",
    "spec/mopm-toml.md",
    "service/docs/pipelines.md",
    ".github/workflows/ci.yml",
    ".github/workflows/release.yml",
    ".github/scripts/anything.rb",
};

/// Does the GitHub filter `pattern` match `path`? `*` is any run of characters but `/`, `**` any run of
/// characters including `/`; the pattern must match the whole path.
pub fn globMatch(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return path.len == 0;
    if (std.mem.startsWith(u8, pattern, "**")) {
        const rest = pattern[2..];
        var i: usize = 0;
        while (i <= path.len) : (i += 1) {
            if (globMatch(rest, path[i..])) return true;
        }
        return false;
    }
    if (pattern[0] == '*') {
        const rest = pattern[1..];
        var i: usize = 0;
        while (true) : (i += 1) {
            if (globMatch(rest, path[i..])) return true;
            if (i >= path.len or path[i] == '/') return false;
        }
    }
    if (path.len == 0 or pattern[0] != path[0]) return false;
    return globMatch(pattern[1..], path[1..]);
}

/// A push whose changed files all match a `paths-ignore` pattern does not run the workflow.
pub fn skipped(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |p| {
        if (globMatch(p, path)) return true;
    }
    return false;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, name)) return true;
    }
    return false;
}

/// The jobs that hold the cloud role: they read and write the shared apt repository through the OIDC exchange.
fn isAptOidc(name: []const u8) bool {
    return inList(&apt_read, name) or inList(&apt_write, name);
}

fn isAptIndex(name: []const u8) bool {
    return inList(&apt_index, name);
}

fn isApt(name: []const u8) bool {
    return inList(&apt_jobs, name);
}

fn isWriter(job: []const u8, scope: []const u8) bool {
    if (isAptOidc(job) and std.mem.eql(u8, scope, "id-token")) return true;
    for (writers) |w| {
        if (std.mem.eql(u8, w[0], job) and std.mem.eql(u8, w[1], scope)) return true;
    }
    return false;
}

fn ifIs(a: Allocator, job: Value, want: ?[]const u8) !bool {
    const have = c.get(job, "if");
    if (want == null) return c.isNil(have);
    return std.mem.eql(u8, try c.toS(a, have), want.?) and !c.isNil(have);
}

/// What differs between release.yml and the rules above, one line each.
pub fn problems(a: Allocator, text: []const u8, out: *Out) !void {
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ "release.yml: not readable as YAML: {s}", .{@errorName(err)});

    // Triggers and the path filter.
    const on = try c.onKeys(a, doc);
    const sorted_on = try a.dupe([]const u8, on);
    std.mem.sort([]const u8, sorted_on, {}, lessThan);
    if (!c.eqlList(sorted_on, &.{ "push", "workflow_dispatch" })) {
        try c.problem(a, out, prefix ++ "release.yml: runs on {s}, not exactly push and workflow_dispatch", .{try c.inspectList(a, on)});
    }
    const push = c.get(c.onValue(doc), "push");
    if (push != null and push.? == .object) {
        for (push.?.object.keys()) |k| {
            if (!std.mem.eql(u8, k, "branches") and !std.mem.eql(u8, k, "paths-ignore")) {
                try c.problem(a, out, prefix ++ "release.yml: push has the key `{s}`; only branches [main] and paths-ignore are allowed (a tag push would release without a version bump)", .{k});
            }
        }
        const branches = try c.arrayOf(a, c.get(push, "branches"));
        if (!c.eqlList(branches, &.{"main"})) try c.problem(a, out, prefix ++ "release.yml: push must be limited to branches [main], got {s}", .{try c.inspectList(a, branches)});
    }
    const ignore = try c.arrayOf(a, c.get(push, "paths-ignore"));
    if (push != null and push.? == .object and push.?.object.contains("paths")) {
        try c.problem(a, out, prefix ++ "release.yml: push uses `paths`; use paths-ignore {s}, so that only docs and CI skip", .{try c.inspectList(a, &paths_ignore)});
    }
    if (!c.eqlList(ignore, &paths_ignore)) {
        try c.problem(a, out, prefix ++ "release.yml: push paths-ignore is {s}, expected exactly {s}", .{ try c.inspectList(a, ignore), try c.inspectList(a, &paths_ignore) });
    }
    for (releases) |p| {
        if (skipped(ignore, p)) try c.problem(a, out, prefix ++ "release.yml: paths-ignore skips {s}, a change to which must release", .{p});
    }
    for (skips) |p| {
        if (!skipped(ignore, p)) try c.problem(a, out, prefix ++ "release.yml: paths-ignore does not skip {s}, a docs or CI change that must not release", .{p});
    }

    // One run at a time, none cancelled: a cancelled run could leave a tag without its release.
    const conc = c.get(doc, "concurrency");
    if (!c.isStr(c.get(conc, "group"), concurrency_group) or c.truthy(c.get(conc, "cancel-in-progress"))) {
        try c.problem(a, out, prefix ++ "release.yml: concurrency must be group `{s}` with cancel-in-progress false", .{concurrency_group});
    }

    // The jobs.
    const jv = c.get(doc, "jobs");
    const have = try a.dupe([]const u8, c.keys(jv));
    std.mem.sort([]const u8, have, {}, lessThan);
    const want = try a.dupe([]const u8, &jobs);
    std.mem.sort([]const u8, want, {}, lessThan);
    if (!c.eqlList(have, want)) {
        try c.problem(a, out, prefix ++ "release.yml: jobs are {s}, expected {s}", .{ try c.inspectList(a, have), try c.inspectList(a, want) });
    }
    for (jobs) |name| {
        const job = c.get(jv, name) orelse continue;

        // Write scopes.
        const perms = c.get(job, "permissions");
        if (perms) |p| {
            if (p == .string and std.mem.indexOf(u8, p.string, "write") != null) {
                try c.problem(a, out, prefix ++ "release.yml: {s}: permissions {s} grants every scope", .{ name, p.string });
            }
            if (p == .object) {
                var it = p.object.iterator();
                while (it.next()) |e| {
                    if (!c.isStr(e.value_ptr.*, "write")) continue;
                    if (!isWriter(name, e.key_ptr.*)) {
                        try c.problem(a, out, prefix ++ "release.yml: {s}: {s}: write is not allowed here (only publish holds contents: write; only attest holds attestations, and id-token only attest, beta-macos (farm-connect) and the apt jobs that hold the cloud role; only image-push holds packages; tag, tap and bump hold contents: read: their writes go through the App tokens)", .{ name, e.key_ptr.* });
                    }
                }
            }
        }
        for (writers) |w| {
            if (!std.mem.eql(u8, w[0], name)) continue;
            if (!c.isStr(c.get(perms, w[1]), "write")) try c.problem(a, out, prefix ++ "release.yml: {s}: needs {s}: write", .{ name, w[1] });
        }
        // The apt jobs: the ones that hold the cloud role hold id-token: write (the OIDC exchange) and contents: read, and nothing else;
        // the one that holds the signing key holds contents: read and nothing else, in particular no id-token.
        if (isAptOidc(name)) {
            const pk = c.keys(perms);
            if (perms == null or perms.? != .object or pk.len != 2 or !c.isStr(c.get(perms, "contents"), "read") or !c.isStr(c.get(perms, "id-token"), "write")) {
                try c.problem(a, out, prefix ++ "release.yml: {s}: permissions must be exactly contents: read and id-token: write (the OIDC exchange for the publish role), got {s}", .{ name, try c.inspect(a, perms) });
            }
        } else if (std.mem.eql(u8, name, "image-push")) {
            const pk = c.keys(perms);
            if (perms == null or perms.? != .object or pk.len != 2 or !c.isStr(c.get(perms, "contents"), "read") or !c.isStr(c.get(perms, "packages"), "write")) {
                try c.problem(a, out, prefix ++ "release.yml: image-push: permissions must be exactly contents: read and packages: write (the job token's push of the image), got {s}", .{try c.inspect(a, perms)});
            }
        } else if (isAptIndex(name)) {
            const pk = c.keys(perms);
            if (perms == null or perms.? != .object or pk.len != 1 or !c.isStr(c.get(perms, "contents"), "read")) {
                try c.problem(a, out, prefix ++ "release.yml: {s}: permissions must be exactly contents: read (it holds the signing key, so no id-token), got {s}", .{ name, try c.inspect(a, perms) });
            }
        } else if (std.mem.eql(u8, name, "image-push-dockerhub")) {
            const pk = c.keys(perms);
            if (perms == null or perms.? != .object or pk.len != 1 or !c.isStr(c.get(perms, "contents"), "read")) {
                try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub: permissions must be exactly contents: read (it pushes with Docker Hub's token, never the job's), got {s}", .{try c.inspect(a, perms)});
            }
        }

        // The `if:` of each job.
        if (std.mem.eql(u8, name, "tag") or std.mem.eql(u8, name, "publish") or std.mem.eql(u8, name, "tap") or std.mem.eql(u8, name, "bump") or std.mem.eql(u8, name, "image-push") or std.mem.eql(u8, name, "image-push-dockerhub")) {
            if (!try ifIs(a, job, push_to_main)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} must run only under if: {s} (a push to main, never a manual run), got {s}", .{ name, push_to_main, try c.inspect(a, c.get(job, "if")) });
            }
        } else if (std.mem.eql(u8, name, "build") or std.mem.eql(u8, name, "beta-user")) {
            if (!try ifIs(a, job, not_complete)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} must run only under if: {s} (a release the plan found complete is not built or tested again, and everything after waits for it), got {s}", .{ name, not_complete, try c.inspect(a, c.get(job, "if")) });
            }
        } else if (std.mem.eql(u8, name, "attest")) {
            if (!try ifIs(a, job, main_only)) {
                try c.problem(a, out, prefix ++ "release.yml: attest must run only under if: {s} (an unmerged commit is never signed or attested), got {s}", .{ main_only, try c.inspect(a, c.get(job, "if")) });
            }
        } else if (std.mem.eql(u8, name, apt_read[0])) {
            // The first read runs only after a release, never on a manual run; the retries run only when the attempt before them lost a write.
            if (!try ifIs(a, job, push_to_main)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} must run only under if: {s} (a push to main, never a manual run), got {s}", .{ name, push_to_main, try c.inspect(a, c.get(job, "if")) });
            }
        } else if (inList(&apt_read, name)) {
            const prev = apt_write[aptAttempt(name) - 1];
            const want_if = try std.fmt.allocPrint(a, "${{{{ needs.{s}.outputs.conflict == 'true' }}}}", .{prev});
            if (!try ifIs(a, job, want_if)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} must run only under if: {s} (only when the write before it lost to another writer), got {s}", .{ name, want_if, try c.inspect(a, c.get(job, "if")) });
            }
        } else if (!try ifIs(a, job, null)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must not have an if: (only build, beta-user, attest, tag, publish, tap, bump, image-push, image-push-dockerhub and the first read of each apt attempt do)", .{name});
        }
        if (job == .object and job.object.contains("continue-on-error")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must not set continue-on-error: a red stage stops the release", .{name});
        }
        // The environment: exactly the jobs that read RELEASE_BOT_* declare `release` (restricted to main; the key
        // lives only there), and no other job declares any environment: every gate is automated.
        const env = c.get(job, "environment");
        if (mentionsAny(job, &bot_names)) {
            if (!c.isStr(env, release_environment)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} reads RELEASE_BOT_* so it must declare `environment: {s}`, got {s}", .{ name, release_environment, try c.inspect(a, env) });
            }
        } else if (isAptOidc(name)) {
            // The role's trust names this environment, and its variables (the role, the bucket, the distribution, the host) live in it.
            if (!c.isStr(env, apt_publish_environment)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} holds the publish role so it must declare `environment: {s}`, got {s}", .{ name, apt_publish_environment, try c.inspect(a, env) });
            }
        } else if (isAptIndex(name)) {
            if (!c.isStr(env, apt_signing_environment)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} holds the signing key so it must declare `environment: {s}`, got {s}", .{ name, apt_signing_environment, try c.inspect(a, env) });
            }
        } else if (job == .object and job.object.contains("environment")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must not use an environment: only the jobs that read RELEASE_BOT_* (tag, tap, bump) declare `{s}`", .{ name, release_environment });
        }
    }

    // The order.
    for (needs) |n| {
        const job = c.get(jv, n.job) orelse continue;
        const have_needs = try c.arrayOf(a, c.get(job, "needs"));
        for (n.needs) |w| {
            if (!c.containsStr(have_needs, w)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} must need {s}", .{ n.job, w });
            }
        }
    }
    // Each stage that calls another workflow calls the right one.
    const calls = [_][2][]const u8{
        .{ "beta", "./.github/workflows/ci.yml" },
        .{ "lint", "./.github/workflows/lint.yml" },
        .{ "beta-macos", "./.github/workflows/farm-macos.yml" },
        .{ "build", "./.github/workflows/release-build.yml" },
        .{ "beta-user", "./.github/workflows/release-beta-user.yml" },
        .{ "image", "./.github/workflows/release-image.yml" },
    };
    for (calls) |cl| {
        const job = c.get(jv, cl[0]) orelse continue;
        if (!c.isStr(c.get(job, "uses"), cl[1])) try c.problem(a, out, prefix ++ "release.yml: {s} must call {s}", .{ cl[0], cl[1] });
    }

    // The data flow: the planned version is what is built and user-tested; the candidate is tagged
    // (told the version and the commit) and then released as the tag's version.
    const planned = "${{ needs.plan.outputs.version }}";
    for ([_][]const u8{ "build", "beta-user", "image" }) |name| {
        const job = c.get(jv, name) orelse continue;
        if (!c.isStr(c.get(c.get(job, "with"), "version"), planned)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must be given version: {s} (the candidate has the planned version), got {s}", .{ name, planned, try c.inspect(a, c.get(c.get(job, "with"), "version")) });
        }
    }
    if (c.get(jv, "plan")) |plan| {
        if (!c.isStr(c.get(c.get(plan, "outputs"), "version"), "${{ steps.plan.outputs.version }}")) {
            try c.problem(a, out, prefix ++ "release.yml: plan must output version: ${{{{ steps.plan.outputs.version }}}}", .{});
        }
        if (!c.isStr(c.get(c.get(plan, "outputs"), "complete"), "${{ steps.plan.outputs.complete }}")) {
            try c.problem(a, out, prefix ++ "release.yml: plan must output complete: ${{{{ steps.plan.outputs.complete }}}} (build and beta-user are skipped on it)", .{});
        }
        const run = stepRunContaining(plan, " plan --sha") orelse "";
        if (std.mem.indexOf(u8, run, " --held-dir \"$RUNNER_TEMP/held\"") == null) try c.problem(a, out, prefix ++ "release.yml: plan must pass --held-dir \"$RUNNER_TEMP/held\" (without it the plan does not ask whether the release is complete)", .{});
    }
    if (c.get(jv, "tag")) |tag| {
        const run = stepRunContaining(tag, "--expect-version") orelse stepRunContaining(tag, " tag --sha") orelse "";
        if (std.mem.indexOf(u8, run, " tag --sha \"$GITHUB_SHA\"") == null) try c.problem(a, out, prefix ++ "release.yml: tag must tag the pushed commit: `tag --sha \"$GITHUB_SHA\"`", .{});
        if (std.mem.indexOf(u8, run, "--expect-version \"$PLANNED\"") == null) try c.problem(a, out, prefix ++ "release.yml: tag must pass --expect-version \"$PLANNED\" (the version that was built and tested)", .{});
        if (!envIs(tag, "PLANNED", planned)) try c.problem(a, out, prefix ++ "release.yml: tag must set PLANNED to {s}", .{planned});
        if (!c.isStr(c.get(c.get(tag, "outputs"), "version"), "${{ steps.tag.outputs.version }}")) try c.problem(a, out, prefix ++ "release.yml: tag must output version: ${{{{ steps.tag.outputs.version }}}}", .{});
    }
    const tag_version = "${{ needs.tag.outputs.version }}";
    // verify runs before the tag exists, so it checks the planned version; publish and bump use the tag's.
    if (c.get(jv, "verify")) |job| {
        if (!envIs(job, "VERSION", planned)) try c.problem(a, out, prefix ++ "release.yml: verify must set VERSION to {s} (it runs before the tag exists)", .{planned});
    }
    for ([_][]const u8{ "publish", "tap", "bump", "image-push", "image-push-dockerhub" }) |name| {
        const job = c.get(jv, name) orelse continue;
        if (!envIs(job, "VERSION", tag_version)) try c.problem(a, out, prefix ++ "release.yml: {s} must set VERSION to {s}", .{ name, tag_version });
    }
    if (c.get(jv, "publish")) |publish| {
        const got = try downloaded(a, publish);
        if (!c.eqlList(got, &.{ "verified-assets", "notes-pin" })) {
            try c.problem(a, out, prefix ++ "release.yml: publish must download exactly the artifacts verified-assets and notes-pin, got {s}", .{try c.inspectList(a, got)});
        }
    }
    // No job uploads an artifact that attest's `release-*` download (the build's per-target artifacts) would
    // match: a re-run of all jobs would merge the stale upload into dist and wedge the run.
    for (jobs) |name| {
        const job = c.get(jv, name) orelse continue;
        for (try uploadedNames(a, job)) |up| {
            if (std.mem.startsWith(u8, up, "release-")) {
                try c.problem(a, out, prefix ++ "release.yml: {s} uploads the artifact {s}, which attest's download pattern release-* would also match (a re-run would merge it into dist); name it otherwise", .{ name, up });
            }
        }
    }
    if (c.get(jv, "attest")) |attest| {
        try attestDebProblems(a, attest, out);
        const up = try uploadedNames(a, attest);
        if (!c.eqlList(up, &.{"signed-assets"})) try c.problem(a, out, prefix ++ "release.yml: attest must upload exactly the artifact signed-assets, got {s}", .{try c.inspectList(a, up)});
    }
    if (c.get(jv, "verify")) |verify| {
        const up = try uploadedNames(a, verify);
        if (!c.eqlList(up, &.{ "notes-pin", "verified-assets" })) try c.problem(a, out, prefix ++ "release.yml: verify must upload exactly the artifacts notes-pin and verified-assets, got {s}", .{try c.inspectList(a, up)});
        // The signatures are pinned to the event of this run (push for a release, workflow_dispatch for a dry run).
        const run = stepRunContaining(verify, "verify-dir") orelse "";
        if (std.mem.indexOf(u8, run, " --trigger \"$GITHUB_EVENT_NAME\"") == null) try c.problem(a, out, prefix ++ "release.yml: verify must pass --trigger \"$GITHUB_EVENT_NAME\" to verify-dir (the signatures carry the event of the run that made them)", .{});
        const got = try downloaded(a, verify);
        if (!c.eqlList(got, &.{"signed-assets"})) try c.problem(a, out, prefix ++ "release.yml: verify must download exactly the artifact signed-assets, got {s}", .{try c.inspectList(a, got)});
        if (stepRunContaining(verify, "verify-dir") == null) try c.problem(a, out, prefix ++ "release.yml: verify must run cut_release verify-dir", .{});
        if (!usesAction(verify, "sigstore/cosign-installer@")) try c.problem(a, out, prefix ++ "release.yml: verify needs cosign (sigstore/cosign-installer) to check the signatures", .{});
        if (usesAction(verify, "sigstore/cosign-installer@") and !cosignReleasePinned(verify)) try c.problem(a, out, prefix ++ "release.yml: verify installs cosign without `cosign-release: " ++ cosign_release ++ "` (the retry of the trusted-root fetch reads that release's stderr)", .{});
    }
    if (c.get(jv, "attest")) |attest| {
        if (stepRunContaining(attest, "release\" sign dist") == null) try c.problem(a, out, prefix ++ "release.yml: attest must sign the files (`release sign dist`)", .{});
        if (!usesAction(attest, "sigstore/cosign-installer@")) try c.problem(a, out, prefix ++ "release.yml: attest needs cosign (sigstore/cosign-installer) to sign", .{});
        if (usesAction(attest, "sigstore/cosign-installer@") and !cosignReleasePinned(attest)) try c.problem(a, out, prefix ++ "release.yml: attest installs cosign without `cosign-release: " ++ cosign_release ++ "` (the retry of the trusted-root fetch reads that release's stderr)", .{});
        // The tarballs attested are the tarballs the user beta passed.
        const tested_at = stepIndexRunContaining(attest, "release\" tested ");
        const sums_at = stepIndexRunContaining(attest, "release\" sums ");
        if (tested_at == null or !std.mem.eql(u8, stepRunContaining(attest, "release\" tested ").?, "\"$RUNNER_TEMP/release\" tested dist tested")) {
            try c.problem(a, out, prefix ++ "release.yml: attest must run exactly `\"$RUNNER_TEMP/release\" tested dist tested` (the files to attest are the files the user beta recorded)", .{});
        } else if (sums_at == null or tested_at.? > sums_at.?) {
            try c.problem(a, out, prefix ++ "release.yml: attest must check the tested records before it writes SHA256SUMS", .{});
        }
        const steps = c.get(attest, "steps");
        var got_records = false;
        if (steps != null and steps.? == .array) {
            for (steps.?.array.items) |st| {
                const u = c.str(c.get(st, "uses")) orelse continue;
                if (!std.mem.startsWith(u8, u, "actions/download-artifact@")) continue;
                const w = c.get(st, "with");
                if (c.isStr(c.get(w, "pattern"), "tested-*") and c.isStr(c.get(w, "path"), "tested") and c.truthy(c.get(w, "merge-multiple"))) got_records = true;
            }
        }
        if (!got_records) try c.problem(a, out, prefix ++ "release.yml: attest must download the records (pattern tested-*, path tested, merge-multiple) of the user beta", .{});
    }
    try bumpProblems(a, doc, out);
    try aptProblems(a, doc, out);
    try tapProblems(a, doc, out);
    try imagePushProblems(a, jv, out);
    try dockerHubProblems(a, doc, out);
    try ghcrOnlyProblems(a, doc, out);
}

/// The action that mints an App token: used in `bump` and `tag` alone, one step each, both of the release bot App.
pub const app_action = "actions/create-github-app-token";

/// What `bump` runs: the tool, with the version the tag took, the pushed commit, and no token (it is in the
/// environment of the step). The internal repository and its submodule are spelled out.
pub const bump_run = "\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" bump-internal --version \"$VERSION\" --sha \"$GITHUB_SHA\" --internal-repo komira-ai/komira-internal --submodule mopm --workdir \"$RUNNER_TEMP/bump\"";

/// What `tap` runs: the tool, with the version the tag took, the formula rendered by `render_run`, and no token (it is in the
/// environment of the step). The tap repository and the formula are spelled out.
pub const tap_run = "\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" tap --version \"$VERSION\" --formula-file \"$RUNNER_TEMP/tap/mopm.rb\" --tap-repo komira-ai/homebrew-tap --formula mopm --workdir \"$RUNNER_TEMP/tap-clone\"";

/// What `tap` renders the formula with: `channels formula` from the verified SHA256SUMS, without the version line (--no-explicit-version: brew audit --strict refuses it as redundant with the url), the
/// release url of this repository (--repo) and the three targets the SHA256SUMS holds. The tap's guard (.github/guard/guard.js of
/// komira-ai/homebrew-tap) accepts the renderer's exact output only, so these are the flags its template expects: the desc, homepage
/// and license are free text there, the url base is not, and the version line must be absent. tests/drivers/channels_cli_test.zig runs this line.
pub const render_run = "\"$RUNNER_TEMP/channels\" formula --sums dist/SHA256SUMS --name mopm --version \"$VERSION\" --desc \"Package manager for Mojo\" --homepage \"https://mopm.dev\" --license \"Apache-2.0\" --repo \"$GITHUB_REPOSITORY\" --no-explicit-version --out \"$RUNNER_TEMP/tap/mopm.rb\"";

/// What `tag` runs: the tool, told the commit and the planned version, and no token (it is in the environment).
pub const tag_run = "\"$RUNNER_TEMP/cut_release\" --repo \"$GITHUB_REPOSITORY\" tag --sha \"$GITHUB_SHA\" --expect-version \"$PLANNED\" --out \"$GITHUB_OUTPUT\"";

/// A job that mints the installation token of a GitHub App, and what is held of it.
const TokenJob = struct {
    job: []const u8,
    /// The `id:` of the token step (and so the `steps.<id>.` of its output).
    id: []const u8,
    /// Whose App, as the messages say it ("the release bot's App token").
    who: []const u8,
    /// Anything that names this App's token besides the action: its variable and secret, the step's output.
    needles: []const []const u8,
    /// The inputs of the token step, exactly.
    want: []const [2][]const u8,
    /// A `run:` containing this is the step that runs the tool; it must equal `run`.
    marker: []const u8,
    run: []const u8,
    gh_token: []const u8,
    /// What the job's write is, for the message about its permissions.
    note: []const u8,
};

const token_jobs = [_]TokenJob{
    .{
        .job = "tap",
        .id = "tapapp",
        .who = "release bot",
        .needles = &.{"steps.tapapp."},
        .want = &.{
            .{ "app-id", "${{ vars.RELEASE_BOT_APP_ID }}" },
            .{ "private-key", "${{ secrets.RELEASE_BOT_PRIVATE_KEY }}" },
            .{ "owner", "komira-ai" },
            .{ "repositories", "homebrew-tap" },
            // The token carries these two scopes and no other: the pull request is the write, the guard of the tap decides.
            .{ "permission-contents", "write" },
            .{ "permission-pull-requests", "write" },
        },
        .marker = " tap --version",
        .run = tap_run,
        .gh_token = "${{ steps.tapapp.outputs.token }}",
        .note = "its write is on the tap repository, through the App token",
    },
    .{
        .job = "bump",
        .id = "app",
        .who = "release bot",
        .needles = &.{"steps.app."},
        .want = &.{
            .{ "app-id", "${{ vars.RELEASE_BOT_APP_ID }}" },
            .{ "private-key", "${{ secrets.RELEASE_BOT_PRIVATE_KEY }}" },
            .{ "owner", "komira-ai" },
            .{ "repositories", "komira-internal" },
            // The token carries these two scopes and no other, not everything the App holds on the repository.
            .{ "permission-contents", "write" },
            .{ "permission-pull-requests", "write" },
        },
        .marker = "bump-internal",
        .run = bump_run,
        .gh_token = "${{ steps.app.outputs.token }}",
        .note = "its write is on the internal repository, through the App token",
    },
    .{
        .job = "tag",
        .id = "tagapp",
        .who = "release bot",
        .needles = &.{"steps.tagapp."},
        .want = &.{
            .{ "app-id", "${{ vars.RELEASE_BOT_APP_ID }}" },
            .{ "private-key", "${{ secrets.RELEASE_BOT_PRIVATE_KEY }}" },
            .{ "owner", "komira-ai" },
            .{ "repositories", "mopm" },
            // The tag ruleset admits this App alone; the token carries contents write and nothing else.
            .{ "permission-contents", "write" },
        },
        .marker = " tag --sha",
        .run = tag_run,
        .gh_token = "${{ steps.tagapp.outputs.token }}",
        .note = "the tag is written through the release bot's App token, the only creator the tag ruleset admits",
    },
};

/// The App's variable and secret (`RELEASE_BOT_APP_ID`, `RELEASE_BOT_PRIVATE_KEY`): named by the token steps of
/// `tag`, `tap` and `bump` and nowhere else. hygiene.zig allows the secret exactly three times.
const bot_names = [_][]const u8{"RELEASE_BOT"};
/// The environment of the jobs that read `bot_names`: restricted to main, it holds the key (RELEASING.md).
const release_environment = "release";

fn mentionsAny(v: Value, needles: []const []const u8) bool {
    for (needles) |n| {
        if (mentions(v, n)) return true;
    }
    return false;
}

/// Does a string, key or value anywhere in `v` hold `needle`?
fn mentions(v: Value, needle: []const u8) bool {
    switch (v) {
        .string => |s| return std.mem.indexOf(u8, s, needle) != null,
        .array => |arr| {
            for (arr.items) |x| {
                if (mentions(x, needle)) return true;
            }
            return false;
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                if (std.mem.indexOf(u8, e.key_ptr.*, needle) != null or mentions(e.value_ptr.*, needle)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Does `v` name any App token: the action, the App's variable or secret, or the output of a token step?
fn mentionsApp(v: Value) bool {
    if (mentions(v, "create-github-app-token") or mentionsAny(v, &bot_names)) return true;
    for (token_jobs) |t| {
        if (mentionsAny(v, t.needles)) return true;
    }
    return false;
}

/// `uses` is `<action>@<40 hex digits>`.
fn usesPinned(u: []const u8, action: []const u8) bool {
    if (!std.mem.startsWith(u8, u, action) or u.len != action.len + 41 or u[action.len] != '@') return false;
    for (u[action.len + 1 ..]) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    }
    return true;
}

/// The three jobs that mint a token of the App komira-release-bot, `tag`, `tap` and `bump`, each with ONE token step.
/// None writes through its own GITHUB_TOKEN here (`contents: read`): `tag` creates the tag with a token for
/// this repository alone (contents write; the tag ruleset admits only the App), `tap` opens the pull request on
/// homebrew-tap with a token for that repository alone and `bump` the one on komira-internal with a token for that
/// repository alone (contents and pull-requests write each). Each token is
/// minted after the tool is built, by a pinned action, handed to the one step that runs the tool (as GH_TOKEN,
/// never an argument), and named nowhere else; no other job, nor the workflow's own keys, names an App token;
/// and nothing needs `tap` or `bump`, so that a failed one goes red without un-releasing or stopping anything.
fn bumpProblems(a: Allocator, doc: Value, out: *Out) !void {
    const jv = c.get(doc, "jobs");
    // Only tag, tap and bump may name a token: not another job, nor the workflow's own keys.
    if (doc == .object) {
        var it = doc.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "jobs")) continue;
            if (mentionsApp(e.value_ptr.*)) try c.problem(a, out, prefix ++ "release.yml: {s} names the release bot's App token; only the tag, tap and bump jobs may use it", .{e.key_ptr.*});
        }
    }
    for (jobs) |name| {
        const job = c.get(jv, name) orelse continue;
        var minter = false;
        for (token_jobs) |t| {
            if (std.mem.eql(u8, name, t.job)) minter = true;
        }
        if (!minter and mentionsApp(job)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} names the release bot's App token (create-github-app-token, RELEASE_BOT_*, steps.app, steps.tagapp, steps.tapapp): only the tag, tap and bump jobs may use it, each in its own token step", .{name});
        }
        // Each token is used in its own job: bump never names tag's output, tag never names bump's.
        for (token_jobs) |t| {
            if (!std.mem.eql(u8, name, t.job) and mentionsAny(job, t.needles)) {
                try c.problem(a, out, prefix ++ "release.yml: {s} names the token of {s} (steps.{s}): a token is used only in its own job", .{ name, t.job, t.id });
            }
        }
        if (c.containsStr(try c.arrayOf(a, c.get(job, "needs")), "bump")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must not need bump: a failed bump goes red and changes nothing else (it does not un-release)", .{name});
        }
        if (c.containsStr(try c.arrayOf(a, c.get(job, "needs")), "tap")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} must not need tap: a failed tap goes red and changes nothing else (it does not un-release)", .{name});
        }
    }
    // The key is named by exactly the token steps (tag, tap, bump): hygiene.zig removes exactly that many references and flags the rest.
    const key_refs = countIn(doc, "RELEASE_BOT_PRIVATE_KEY");
    if (key_refs != token_jobs.len) {
        try c.problem(a, out, prefix ++ "release.yml: RELEASE_BOT_PRIVATE_KEY is named {d} times, expected exactly {d} (the token step of tag, tap and bump)", .{ key_refs, token_jobs.len });
    }
    for (token_jobs) |t| try tokenJobProblems(a, jv, t, out);
}

/// How many times a string, key or value anywhere in `v` holds `needle`.
fn countIn(v: Value, needle: []const u8) usize {
    var n: usize = 0;
    switch (v) {
        .string => |s| n += std.mem.count(u8, s, needle),
        .array => |arr| {
            for (arr.items) |x| n += countIn(x, needle);
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| n += std.mem.count(u8, e.key_ptr.*, needle) + countIn(e.value_ptr.*, needle);
        },
        else => {},
    }
    return n;
}

/// `tap`: the formula is rendered from the SHA256SUMS that verify checked (the artifact verified-assets, nothing else), with
/// exactly `render_run`, by a renderer built before the token exists, and the render step sets the version the tag took.
fn tapProblems(a: Allocator, doc: Value, out: *Out) !void {
    const tap = c.get(c.get(doc, "jobs"), "tap") orelse return;
    const got = try downloaded(a, tap);
    if (!c.eqlList(got, &.{"verified-assets"})) {
        try c.problem(a, out, prefix ++ "release.yml: tap must download exactly the artifact verified-assets (the SHA256SUMS verify checked), got {s}", .{try c.inspectList(a, got)});
    }
    const render_at = stepIndexRunContaining(tap, "formula --sums");
    if (render_at == null) {
        try c.problem(a, out, prefix ++ "release.yml: tap must render the formula with `channels formula --sums`", .{});
    } else {
        const run = stepRunContaining(tap, "formula --sums") orelse "";
        if (!std.mem.eql(u8, run, render_run)) {
            try c.problem(a, out, prefix ++ "release.yml: tap must render the formula with exactly `{s}` (the flags the tap's guard expects), got `{s}`", .{ render_run, run });
        }
        const steps = c.get(tap, "steps").?.array.items;
        if (!c.isStr(c.get(c.get(steps[render_at.?], "env"), "VERSION"), "${{ needs.tag.outputs.version }}")) {
            try c.problem(a, out, prefix ++ "release.yml: tap: the render step must set VERSION to ${{{{ needs.tag.outputs.version }}}}", .{});
        }
        // The step that runs the tool takes the version the tag took (the render step above is another step, so the generic
        // "some step sets VERSION" rule alone would pass with only one of them right).
        if (stepIndexRunContaining(tap, " tap --version")) |ti| {
            if (!c.isStr(c.get(c.get(steps[ti], "env"), "VERSION"), "${{ needs.tag.outputs.version }}")) {
                try c.problem(a, out, prefix ++ "release.yml: tap: the step that runs the tool must set VERSION to ${{{{ needs.tag.outputs.version }}}}", .{});
            }
        }
        const build_at = stepIndexRunContaining(tap, "zig build-exe tools/channels/main.zig");
        if (build_at == null or build_at.? > render_at.?) {
            try c.problem(a, out, prefix ++ "release.yml: tap: build the renderer (zig build-exe tools/channels/main.zig) before the step that renders", .{});
        }
        if (stepIndexUsing(tap, "actions/create-github-app-token")) |app_at| {
            if (render_at.? > app_at) try c.problem(a, out, prefix ++ "release.yml: tap: render the formula before the token step, so that nothing but the tool runs with the token", .{});
        }
    }
}

fn tokenJobProblems(a: Allocator, jv: ?Value, t: TokenJob, out: *Out) !void {
    const bump = c.get(jv, t.job) orelse return;
    const jn = t.job;

    // Read-only here: contents: read and nothing else.
    const perms = c.get(bump, "permissions");
    const pk = c.keys(perms);
    if (perms == null or perms.? != .object or pk.len != 1 or !c.isStr(c.get(perms, "contents"), "read")) {
        try c.problem(a, out, prefix ++ "release.yml: {s}: permissions must be exactly contents: read ({s}), got {s}", .{ jn, t.note, try c.inspect(a, perms) });
    }

    const steps = c.get(bump, "steps");
    if (steps == null or steps.? != .array) return try c.problem(a, out, prefix ++ "release.yml: {s} has no steps", .{jn});
    const items = steps.?.array.items;

    var app_at: ?usize = null;
    var apps: usize = 0;
    var run_at: ?usize = null;
    var build_at: ?usize = null;
    for (items, 0..) |st, i| {
        if (c.str(c.get(st, "uses"))) |u| {
            if (std.mem.indexOf(u8, u, "create-github-app-token") != null) {
                apps += 1;
                app_at = i;
                if (!usesPinned(u, app_action)) try c.problem(a, out, prefix ++ "release.yml: {s} must use {s}@<full commit sha>, got {s}", .{ jn, app_action, u });
            }
        }
        if (c.str(c.get(st, "run"))) |r| {
            if (std.mem.indexOf(u8, r, t.marker) != null and run_at == null) run_at = i;
            if (std.mem.indexOf(u8, r, "zig build-exe tools/cut_release.zig") != null and build_at == null) build_at = i;
        }
    }
    if (apps != 1) {
        try c.problem(a, out, prefix ++ "release.yml: {s} must mint the token with exactly one {s} step, has {d}", .{ jn, app_action, apps });
    }
    if (app_at) |at| {
        const st = items[at];
        const w = c.get(st, "with");
        for (t.want) |wv| {
            if (!c.isStr(c.get(w, wv[0]), wv[1])) try c.problem(a, out, prefix ++ "release.yml: {s}: the token step must set {s}: {s} (the token is for one repository and the scopes named, no more), got {s}", .{ jn, wv[0], wv[1], try c.inspect(a, c.get(w, wv[0])) });
        }
        if (c.keys(w).len != t.want.len) try c.problem(a, out, prefix ++ "release.yml: {s}: the token step takes exactly the inputs {s}, got {s}", .{ jn, try wantNames(a, t), try c.inspectList(a, c.keys(w)) });
        if (!c.isStr(c.get(st, "id"), t.id)) try c.problem(a, out, prefix ++ "release.yml: {s}: the token step must have id: {s}", .{ jn, t.id });
    }
    if (run_at == null) {
        try c.problem(a, out, prefix ++ "release.yml: {s} must run the tool step containing `{s}`", .{ jn, t.marker });
        return;
    }
    const ri = run_at.?;
    const run = c.str(c.get(items[ri], "run")) orelse "";
    if (!std.mem.eql(u8, run, t.run)) {
        try c.problem(a, out, prefix ++ "release.yml: {s} must run exactly `{s}` (the token is in the environment, never an argument), got `{s}`", .{ jn, t.run, run });
    }
    if (!envIs(bump, "GH_TOKEN", t.gh_token) or !c.isStr(c.get(c.get(items[ri], "env"), "GH_TOKEN"), t.gh_token)) {
        try c.problem(a, out, prefix ++ "release.yml: {s}: the step that runs the tool must set GH_TOKEN to {s}", .{ jn, t.gh_token });
    }
    if (ri != items.len - 1) try c.problem(a, out, prefix ++ "release.yml: {s}: the step that runs the tool must be the last (nothing else may run with the token)", .{jn});
    // The tool is built before the token exists, and the token is minted right before it is used.
    if (build_at == null or (app_at != null and build_at.? > app_at.?)) {
        try c.problem(a, out, prefix ++ "release.yml: {s}: build the tool (zig build-exe tools/cut_release.zig) before the token step, so that no build runs beside the token", .{jn});
    }
    if (app_at != null and app_at.? > ri) try c.problem(a, out, prefix ++ "release.yml: {s}: the token step must come before the step that runs the tool", .{jn});
    // No other step may take the token.
    for (items, 0..) |st, i| {
        if (i == ri or (app_at != null and i == app_at.?)) continue;
        if (mentionsApp(st)) try c.problem(a, out, prefix ++ "release.yml: {s} step {d} names the App token; only the token step and the step that runs the tool may", .{ jn, i });
    }
}

fn wantNames(a: Allocator, t: TokenJob) ![]const u8 {
    var s = std.ArrayList(u8).init(a);
    for (t.want, 0..) |w, i| {
        if (i != 0) try s.appendSlice(", ");
        try s.appendSlice(w[0]);
    }
    return s.items;
}

/// `publish` creates the release of the EXISTING tag: the tool passes `--verify-tag` to `gh release create`, which
/// then refuses to create a tag (the job holds contents: write, and the tag ruleset admits the App alone), and no
/// other call of the tool creates a release. `src` is tools/cut_release.zig.
pub fn publishToolProblems(a: Allocator, src: []const u8, out: *Out) !void {
    const create = "\"release\", \"create\"";
    const at = std.mem.indexOf(u8, src, create) orelse return c.problem(a, out, prefix ++ "tools/cut_release.zig: publish no longer calls `gh release create`", .{});
    if (std.mem.indexOfPos(u8, src, at + 1, create) != null) try c.problem(a, out, prefix ++ "tools/cut_release.zig: more than one `gh release create` call; the one in publish carries --verify-tag", .{});
    const end = std.mem.indexOfPos(u8, src, at, "gh.must(") orelse src.len;
    if (std.mem.indexOf(u8, src[at..end], "\"--verify-tag\"") == null) {
        try c.problem(a, out, prefix ++ "tools/cut_release.zig: `gh release create` must be given --verify-tag, so that it can never create a tag", .{});
    }
}

/// The `run:` of the first step of `job` that contains `needle`.
fn stepRunContaining(job: Value, needle: []const u8) ?[]const u8 {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items) |st| {
        const run = c.str(c.get(st, "run")) orelse continue;
        if (std.mem.indexOf(u8, run, needle) != null) return run;
    }
    return null;
}

/// The index of the first step of `job` whose `run:` contains `needle`.
fn stepIndexRunContaining(job: Value, needle: []const u8) ?usize {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items, 0..) |st, i| {
        const run = c.str(c.get(st, "run")) orelse continue;
        if (std.mem.indexOf(u8, run, needle) != null) return i;
    }
    return null;
}

/// The index of the first step of `job` that uses an action starting with `prefix_text`.
fn stepIndexUsing(job: Value, prefix_text: []const u8) ?usize {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items, 0..) |st, i| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (std.mem.startsWith(u8, u, prefix_text)) return i;
    }
    return null;
}

/// Does `line` hold the words `words` (space-separated, in this order) as whole words?
fn hasWords(line: []const u8, words: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, words)) |at| {
        const before = at == 0 or line[at - 1] == ' ';
        const end = at + words.len;
        const after = end == line.len or line[end] == ' ';
        if (before and after) return true;
        from = at + 1;
    }
    return false;
}

/// Does some step of `job` use an action starting with `prefix_text`?
/// The cosign that the release installs. The retry of the trusted-root fetch in tools/cut_release.zig reads that release's stderr, so every install names it.
const cosign_release = "v3.0.6";

/// Every cosign-installer step of `job` has `with.cosign-release` equal to `cosign_release`.
fn cosignReleasePinned(job: Value) bool {
    const steps = c.get(job, "steps") orelse return false;
    if (steps != .array) return false;
    for (steps.array.items) |st| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (!std.mem.startsWith(u8, u, "sigstore/cosign-installer@")) continue;
        const given = c.str(c.get(c.get(st, "with") orelse return false, "cosign-release")) orelse return false;
        if (!std.mem.eql(u8, given, cosign_release)) return false;
    }
    return true;
}

fn usesAction(job: Value, prefix_text: []const u8) bool {
    const steps = c.get(job, "steps") orelse return false;
    if (steps != .array) return false;
    for (steps.array.items) |st| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (std.mem.startsWith(u8, u, prefix_text)) return true;
    }
    return false;
}

/// Some step of `job` sets `env.<name>` to `value`.
fn envIs(job: Value, name: []const u8, value: []const u8) bool {
    const steps = c.get(job, "steps") orelse return false;
    if (steps != .array) return false;
    for (steps.array.items) |st| {
        if (c.isStr(c.get(c.get(st, "env"), name), value)) return true;
    }
    return false;
}

/// The `name:` of every actions/download-artifact step of `job`, in order.
fn downloaded(a: Allocator, job: Value) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(a);
    const steps = c.get(job, "steps") orelse return out.items;
    if (steps != .array) return out.items;
    for (steps.array.items) |st| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (!std.mem.startsWith(u8, u, "actions/download-artifact@")) continue;
        try out.append(c.str(c.get(c.get(st, "with"), "name")) orelse "(a pattern, not a name)");
    }
    return out.items;
}

/// The `name:` of every actions/upload-artifact step of `job`, in order.
fn uploadedNames(a: Allocator, job: Value) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(a);
    const steps = c.get(job, "steps") orelse return out.items;
    if (steps != .array) return out.items;
    for (steps.array.items) |st| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (!std.mem.startsWith(u8, u, "actions/upload-artifact@")) continue;
        try out.append(c.str(c.get(c.get(st, "with"), "name")) orelse "(no name)");
    }
    return out.items;
}

/// What differs between release-beta-user.yml and its rules, one line each: the matrix holds exactly
/// the three platforms and none can be skipped, optional or allowed to fail, the candidate comes from
/// the build's artifact, and the walk is the driver run with the version.
pub fn userBetaProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "release-beta-user.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    const on = try c.onKeys(a, doc);
    if (!c.eqlList(on, &.{"workflow_call"})) try c.problem(a, out, prefix ++ f ++ "runs on {s}, not exactly workflow_call", .{try c.inspectList(a, on)});
    const jv = c.get(doc, "jobs");
    const names = c.keys(jv);
    if (!c.eqlList(names, &.{"user"})) {
        try c.problem(a, out, prefix ++ f ++ "jobs are {s}, expected exactly user", .{try c.inspectList(a, names)});
        return;
    }
    const job = c.get(jv, "user").?;
    for ([_][]const u8{ "if", "continue-on-error", "environment" }) |k| {
        if (job == .object and job.object.contains(k)) try c.problem(a, out, prefix ++ f ++ "user must not set {s}: every platform leg is required", .{k});
    }
    const matrix = c.get(c.get(job, "strategy"), "matrix");
    for (c.keys(matrix)) |k| {
        if (!std.mem.eql(u8, k, "include")) try c.problem(a, out, prefix ++ f ++ "the matrix has the key {s}; only include (the three legs) is allowed, so no leg can be excluded or added", .{k});
    }
    const include = c.get(matrix, "include");
    const items: []const Value = if (include != null and include.? == .array) include.?.array.items else &.{};
    if (items.len != user_legs.len) try c.problem(a, out, prefix ++ f ++ "the matrix has {d} legs, expected exactly {d}", .{ items.len, user_legs.len });
    for (user_legs) |leg| {
        var found = false;
        for (items) |it| {
            if (c.isStr(c.get(it, "target"), leg[0]) and c.isStr(c.get(it, "os"), leg[1])) found = true;
        }
        if (!found) try c.problem(a, out, prefix ++ f ++ "the matrix lacks the leg {s} on {s}", .{ leg[0], leg[1] });
    }
    if (!c.isStr(c.get(job, "runs-on"), "${{ matrix.os }}")) try c.problem(a, out, prefix ++ f ++ "user must run on ${{{{ matrix.os }}}}", .{});

    const steps = c.get(job, "steps");
    if (steps == null or steps.? != .array) return c.problem(a, out, prefix ++ f ++ "user has no steps", .{});
    for (steps.?.array.items, 0..) |st, i| {
        for ([_][]const u8{ "if", "continue-on-error" }) |k| {
            if (st == .object and st.object.contains(k)) try c.problem(a, out, prefix ++ f ++ "step {d} must not set {s}: no step of a leg may be skipped or allowed to fail", .{ i, k });
        }
    }
    // The candidate is the build's artifact for this leg, not a rebuild.
    const got = try downloaded(a, job);
    if (!c.eqlList(got, &.{"release-${{ matrix.target }}"})) try c.problem(a, out, prefix ++ f ++ "user must download exactly the build's artifact release-${{{{ matrix.target }}}}, got {s}", .{try c.inspectList(a, got)});
    const walk = stepRunContaining(job, "user_beta\" ") orelse "";
    if (walk.len == 0) try c.problem(a, out, prefix ++ f ++ "user must run the walk (tests/drivers/user_beta.zig)", .{});
    for ([_][]const u8{ "--version \"$VERSION\"", "--tarball \"" ++ candidate_tarball ++ "\"", "--install-sh site/static/install.sh", "--fake-registry", "--mojo-env " ++ user_mojo_env, "--zig zig", "--native-fixture tests/e2e/natws/shimlib", "--ci" }) |need| {
        if (walk.len != 0 and !hasWords(walk, need)) try c.problem(a, out, prefix ++ f ++ "the walk must be given {s}", .{need});
    }
    // The Mojo environment is made by the candidate itself (`mopm sync --locked` in tests/mojo_env), before the walk; pixi is not used.
    const env_at = stepIndexRunContaining(job, " sync --locked");
    if (env_at == null or !std.mem.eql(u8, stepRunContaining(job, " sync --locked").?, "\"" ++ candidate_binary ++ "\" sync --locked") or
        !c.isStr(c.get(steps.?.array.items[env_at.?], "working-directory"), user_mojo_dir))
    {
        try c.problem(a, out, prefix ++ f ++ "user must make the Mojo environment with exactly `\"" ++ candidate_binary ++ "\" sync --locked` and working-directory " ++ user_mojo_dir, .{});
    } else if (stepIndexRunContaining(job, "user_beta\" ")) |at| {
        if (env_at.? > at) try c.problem(a, out, prefix ++ f ++ "user must make the Mojo environment before the walk", .{});
    }
    for (steps.?.array.items) |st| {
        const run = c.str(c.get(st, "run")) orelse "";
        if (std.mem.indexOf(u8, run, "pixi") != null) try c.problem(a, out, prefix ++ f ++ "no step may use pixi: the candidate's sync installs the toolchain", .{});
    }
    if (walk.len != 0 and std.mem.indexOf(u8, walk, "--pixi") != null) try c.problem(a, out, prefix ++ f ++ "the walk must not be given --pixi (sync does not use pixi)", .{});
    // The walk is the candidate binary (not a `mopm` found on PATH), and nothing on its line can swallow its exit status.
    if (walk.len != 0 and !std.mem.startsWith(u8, walk, "\"$RUNNER_TEMP/user_beta\" \"" ++ candidate_binary ++ "\" ")) {
        try c.problem(a, out, prefix ++ f ++ "the walk's first argument must be the candidate binary \"" ++ candidate_binary ++ "\"", .{});
    }
    if (walk.len != 0) {
        for ([_][]const u8{ "|", ";", "&", "\n", "`", "$(" }) |bad| {
            if (std.mem.indexOf(u8, std.mem.trimRight(u8, walk, "\n"), bad) != null) {
                try c.problem(a, out, prefix ++ f ++ "the walk's line must not contain {s} (no `|| true`, no pipe, no chain: nothing may hide its exit status)", .{if (std.mem.eql(u8, bad, "\n")) "a newline" else bad});
            }
        }
    }
    if (stepRunContaining(job, "zig build-exe tests/drivers/user_beta.zig") == null) try c.problem(a, out, prefix ++ f ++ "user must build tests/drivers/user_beta.zig", .{});
    // What passed is what is recorded: attest compares the files it attests with these records.
    const walk_at = stepIndexRunContaining(job, "user_beta\" ");
    const record_at = stepIndexRunContaining(job, "release\" record ");
    if (stepRunContaining(job, "zig build-exe tools/release.zig") == null) try c.problem(a, out, prefix ++ f ++ "user must build tools/release.zig (it records the tested tarball)", .{});
    if (record_at == null or !std.mem.eql(u8, stepRunContaining(job, "release\" record ").?, "\"$RUNNER_TEMP/release\" record \"" ++ candidate_tarball ++ "\" \"$RUNNER_TEMP/tested\"")) {
        try c.problem(a, out, prefix ++ f ++ "user must run exactly `\"$RUNNER_TEMP/release\" record \"" ++ candidate_tarball ++ "\" \"$RUNNER_TEMP/tested\"` (the sha256 of the tarball the walk passed)", .{});
    } else if (walk_at == null or record_at.? < walk_at.?) {
        try c.problem(a, out, prefix ++ f ++ "user must record the tarball after the walk passed, not before", .{});
    }
    const up_at = stepIndexUsing(job, "actions/upload-artifact@");
    if (up_at == null or !std.mem.eql(u8, c.str(c.get(c.get(steps.?.array.items[up_at.?], "with"), "name")) orelse "", "tested-${{ matrix.target }}") or !std.mem.eql(u8, c.str(c.get(c.get(steps.?.array.items[up_at.?], "with"), "path")) orelse "", "${{ runner.temp }}/tested/")) {
        try c.problem(a, out, prefix ++ f ++ "user must upload the record as the artifact tested-${{{{ matrix.target }}}} from ${{{{ runner.temp }}}}/tested/", .{});
    } else if (record_at == null or up_at.? < record_at.?) {
        try c.problem(a, out, prefix ++ f ++ "user must upload the record after making it", .{});
    }
    if (c.get(job, "permissions")) |p| {
        if (p == .object) {
            for (p.object.values()) |v| if (!c.isStr(v, "read")) try c.problem(a, out, prefix ++ f ++ "user holds a permission other than read", .{});
        } else try c.problem(a, out, prefix ++ f ++ "permissions must be a read-only mapping", .{});
    }
}

// ---- the container image ------------------------------------------------------------------------
//
// `image` (release-image.yml, before the tag) builds ghcr.io/komira-ai/mopm from the verified files and tests it with no network;
// `image-push` (after publish) pushes those archives, byte for byte, and `image-push-dockerhub` (after image-push) copies them to
// Docker Hub. Nothing else in release.yml or release-image.yml may push to a registry, nothing but the copy needs image-push, and
// nothing needs the copy.

/// What `image-push` runs: the push tool, with the version the tag took, the two archives the image stage uploaded (by the names
/// release-image.yml gives them), and no token on the line (GH_TOKEN, the job token, is in the environment of the step).
pub const image_push_run = "\"$RUNNER_TEMP/image_push\" --version \"$VERSION\" --repository ghcr.io/komira-ai/mopm --repo \"$GITHUB_REPOSITORY\" --username \"$GITHUB_ACTOR\" --archive \"images/mopm-image-$VERSION-amd64.tar\" --archive \"images/mopm-image-$VERSION-arm64.tar\" --work \"$RUNNER_TEMP/image\" --summary \"$GITHUB_STEP_SUMMARY\"";

/// What `image-push-dockerhub` runs: the same tool and archives, Docker Hub's sign-in (`--auth docker-hub`, the token
/// DOCKERHUB_TOKEN in the environment of the step, the organization's name as the username), and ghcr.io's version tag as what it
/// copies (`--same-as`), which must serve this image index before anything is pushed.
pub const image_push_dockerhub_run = "\"$RUNNER_TEMP/image_push\" --auth docker-hub --version \"$VERSION\" --repository docker.io/komira/mopm --same-as ghcr.io/komira-ai/mopm --repo \"$GITHUB_REPOSITORY\" --username komira --archive \"images/mopm-image-$VERSION-amd64.tar\" --archive \"images/mopm-image-$VERSION-arm64.tar\" --work \"$RUNNER_TEMP/image\" --summary \"$GITHUB_STEP_SUMMARY\"";

/// How the push step of `image-push-dockerhub` is given Docker Hub's token: this environment variable, from this secret.
pub const dockerhub_token_env = "DOCKERHUB_TOKEN";
pub const dockerhub_token_ref = "${{ secrets.DOCKERHUB_TOKEN }}";

/// The artifacts of the image stage, one per architecture: what image-push and image-push-dockerhub download.
pub const image_artifacts = [_][]const u8{ "image-amd64", "image-arm64" };

/// The image legs of release-image.yml: (arch, the release target whose tarball it holds, runner). Every one is required.
pub const image_legs = [_][3][]const u8{
    .{ "amd64", "linux-x86_64", "ubuntu-24.04" },
    .{ "arm64", "linux-aarch64", "ubuntu-24.04-arm" },
};

/// Words of a `run:` that put an image in a registry: the docker and buildx pushes, a skopeo copy (to docker://), a crane or
/// oras push, and the push tool. Only image-push and image-push-dockerhub may run one.
const registry_pushes = [_][]const u8{ "docker push", "docker image push", "docker manifest push", "buildx imagetools", "--push", "push=true", "type=registry", "skopeo copy", "crane ", "oras push", "image_push" };

/// The jobs that may run a registry push: the push to ghcr.io and its copy on Docker Hub.
const image_pushers = [_][]const u8{ "image-push", "image-push-dockerhub" };

/// The registry push `run` holds, if any.
fn registryPush(run: []const u8) ?[]const u8 {
    for (registry_pushes) |p| {
        if (std.mem.indexOf(u8, run, p) != null) return p;
    }
    return null;
}

/// release.yml's side of the image: nothing but image-push and image-push-dockerhub pushes to a registry, nothing but
/// image-push-dockerhub needs image-push, nothing needs image-push-dockerhub (dockerHubProblems holds that job), and image-push
/// pushes exactly the image stage's archives with the job token (never a secret) and the version the tag took.
fn imagePushProblems(a: Allocator, jv: ?Value, out: *Out) !void {
    for (c.keys(jv)) |name| {
        const job = c.get(jv, name).?;
        const job_needs = try c.arrayOf(a, c.get(job, "needs"));
        if (c.containsStr(job_needs, "image-push") and !std.mem.eql(u8, name, "image-push-dockerhub")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} needs image-push; nothing but image-push-dockerhub may (a failed push un-releases nothing and is re-run alone)", .{name});
        }
        if (c.containsStr(job_needs, "image-push-dockerhub")) {
            try c.problem(a, out, prefix ++ "release.yml: {s} needs image-push-dockerhub; nothing may (a failed copy on Docker Hub un-releases nothing and is re-run alone)", .{name});
        }
        if (inList(&image_pushers, name)) continue;
        const steps = c.get(job, "steps") orelse continue;
        if (steps != .array) continue;
        for (steps.array.items, 0..) |st, i| {
            if (registryPush(c.str(c.get(st, "run")) orelse "")) |p| {
                try c.problem(a, out, prefix ++ "release.yml: {s} step {d} pushes to a registry ({s}); only image-push and image-push-dockerhub may, after publish", .{ name, i, p });
            }
        }
    }
    const job = c.get(jv, "image-push") orelse return;
    if (mentions(job, "secrets.")) try c.problem(a, out, prefix ++ "release.yml: image-push names a secret; it pushes with the job token (github.token) alone", .{});
    const got = try downloaded(a, job);
    if (!c.eqlList(got, &image_artifacts)) try c.problem(a, out, prefix ++ "release.yml: image-push must download exactly the artifacts image-amd64 and image-arm64 (the images the image stage tested), got {s}", .{try c.inspectList(a, got)});
    const run_at = stepIndexRunContaining(job, "image_push\" ");
    if (run_at == null or !std.mem.eql(u8, stepRunContaining(job, "image_push\" ").?, image_push_run)) {
        try c.problem(a, out, prefix ++ "release.yml: image-push must run exactly `" ++ image_push_run ++ "`", .{});
    } else {
        const st = c.get(job, "steps").?.array.items[run_at.?];
        if (!c.isStr(c.get(c.get(st, "env"), "GH_TOKEN"), "${{ github.token }}")) try c.problem(a, out, prefix ++ "release.yml: image-push must give the push step GH_TOKEN: ${{{{ github.token }}}} (the job token, which holds packages: write)", .{});
        const steps = c.get(job, "steps").?.array.items;
        if (run_at.? + 1 != steps.len) try c.problem(a, out, prefix ++ "release.yml: image-push must push in its last step (the token is given to nothing after it)", .{});
        for (steps[0..run_at.?], 0..) |other, i| {
            if (mentions(other, "GH_TOKEN") or mentions(other, "github.token")) try c.problem(a, out, prefix ++ "release.yml: image-push step {d} is given the token; only the push step is", .{i});
        }
    }
    if (stepRunContaining(job, "zig build-exe tools/image_push.zig") == null) try c.problem(a, out, prefix ++ "release.yml: image-push must build tools/image_push.zig", .{});
}

/// `image-push-dockerhub`, the copy of the image on Docker Hub: the same archives (no rebuild) with the same tool, exactly
/// `image_push_dockerhub_run` in its last step; Docker Hub's token named exactly once in the workflow, as `DOCKERHUB_TOKEN:
/// ${{ secrets.DOCKERHUB_TOKEN }}` in the environment of that step (never on the command line, never in another step or job, never
/// at the workflow's or the job's level); the job token there as GH_TOKEN for the release list, and in no earlier step.
fn dockerHubProblems(a: Allocator, doc: Value, out: *Out) !void {
    const refs = countIn(doc, "DOCKERHUB");
    const jv = c.get(doc, "jobs");
    const job = c.get(jv, "image-push-dockerhub") orelse {
        if (refs != 0) try c.problem(a, out, prefix ++ "release.yml: names DOCKERHUB {d} times with no image-push-dockerhub job", .{refs});
        return;
    };
    // The secret's name appears twice: the variable of the push step and the secret it is set from.
    if (refs != 2 or countIn(job, "DOCKERHUB") != 2) try c.problem(a, out, prefix ++ "release.yml: DOCKERHUB is named {d} times in the workflow, {d} in image-push-dockerhub; expected exactly `{s}: {s}` in its push step and nowhere else", .{ refs, countIn(job, "DOCKERHUB"), dockerhub_token_env, dockerhub_token_ref });
    if (countIn(job, "secrets.") != 1) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub names {d} secrets; it reads Docker Hub's token alone, once", .{countIn(job, "secrets.")});
    const got = try downloaded(a, job);
    if (!c.eqlList(got, &image_artifacts)) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must download exactly the artifacts image-amd64 and image-arm64 (the images the image stage tested, the bytes image-push pushed), got {s}", .{try c.inspectList(a, got)});
    if (stepRunContaining(job, "zig build-exe tools/image_push.zig") == null) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must build tools/image_push.zig", .{});
    const run_at = stepIndexRunContaining(job, "image_push\" ") orelse {
        try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must run exactly `" ++ image_push_dockerhub_run ++ "`", .{});
        return;
    };
    if (!std.mem.eql(u8, stepRunContaining(job, "image_push\" ").?, image_push_dockerhub_run)) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must run exactly `" ++ image_push_dockerhub_run ++ "`", .{});
    const steps = c.get(job, "steps").?.array.items;
    const st = steps[run_at];
    if (!c.isStr(c.get(c.get(st, "env"), dockerhub_token_env), dockerhub_token_ref)) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must give the push step {s}: {s} (as an environment variable, never an argument)", .{ dockerhub_token_env, dockerhub_token_ref });
    if (!c.isStr(c.get(c.get(st, "env"), "GH_TOKEN"), "${{ github.token }}")) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must give the push step GH_TOKEN: ${{{{ github.token }}}} (the release list that decides latest)", .{});
    if (run_at + 1 != steps.len) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub must push in its last step (the token is given to nothing after it)", .{});
    for (steps[0..run_at], 0..) |other, i| {
        if (mentions(other, "GH_TOKEN") or mentions(other, "github.token")) try c.problem(a, out, prefix ++ "release.yml: image-push-dockerhub step {d} is given the token; only the push step is", .{i});
    }
}

/// What no part of release.yml names: Docker Hub's token (`DOCKERHUB_TOKEN`, so `secrets.DOCKERHUB_TOKEN` and any other
/// spelling of that secret) and the registry `docker.io`. The image is pushed to ghcr.io/komira-ai/mopm alone.
const not_in_release = [_][]const u8{ "DOCKERHUB_TOKEN", "docker.io" };

/// release.yml pushes the image to one registry, ghcr.io: no job (its `env`, `if`, `with` and every other key), no step and
/// nothing at the workflow's level reads Docker Hub's token or names docker.io. One line per place and word.
fn ghcrOnlyProblems(a: Allocator, doc: Value, out: *Out) !void {
    for (c.keys(doc)) |key| {
        if (std.mem.eql(u8, key, "jobs")) continue;
        for (not_in_release) |word| {
            if (mentions(c.get(doc, key).?, word)) try c.problem(a, out, prefix ++ "release.yml: the workflow's {s} names {s}; the image is pushed to ghcr.io alone", .{ key, word });
        }
    }
    const jv = c.get(doc, "jobs");
    for (c.keys(jv)) |name| {
        const job = c.get(jv, name).?;
        for (c.keys(job)) |key| {
            if (std.mem.eql(u8, key, "steps")) continue;
            for (not_in_release) |word| {
                if (mentions(c.get(job, key).?, word)) try c.problem(a, out, prefix ++ "release.yml: {s} names {s} in its {s}; the image is pushed to ghcr.io alone", .{ name, word, key });
            }
        }
        const steps = c.get(job, "steps") orelse continue;
        if (steps != .array) continue;
        for (steps.array.items, 0..) |st, i| {
            for (not_in_release) |word| {
                if (mentions(st, word)) try c.problem(a, out, prefix ++ "release.yml: {s} step {d} names {s}; the image is pushed to ghcr.io alone", .{ name, i, word });
            }
        }
    }
}

/// What differs between release-image.yml and its rules, one line each: called only by release.yml, one job of exactly the
/// two linux legs, none skipped, optional or allowed to fail; it reads only verify's verified-assets and checks their
/// SHA256SUMS before the build; the binary comes from the tarball of the leg; the smoke test runs before the upload; it
/// uploads exactly image-<arch>; it reads only and pushes nothing.
pub fn imageProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "release-image.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    const on = try c.onKeys(a, doc);
    if (!c.eqlList(on, &.{"workflow_call"})) try c.problem(a, out, prefix ++ f ++ "runs on {s}, not exactly workflow_call", .{try c.inspectList(a, on)});
    const jv = c.get(doc, "jobs");
    const names = c.keys(jv);
    if (!c.eqlList(names, &.{"image"})) {
        try c.problem(a, out, prefix ++ f ++ "jobs are {s}, expected exactly image", .{try c.inspectList(a, names)});
        return;
    }
    const job = c.get(jv, "image").?;
    for ([_][]const u8{ "if", "continue-on-error", "environment" }) |k| {
        if (job == .object and job.object.contains(k)) try c.problem(a, out, prefix ++ f ++ "image must not set {s}: every architecture is required", .{k});
    }
    for ([_]?Value{ c.get(doc, "permissions"), c.get(job, "permissions") }) |p| {
        const perms = p orelse continue;
        if (perms != .object or c.keys(perms).len != 1 or !c.isStr(c.get(perms, "contents"), "read")) try c.problem(a, out, prefix ++ f ++ "permissions must be exactly contents: read, got {s}", .{try c.inspect(a, perms)});
    }
    const fail_fast = c.get(c.get(job, "strategy"), "fail-fast");
    if (fail_fast == null or fail_fast.? != .bool or fail_fast.?.bool) try c.problem(a, out, prefix ++ f ++ "image must set fail-fast: false (each leg reports for itself)", .{});
    const matrix = c.get(c.get(job, "strategy"), "matrix");
    for (c.keys(matrix)) |k| {
        if (!std.mem.eql(u8, k, "include")) try c.problem(a, out, prefix ++ f ++ "the matrix has the key {s}; only include (the two legs) is allowed, so no leg can be excluded or added", .{k});
    }
    const include = c.get(matrix, "include");
    const items: []const Value = if (include != null and include.? == .array) include.?.array.items else &.{};
    if (items.len != image_legs.len) try c.problem(a, out, prefix ++ f ++ "the matrix has {d} legs, expected exactly {d}", .{ items.len, image_legs.len });
    for (image_legs) |leg| {
        var found = false;
        for (items) |it| {
            if (c.isStr(c.get(it, "arch"), leg[0]) and c.isStr(c.get(it, "target"), leg[1]) and c.isStr(c.get(it, "os"), leg[2])) found = true;
        }
        if (!found) try c.problem(a, out, prefix ++ f ++ "the matrix lacks the leg {s} ({s}) on {s}", .{ leg[0], leg[1], leg[2] });
    }
    if (!c.isStr(c.get(job, "runs-on"), "${{ matrix.os }}")) try c.problem(a, out, prefix ++ f ++ "image must run on ${{{{ matrix.os }}}}", .{});

    const steps = c.get(job, "steps");
    if (steps == null or steps.? != .array) return c.problem(a, out, prefix ++ f ++ "image has no steps", .{});
    for (steps.?.array.items, 0..) |st, i| {
        for ([_][]const u8{ "if", "continue-on-error" }) |k| {
            if (st == .object and st.object.contains(k)) try c.problem(a, out, prefix ++ f ++ "step {d} must not set {s}: no step of a leg may be skipped or allowed to fail", .{ i, k });
        }
        if (registryPush(c.str(c.get(st, "run")) orelse "")) |p| try c.problem(a, out, prefix ++ f ++ "step {d} pushes to a registry ({s}); only release.yml's image-push and image-push-dockerhub may, after publish", .{ i, p });
    }
    const got = try downloaded(a, job);
    if (!c.eqlList(got, &.{"verified-assets"})) try c.problem(a, out, prefix ++ f ++ "image must download exactly the artifact verified-assets (the files verify checked), got {s}", .{try c.inspectList(a, got)});
    const sums_at = stepIndexRunContaining(job, "sha256sum --check");
    const sums = stepRunning(job, "sha256sum --check");
    if (sums == null or !c.isStr(c.get(sums.?, "run"), "sha256sum --check --strict SHA256SUMS") or !c.isStr(c.get(sums.?, "working-directory"), "dist")) {
        try c.problem(a, out, prefix ++ f ++ "image must run exactly `sha256sum --check --strict SHA256SUMS` in working-directory dist", .{});
    }
    const unpack = "tar -xzf \"dist/mopm-$VERSION-$TARGET.tar.gz\" -C packaging/image --strip-components=1 \"mopm-$VERSION-$TARGET/mopm\"";
    const unpack_at = stepIndexRunContaining(job, "tar -xzf");
    if (unpack_at == null or !std.mem.eql(u8, stepRunContaining(job, "tar -xzf").?, unpack)) {
        try c.problem(a, out, prefix ++ f ++ "image must take the binary from the leg's verified tarball with exactly `" ++ unpack ++ "`", .{});
    } else if (sums_at == null or sums_at.? > unpack_at.?) {
        try c.problem(a, out, prefix ++ f ++ "image must check SHA256SUMS before it unpacks the tarball", .{});
    }
    const build_at = stepIndexRunContaining(job, "docker buildx build");
    if (build_at == null) {
        try c.problem(a, out, prefix ++ f ++ "image must build with docker buildx build", .{});
    } else if (unpack_at == null or unpack_at.? > build_at.?) {
        try c.problem(a, out, prefix ++ f ++ "image must unpack the verified binary before the build", .{});
    }
    const smoke = "\"$RUNNER_TEMP/image_smoke\" --image \"mopm-image:$VERSION-$ARCH\" --version \"$VERSION\" --revision \"$GITHUB_SHA\" --tarball \"dist/mopm-$VERSION-$TARGET.tar.gz\" --lessons tutorial/lessons --scaffold src/core/scaffold.zig";
    const smoke_at = stepIndexRunContaining(job, "image_smoke\" ");
    if (smoke_at == null or !std.mem.eql(u8, stepRunContaining(job, "image_smoke\" ").?, smoke)) {
        try c.problem(a, out, prefix ++ f ++ "image must run exactly `" ++ smoke ++ "` (tests/drivers/image_smoke.zig)", .{});
    } else if (build_at == null or build_at.? > smoke_at.?) {
        try c.problem(a, out, prefix ++ f ++ "image must run the smoke test after the build", .{});
    }
    const up = try uploadedNames(a, job);
    const up_at = stepIndexUsing(job, "actions/upload-artifact@");
    if (!c.eqlList(up, &.{"image-${{ matrix.arch }}"})) {
        try c.problem(a, out, prefix ++ f ++ "image must upload exactly the artifact image-${{{{ matrix.arch }}}}, got {s}", .{try c.inspectList(a, up)});
    } else if (smoke_at == null or up_at.? < smoke_at.?) {
        try c.problem(a, out, prefix ++ f ++ "image must upload the image after the smoke test passed, not before", .{});
    }
}

// ---- the .deb wiring --------------------------------------------------------------------------
//
// The .debs cross three workflow files: release-build.yml makes one per linux leg (from the binary inside the tarball),
// release.yml attests and uploads them with the tarballs (release-build.yml also lints them with lintian, in the leg that built them). Each hop is a
// path or a name; a typo in one drops the .deb from the release without any step going red, so each is pinned here.

/// The non-empty trimmed lines of a block scalar.
fn lineList(a: Allocator, text: []const u8) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \r\t");
        if (t.len != 0) try out.append(t);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.items;
}

/// `with.<key>` of the first step of `job` that uses an action starting with `prefix_text`.
fn stepWith(job: Value, prefix_text: []const u8, key: []const u8) ?[]const u8 {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items) |st| {
        const u = c.str(c.get(st, "uses")) orelse continue;
        if (std.mem.startsWith(u8, u, prefix_text)) return c.str(c.get(c.get(st, "with"), key));
    }
    return null;
}

/// The step of `job` whose `run:` contains `needle`.
fn stepRunning(job: Value, needle: []const u8) ?Value {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items) |st| {
        const run = c.str(c.get(st, "run")) orelse continue;
        if (std.mem.indexOf(u8, run, needle) != null) return st;
    }
    return null;
}

/// `list` holds exactly the lines `want` (order does not matter); otherwise one problem naming `what`.
fn exactLines(a: Allocator, out: *Out, what: []const u8, have: ?[]const u8, want: []const []const u8) !void {
    const sorted = try a.dupe([]const u8, want);
    std.mem.sort([]const u8, sorted, {}, lessThan);
    const got = try lineList(a, have orelse "");
    if (!c.eqlList(got, sorted)) try c.problem(a, out, prefix ++ "{s} lists {s}, expected exactly {s}", .{ what, try c.inspectList(a, got), try c.inspectList(a, sorted) });
}

/// The .deb wiring of release.yml's `attest` job: the build provenance covers the two .debs with the four tarballs and
/// SHA256SUMS, and the signed-assets artifact that verify downloads carries them. Called by `problems`.
fn attestDebProblems(a: Allocator, attest: Value, out: *Out) !void {
    try exactLines(a, out, "release.yml: attest's build provenance subject-path", stepWith(attest, "actions/attest-build-provenance@", "subject-path"), &.{ "dist/mopm-*.tar.gz", "dist/mopm_*.deb", "dist/SHA256SUMS" });
    try exactLines(a, out, "release.yml: attest's signed-assets artifact path", stepWith(attest, "actions/upload-artifact@", "path"), &.{ "dist/mopm-*.tar.gz", "dist/mopm_*.deb", "dist/SHA256SUMS", "dist/*.sigstore.json" });
}

/// The lowest macOS the release binary runs on: the version in the macOS leg's Zig target and the limit of the minos check after it. It is what
/// the Zig 0.12.0 default for aarch64-macos was before the runner moved to macos-15, so the move did not raise it.
pub const macos_min = "11.7.1";

/// ci.yml, the macOS leg of `registry-build`: the build for the pinned target and the minos check of its output name the same version as the release leg, and the
/// check reads the file that build wrote.
pub fn ciMinosProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "ci.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    const job = c.get(c.get(doc, "jobs"), "registry-build") orelse return c.problem(a, out, prefix ++ f ++ "there is no registry-build job", .{});
    const step = stepRunning(job, "macho_minos.zig") orelse return c.problem(a, out, prefix ++ f ++ "registry-build has no step that runs tools/macho_minos.zig", .{});
    const run = c.str(c.get(step, "run")) orelse "";
    if (std.mem.indexOf(u8, run, "-Dtarget=aarch64-macos." ++ macos_min ++ " ") == null) {
        try c.problem(a, out, prefix ++ f ++ "registry-build must build for -Dtarget=aarch64-macos." ++ macos_min ++ ", the Zig target of the release leg", .{});
    }
    if (std.mem.indexOf(u8, run, "-p zig-pinned") == null or std.mem.indexOf(u8, run, "--max " ++ macos_min ++ " zig-pinned/bin/mopm") == null) {
        try c.problem(a, out, prefix ++ f ++ "registry-build must check zig-pinned/bin/mopm, the output of that build, with --max " ++ macos_min, .{});
    }
    if (!c.isStr(c.get(step, "if"), "runner.os == 'macOS'")) try c.problem(a, out, prefix ++ f ++ "the macOS minos step must run on the macOS leg (if: runner.os == 'macOS')", .{});
}

/// The repository variable that moves the macOS legs of ci.yml's unit tier to the farm's Mac workers (farm-macos.yml).
pub const macos_switch = "vars.MACOS_ON_FARM";

/// The jobs of ci.yml whose macOS leg the switch may drop: the checks the `macos-farm` targets of BUCK run on a Mac (the unit tests; the
/// CLI for the pinned target, started, and its Mach-O minimum). The beta tier's macOS legs have no farm counterpart.
pub const switched_jobs = [_][]const u8{ "test", "registry-build" };

/// The matrix of each switched job: Linux x86_64 alone on a pull request and a merge group; with the switch on, every platform but macOS;
/// otherwise all three.
pub const switched_os = "${{ fromJSON((github.event_name == 'pull_request' || github.event_name == 'merge_group') && '[\"ubuntu-24.04\"]' || " ++ macos_switch ++
    " == 'true' && '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\"]' || '[\"ubuntu-24.04\",\"ubuntu-24.04-arm\",\"macos-15\"]') }}";

/// ci.yml: the switch drops the macos-15 leg of `test` and `registry-build` and nothing else. Each of the two has exactly `switched_os`
/// (so the switch cannot drop Linux arm64, nor reach a pull request), and the switch is named nowhere else in the file (so no beta-tier
/// leg, which the farm does not run, is switched off with it).
pub fn ciSwitchProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "ci.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    for (switched_jobs) |name| {
        const job = c.get(c.get(doc, "jobs"), name) orelse {
            try c.problem(a, out, prefix ++ f ++ "there is no {s} job, whose macOS leg " ++ macos_switch ++ " moves to the farm", .{name});
            continue;
        };
        const os = c.get(c.get(c.get(job, "strategy"), "matrix"), "os");
        if (!c.isStr(os, switched_os)) {
            try c.problem(a, out, prefix ++ f ++ "{s}: matrix.os is {s}, expected exactly " ++ switched_os ++ " (Linux x86_64 on a pull request and a merge group; " ++ macos_switch ++ " true drops macos-15 and nothing else)", .{ name, try c.inspect(a, os) });
        }
    }
    const code = try c.nonCommentLines(a, text);
    const named = std.mem.count(u8, code, macos_switch);
    if (named != switched_jobs.len) {
        try c.problem(a, out, prefix ++ f ++ macos_switch ++ " is named {d} times outside comments, expected {d}: it may switch only the macOS legs of test and registry-build, which the farm's macos-farm targets run; the other macOS legs have no farm counterpart", .{ named, switched_jobs.len });
    }
}

/// The condition of farm-macos.yml's steps that build: every macOS variable is set.
const farm_configured = "vars.FARM_ADDRESS != '' && vars.FARM_DARWIN_ARM64_PROPERTIES != '' && vars.FARM_DARWIN_MACOS_HOSTS != ''";
/// Its negation, the condition of the two steps that say why nothing was built.
const farm_unconfigured = "vars.FARM_ADDRESS == '' || vars.FARM_DARWIN_ARM64_PROPERTIES == '' || vars.FARM_DARWIN_MACOS_HOSTS == ''";
pub const farm_skip_if = "${{ " ++ macos_switch ++ " != 'true' && (" ++ farm_unconfigured ++ ") }}";
pub const farm_refuse_if = "${{ " ++ macos_switch ++ " == 'true' && (" ++ farm_unconfigured ++ ") }}";
pub const farm_build_if = "${{ " ++ farm_configured ++ " }}";

/// farm-macos.yml, job `macos`: with the switch on, a run with the macOS workers not configured fails. The step that skips with a notice
/// has `farm_skip_if`, so it is never the outcome when ci.yml has dropped its macOS legs; a step with `farm_refuse_if` exits 1 and may not
/// continue on error; and the build runs whenever the workers are configured, whatever the switch says (`farm_build_if`), so the farm is
/// seen green before the switch is turned on.
pub fn farmMacosSwitchProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "farm-macos.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    const job = c.get(c.get(doc, "jobs"), "macos") orelse return c.problem(a, out, prefix ++ f ++ "there is no macos job", .{});
    if (stepRunning(job, "::notice title=farm-macos::")) |skip| {
        if (!c.isStr(c.get(skip, "if"), farm_skip_if)) {
            try c.problem(a, out, prefix ++ f ++ "the step that skips with a notice has if: {s}, expected " ++ farm_skip_if ++ " (never a green skip while " ++ macos_switch ++ " has dropped ci.yml's macOS legs)", .{try c.inspect(a, c.get(skip, "if"))});
        }
    } else try c.problem(a, out, prefix ++ f ++ "macos has no step that says, with a ::notice, why nothing was built", .{});
    if (stepRunning(job, "::error title=farm-macos::")) |refuse| {
        if (!c.isStr(c.get(refuse, "if"), farm_refuse_if)) {
            try c.problem(a, out, prefix ++ f ++ "the step that refuses has if: {s}, expected " ++ farm_refuse_if, .{try c.inspect(a, c.get(refuse, "if"))});
        }
        if (!std.mem.endsWith(u8, std.mem.trimRight(u8, c.str(c.get(refuse, "run")) orelse "", "\n "), "exit 1")) {
            try c.problem(a, out, prefix ++ f ++ "the step that refuses must end with exit 1", .{});
        }
        if (c.get(refuse, "continue-on-error") != null) try c.problem(a, out, prefix ++ f ++ "the step that refuses must not set continue-on-error", .{});
    } else try c.problem(a, out, prefix ++ f ++ "macos has no step that fails, with an ::error, when " ++ macos_switch ++ " is true and the macOS workers are not configured", .{});
    if (stepRunning(job, "buck2 build")) |build| {
        if (!c.isStr(c.get(build, "if"), farm_build_if)) {
            try c.problem(a, out, prefix ++ f ++ "the buck2 build step has if: {s}, expected " ++ farm_build_if ++ " (it runs whenever the macOS workers are configured, whatever " ++ macos_switch ++ " says)", .{try c.inspect(a, c.get(build, "if"))});
        }
    } else try c.problem(a, out, prefix ++ f ++ "macos has no buck2 build step", .{});
}

/// The package matrix of release-build.yml, exactly: the three release targets, each on its runner with its Zig target.
const deb_legs = [_]struct { target: []const u8, zig_target: []const u8, os: []const u8, deb_arch: []const u8 }{
    .{ .target = "linux-x86_64", .zig_target = "x86_64-linux-musl", .os = "ubuntu-24.04", .deb_arch = "amd64" },
    .{ .target = "linux-aarch64", .zig_target = "aarch64-linux-musl", .os = "ubuntu-24.04-arm", .deb_arch = "arm64" },
    .{ .target = "macos-arm64", .zig_target = "aarch64-macos." ++ macos_min, .os = "macos-15", .deb_arch = "" },
};

/// release-build.yml: the linux legs have the Debian architecture of their target (the others none), the .deb is made from
/// the binary inside the tarball of the same leg, the step runs for the legs that have an architecture only, and the .debs
/// are uploaded with the tarballs.
pub fn buildDebProblems(a: Allocator, text: []const u8, out: *Out) !void {
    const f = "release-build.yml: ";
    const doc = c.load(a, text) catch |err| return c.problem(a, out, prefix ++ f ++ "not readable as YAML: {s}", .{@errorName(err)});
    const job = c.get(c.get(doc, "jobs"), "package") orelse return c.problem(a, out, prefix ++ f ++ "there is no package job", .{});
    const include = c.get(c.get(c.get(job, "strategy"), "matrix"), "include");
    const items: []const Value = if (include != null and include.? == .array) include.?.array.items else &.{};
    for (c.keys(c.get(c.get(job, "strategy"), "matrix"))) |k| {
        if (!std.mem.eql(u8, k, "include")) try c.problem(a, out, prefix ++ f ++ "the package matrix has the key {s}; only include (the three release targets) is allowed, so no leg can be excluded or added", .{k});
    }
    if (items.len != deb_legs.len) try c.problem(a, out, prefix ++ f ++ "the package matrix has {d} legs, expected exactly the {d} release targets", .{ items.len, deb_legs.len });
    for (deb_legs) |leg| {
        var found = false;
        for (items) |it| {
            if (!c.isStr(c.get(it, "target"), leg.target)) continue;
            found = true;
            if (!c.isStr(c.get(it, "os"), leg.os) or !c.isStr(c.get(it, "zig_target"), leg.zig_target)) {
                try c.problem(a, out, prefix ++ f ++ "the package leg {s} must run on {s} and build {s}", .{ leg.target, leg.os, leg.zig_target });
            }
            if (!c.isStr(c.get(it, "deb_arch"), leg.deb_arch)) {
                try c.problem(a, out, prefix ++ f ++ "the package leg {s} has deb_arch {s}, expected \"{s}\"", .{ leg.target, try c.inspect(a, c.get(it, "deb_arch")), leg.deb_arch });
            }
        }
        if (!found) try c.problem(a, out, prefix ++ f ++ "the package matrix has no leg {s}", .{leg.target});
    }
    const minos = stepRunning(job, "macho_minos.zig") orelse return c.problem(a, out, prefix ++ f ++ "package has no step that runs tools/macho_minos.zig on the macOS binary of the tarball", .{});
    if (std.mem.indexOf(u8, c.str(c.get(minos, "run")) orelse "", "--max " ++ macos_min ++ " \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\"") == null) {
        try c.problem(a, out, prefix ++ f ++ "the macOS minos check must take --max " ++ macos_min ++ " and read \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\", the binary of the tarball, with the limit being the version of the macOS leg's Zig target", .{});
    }
    if (!c.isStr(c.get(minos, "if"), "matrix.target == 'macos-arm64'")) try c.problem(a, out, prefix ++ f ++ "the macOS minos check must run for the macos-arm64 leg only (if: matrix.target == 'macos-arm64')", .{});
    const step = stepRunning(job, "deb-package") orelse return c.problem(a, out, prefix ++ f ++ "package has no step that runs `channels deb-package`", .{});
    const run = c.str(c.get(step, "run")) orelse "";
    if (std.mem.indexOf(u8, run, "--binary \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\"") == null) {
        try c.problem(a, out, prefix ++ f ++ "deb-package must take --binary \"$RUNNER_TEMP/mopm-$VERSION-$TARGET/mopm\", the binary inside the tarball of this leg (so the .deb and the tarball hold the same bytes)", .{});
    }
    if (std.mem.indexOf(u8, run, "tar -xzf \"$RUNNER_TEMP/out/mopm-$VERSION-$TARGET.tar.gz\" -C \"$RUNNER_TEMP\" \"mopm-$VERSION-$TARGET/mopm\"") == null) {
        try c.problem(a, out, prefix ++ f ++ "the .deb step must first unpack mopm from this leg's tarball ($RUNNER_TEMP/out/mopm-$VERSION-$TARGET.tar.gz)", .{});
    }
    if (std.mem.indexOf(u8, run, "--arch \"$DEB_ARCH\"") == null) try c.problem(a, out, prefix ++ f ++ "deb-package must take --arch \"$DEB_ARCH\"", .{});
    if (std.mem.indexOf(u8, run, "--packaging packaging/deb") == null) try c.problem(a, out, prefix ++ f ++ "deb-package must take --packaging packaging/deb", .{});
    if (std.mem.indexOf(u8, run, "--out \"$RUNNER_TEMP/out/mopm_${VERSION}_${DEB_ARCH}.deb\"") == null) {
        try c.problem(a, out, prefix ++ f ++ "deb-package must write --out \"$RUNNER_TEMP/out/mopm_${{VERSION}}_${{DEB_ARCH}}.deb\" (the upload takes out/*.deb)", .{});
    }
    if (!c.isStr(c.get(c.get(step, "env"), "DEB_ARCH"), "${{ matrix.deb_arch }}")) try c.problem(a, out, prefix ++ f ++ "the .deb step must set DEB_ARCH to ${{{{ matrix.deb_arch }}}}", .{});
    if (!c.isStr(c.get(step, "if"), "matrix.deb_arch != ''")) try c.problem(a, out, prefix ++ f ++ "the .deb step must run only for the legs that have a deb_arch (if: matrix.deb_arch != '')", .{});
    const tool = stepRunning(job, "tools/channels/main.zig") orelse return c.problem(a, out, prefix ++ f ++ "package has no step that builds tools/channels/main.zig", .{});
    if (!c.isStr(c.get(tool, "if"), "matrix.deb_arch != ''")) try c.problem(a, out, prefix ++ f ++ "the channels build step must run only for the legs that have a deb_arch", .{});
    try exactLines(a, out, "release-build.yml: the artifact upload path", stepWith(job, "actions/upload-artifact@", "path"), &.{ "${{ runner.temp }}/out/*.tar.gz", "${{ runner.temp }}/out/*.deb" });
    if (!std.mem.eql(u8, stepWith(job, "actions/upload-artifact@", "if-no-files-found") orelse "", "error")) try c.problem(a, out, prefix ++ f ++ "the artifact upload must set if-no-files-found: error", .{});
    try lintianProblems(a, job, out);
}

/// The index of the first step of `job` whose `run:` contains `needle`.
fn stepIndexRunning(job: Value, needle: []const u8) ?usize {
    const steps = c.get(job, "steps") orelse return null;
    if (steps != .array) return null;
    for (steps.array.items, 0..) |st, i| {
        const run = c.str(c.get(st, "run")) orelse continue;
        if (std.mem.indexOf(u8, run, needle) != null) return i;
    }
    return null;
}

/// The lintian steps of release-build.yml's package job (the .debs are linted where they are built, on the linux legs only): the
/// tool is installed, and `lintian --fail-on error` runs over the .debs of `out/` after the step that made them and before the
/// upload, so an error tag fails the leg before a release carries the file, and nothing can tolerate its failure.
fn lintianProblems(a: Allocator, job: Value, out: *Out) !void {
    const f = "release-build.yml: ";
    const steps = c.get(job, "steps");
    const items: []const Value = if (steps != null and steps.? == .array) steps.?.array.items else &.{};
    const made_at = stepIndexRunning(job, "deb-package");
    const up_at = stepIndexUsing(job, "actions/upload-artifact@");
    const lint_at = stepIndexRunning(job, "lintian --fail-on error") orelse return c.problem(a, out, prefix ++ f ++ "package must run `lintian --fail-on error` (an error tag fails the leg)", .{});
    const lint = items[lint_at];
    const run = c.str(c.get(lint, "run")) orelse "";
    if (std.mem.indexOf(u8, run, "\"$RUNNER_TEMP\"/out/*.deb") == null) try c.problem(a, out, prefix ++ f ++ "lintian must lint \"$RUNNER_TEMP\"/out/*.deb, the .debs this leg built", .{});
    if (std.mem.indexOf(u8, run, "||") != null or c.truthy(c.get(lint, "continue-on-error")) or c.truthy(c.get(job, "continue-on-error"))) {
        try c.problem(a, out, prefix ++ f ++ "lintian must not be allowed to fail (no `||`, no continue-on-error)", .{});
    }
    if (!c.isStr(c.get(lint, "if"), "matrix.deb_arch != ''")) try c.problem(a, out, prefix ++ f ++ "the lintian step must run only for the legs that have a deb_arch (if: matrix.deb_arch != ''), the legs that built a .deb", .{});
    if (made_at == null or lint_at < made_at.?) try c.problem(a, out, prefix ++ f ++ "lintian must run after the step that makes the .deb (it needs the .debs it lints)", .{});
    if (up_at == null or up_at.? < lint_at) try c.problem(a, out, prefix ++ f ++ "lintian must run before the artifact upload (an error must stop the leg before the .deb is carried on)", .{});
    const install_at = stepIndexRunning(job, "apt-get install") orelse return c.problem(a, out, prefix ++ f ++ "package must install lintian (apt-get install ... lintian)", .{});
    if (std.mem.indexOf(u8, c.str(c.get(items[install_at], "run")) orelse "", "lintian") == null) try c.problem(a, out, prefix ++ f ++ "the apt-get install step must install lintian", .{});
    if (install_at > lint_at) try c.problem(a, out, prefix ++ f ++ "lintian must be installed before it runs", .{});
    if (!c.isStr(c.get(items[install_at], "if"), "matrix.deb_arch != ''")) try c.problem(a, out, prefix ++ f ++ "the lintian install must run only for the legs that have a deb_arch", .{});
}

// ---- the apt jobs ------------------------------------------------------------------------------------------------

/// The attempt (0, 1, 2) a read, index or write job belongs to.
fn aptAttempt(name: []const u8) usize {
    for (apt_read, 0..) |x, i| {
        if (std.mem.eql(u8, x, name)) return i;
    }
    for (apt_index, 0..) |x, i| {
        if (std.mem.eql(u8, x, name)) return i;
    }
    for (apt_write, 0..) |x, i| {
        if (std.mem.eql(u8, x, name)) return i;
    }
    return 0;
}

/// The suffix of the artifacts of an attempt: none for the first, `-2` and `-3` for the retries.
fn aptSuffix(a: Allocator, attempt: usize) ![]const u8 {
    if (attempt == 0) return "";
    return std.fmt.allocPrint(a, "-{d}", .{attempt + 1});
}

/// A step of `job` that runs `apt_publish <command> `.
fn toolStep(job: Value, command: []const u8) ?usize {
    var buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "apt_publish\" {s} ", .{command}) catch return null;
    return stepIndexRunContaining(job, needle);
}

/// Does a step run any command of the tool but the gate (the commands that read the settings, hold the key or reach the cloud)?
fn runsAptCommand(step: Value) bool {
    for ([_][]const u8{ "assume", "read", "index", "sign", "write" }) |cmd| {
        var buf: [64]u8 = undefined;
        const needle = std.fmt.bufPrint(&buf, "apt_publish\" {s} ", .{cmd}) catch continue;
        if (mentions(step, needle)) return true;
    }
    return false;
}

/// The rules of the apt jobs. The shared repository takes a write only from a role that a job can assume through OIDC, and the index only
/// signed with a key that lives in the environment `apt-signing`. So:
///   - **no job holds both**: the signing key (`APT_GPG_*`) is named by the apt-index jobs alone, which hold `contents: read` and no `id-token`; the
///     role (`APT_PUBLISH_*`, the OIDC exchange) by the apt-deploy jobs alone, which hold `id-token: write` (the only jobs but `attest` that do);
///   - each declares its environment: `apt-publish` (the role's trust and variables) or `apt-signing` (the key's secrets);
///   - **the fail-safe**: each has a step `gate` (`apt_publish gate`) after only the setup steps (checkout, Zig, the build), and every step after it carries
///     `if: steps.gate.outputs.enabled == 'true'`, so a job whose settings are not made does nothing, writes nothing and ends green; the index and
///     write jobs also need the jobs before them to have gone on (`READ_ENABLED`, `INDEX_SIGNED`);
///   - the data flow: read uploads the index it read, index downloads it and the verified .debs and uploads the signed index, write downloads that
///     and the .debs; the write of the last attempt carries `--last` and no other does;
///   - nothing waits for an apt job (a red one goes red alone, it un-releases nothing).
fn aptProblems(a: Allocator, doc: Value, out: *Out) !void {
    const jv = c.get(doc, "jobs");
    if (doc == .object) {
        var it = doc.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "jobs")) continue;
            if (mentions(e.value_ptr.*, "APT_GPG") or mentions(e.value_ptr.*, "APT_PUBLISH")) {
                try c.problem(a, out, prefix ++ "release.yml: {s} names the apt signing key or the publish role; only the apt jobs may, each its own", .{e.key_ptr.*});
            }
        }
    }
    for (jobs) |name| {
        const job = c.get(jv, name) orelse continue;
        const names_key = mentions(job, "APT_GPG");
        const names_role = mentions(job, "APT_PUBLISH") or mentions(job, "apt_publish\" assume ");
        const holds_id_token = c.isStr(c.get(c.get(job, "permissions"), "id-token"), "write");
        if (names_key and (names_role or holds_id_token)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} holds both the signing key (APT_GPG_*) and the cloud role (id-token, APT_PUBLISH_*, the OIDC exchange): no job may, so that a job that can sign cannot write and a job that can write cannot sign", .{name});
        }
        if (names_key and !isAptIndex(name)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} names the signing key (APT_GPG_*); only the apt-index jobs may", .{name});
        }
        if (names_role and !isAptOidc(name)) {
            try c.problem(a, out, prefix ++ "release.yml: {s} names the publish role (APT_PUBLISH_*, the OIDC exchange); only the apt-deploy jobs may", .{name});
        }
        if (!isApt(name)) {
            for (try c.arrayOf(a, c.get(job, "needs"))) |n| {
                if (isApt(n)) try c.problem(a, out, prefix ++ "release.yml: {s} must not need {s}: a failed apt job goes red alone and un-releases nothing", .{ name, n });
            }
        } else {
            try aptJobProblems(a, name, job, out);
        }
    }
}

fn aptJobProblems(a: Allocator, name: []const u8, job: Value, out: *Out) !void {
    const steps_v = c.get(job, "steps");
    if (steps_v == null or steps_v.? != .array) {
        try c.problem(a, out, prefix ++ "release.yml: {s}: has no steps", .{name});
        return;
    }
    const steps = steps_v.?.array.items;
    var gate_at: ?usize = null;
    for (steps, 0..) |st, i| {
        if (c.isStr(c.get(st, "id"), "gate")) {
            gate_at = i;
            break;
        }
    }
    const g = gate_at orelse {
        try c.problem(a, out, prefix ++ "release.yml: {s}: has no step with id `gate`: until the owner has made the settings the job must do nothing and end green", .{name});
        return;
    };
    const gate_run = c.str(c.get(steps[g], "run")) orelse "";
    if (std.mem.indexOf(u8, gate_run, "apt_publish\" gate ") == null) {
        try c.problem(a, out, prefix ++ "release.yml: {s}: the step `gate` must run `apt_publish gate`", .{name});
    }
    // Before the gate only the setup runs: nothing that reads a setting or a secret, holds the key or reaches the cloud.
    for (steps[0..g], 0..) |st, i| {
        if (mentions(st, "APT_GPG") or mentions(st, "secrets.") or mentions(st, "vars.") or runsAptCommand(st)) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: step {d} runs before the gate but reads a setting, a secret or the cloud", .{ name, i });
        }
    }
    // After the gate every step is gated.
    for (steps[g + 1 ..], g + 1..) |st, i| {
        if (!c.isStr(c.get(st, "if"), apt_gate_if)) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: step {d} after the gate must carry `if: {s}` (a job without its settings does nothing and ends green)", .{ name, i, apt_gate_if });
        }
    }

    const attempt = aptAttempt(name);
    const sfx = try aptSuffix(a, attempt);
    const read_name = apt_read[attempt];
    const index_name = apt_index[attempt];
    const current = try std.fmt.allocPrint(a, "apt-current{s}", .{sfx});
    const next = try std.fmt.allocPrint(a, "apt-next{s}", .{sfx});

    if (isAptOidc(name)) {
        for ([_][]const u8{ "--env APT_PUBLISH_ROLE_ARN", "--env APT_BUCKET", "--env APT_DISTRIBUTION_ID", "--env APT_HOSTNAME" }) |flag| {
            if (std.mem.indexOf(u8, gate_run, flag) == null) try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must check {s} (the four variables of the apt-publish environment)", .{ name, flag });
        }
        const assume_at = toolStep(job, "assume");
        if (assume_at == null or assume_at.? <= g) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: must assume the publish role (`apt_publish assume`, the OIDC exchange) in a step after its gate", .{name});
        }
        const is_read = inList(&apt_read, name);
        const cmd = if (is_read) "read" else "write";
        const cmd_at = toolStep(job, cmd);
        if (cmd_at == null or assume_at == null or cmd_at.? <= assume_at.?) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: must run `apt_publish {s}` after it assumed the role", .{ name, cmd });
        }
        if (is_read) {
            if (!c.isStr(c.get(c.get(job, "outputs"), "enabled"), "${{ steps.gate.outputs.enabled }}")) try c.problem(a, out, prefix ++ "release.yml: {s}: must output enabled: ${{{{ steps.gate.outputs.enabled }}}}", .{name});
            const up = try uploadedNames(a, job);
            if (!c.eqlList(up, &.{current})) try c.problem(a, out, prefix ++ "release.yml: {s}: must upload exactly the artifact {s}, got {s}", .{ name, current, try c.inspectList(a, up) });
        } else {
            if (!c.isStr(c.get(c.get(job, "outputs"), "conflict"), "${{ steps.write.outputs.conflict }}")) try c.problem(a, out, prefix ++ "release.yml: {s}: must output conflict: ${{{{ steps.write.outputs.conflict }}}} (the next attempt starts on it)", .{name});
            const got = try downloaded(a, job);
            if (!c.eqlList(got, &.{ next, "verified-assets" })) try c.problem(a, out, prefix ++ "release.yml: {s}: must download exactly the artifacts {s} and verified-assets, got {s}", .{ name, next, try c.inspectList(a, got) });
            const up = try uploadedNames(a, job);
            if (up.len != 0) try c.problem(a, out, prefix ++ "release.yml: {s}: must upload nothing, got {s}", .{ name, try c.inspectList(a, up) });
            const want_read = try std.fmt.allocPrint(a, "${{{{ needs.{s}.outputs.enabled }}}}", .{read_name});
            const want_signed = try std.fmt.allocPrint(a, "${{{{ needs.{s}.outputs.signed }}}}", .{index_name});
            if (!envIs(job, "READ_ENABLED", want_read) or !envIs(job, "INDEX_SIGNED", want_signed)) {
                try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must be given READ_ENABLED: {s} and INDEX_SIGNED: {s}", .{ name, want_read, want_signed });
            }
            for ([_][]const u8{ "--true READ_ENABLED", "--true INDEX_SIGNED" }) |flag| {
                if (std.mem.indexOf(u8, gate_run, flag) == null) try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must check {s}", .{ name, flag });
            }
            // The last attempt fails on a lost write; the others hand over to the next.
            const run = stepRunContaining(job, "apt_publish\" write ") orelse "";
            const has_last = std.mem.indexOf(u8, run, " --last") != null;
            if (has_last != (attempt == apt_write.len - 1)) {
                try c.problem(a, out, prefix ++ "release.yml: {s}: `--last` belongs to the write of the last attempt only (a lost write there fails, a lost write before it starts the next attempt)", .{name});
            }
        }
    } else {
        if (toolStep(job, "assume") != null or toolStep(job, "read") != null or toolStep(job, "write") != null) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: holds the signing key, so it must not assume a role, read or write the repository", .{name});
        }
        for ([_][]const u8{ "--true READ_ENABLED", "--true HAVE_KEY", "--env APT_GPG_FINGERPRINT" }) |flag| {
            if (std.mem.indexOf(u8, gate_run, flag) == null) try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must check {s}", .{ name, flag });
        }
        const want_read = try std.fmt.allocPrint(a, "${{{{ needs.{s}.outputs.enabled }}}}", .{read_name});
        if (!envIs(job, "READ_ENABLED", want_read)) try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must be given READ_ENABLED: {s}", .{ name, want_read });
        if (!envIs(job, "HAVE_KEY", "${{ secrets.APT_GPG_PRIVATE_KEY != '' }}")) try c.problem(a, out, prefix ++ "release.yml: {s}: the gate must be given HAVE_KEY: ${{{{ secrets.APT_GPG_PRIVATE_KEY != '' }}}} (the key itself is only in the signing step)", .{name});
        if (!c.isStr(c.get(c.get(job, "outputs"), "signed"), "${{ steps.sign.outputs.signed }}")) try c.problem(a, out, prefix ++ "release.yml: {s}: must output signed: ${{{{ steps.sign.outputs.signed }}}}", .{name});
        const merge_at = toolStep(job, "index");
        const sign_at = toolStep(job, "sign");
        if (merge_at == null or sign_at == null or merge_at.? >= sign_at.? or sign_at.? <= g) {
            try c.problem(a, out, prefix ++ "release.yml: {s}: must merge the index (`apt_publish index`) and then sign it (`apt_publish sign`), both after the gate", .{name});
        }
        const got = try downloaded(a, job);
        if (!c.eqlList(got, &.{ current, "verified-assets" })) try c.problem(a, out, prefix ++ "release.yml: {s}: must download exactly the artifacts {s} and verified-assets, got {s}", .{ name, current, try c.inspectList(a, got) });
        const up = try uploadedNames(a, job);
        if (!c.eqlList(up, &.{next})) try c.problem(a, out, prefix ++ "release.yml: {s}: must upload exactly the artifact {s}, got {s}", .{ name, next, try c.inspectList(a, up) });
    }
}

/// The puts of tools/apt_publish.zig, which `write` runs in the jobs that hold the role. The role's policy allows a PutObject below the product's
/// pool directory only with If-None-Match, and below dists/ only with If-Match or If-None-Match; the tool must make exactly those, and in the order
/// that never lists a file that is not there: the .debs, then the index (Packages before Release), then the invalidation. `src` is the tool.
pub fn aptToolProblems(a: Allocator, src: []const u8, out: *Out) !void {
    const f = prefix ++ "tools/apt_publish.zig: ";
    const pool_put = "deb_path, .{ \"--if-none-match\", \"*\" })";
    const index_put = "try std.fs.path.join(a, &.{ root, rel }), cond)";
    const cond = "if (tag == null or std.mem.eql(u8, tag.?, state.absent)) .{ \"--if-none-match\", \"*\" } else .{ \"--if-match\", tag.? }";
    const byhash_put = "state.byHashKey(a, rel, &hash)";
    const byhash_cond = "put(a, aws_exe, bucket, key, file_path, .{ \"--if-none-match\", \"*\" })";
    const pool_at = std.mem.indexOf(u8, src, pool_put);
    const index_at = std.mem.indexOf(u8, src, index_put);
    const byhash_at = std.mem.indexOf(u8, src, byhash_put);
    if (pool_at == null) try c.problem(a, out, f ++ "a .deb must be put with If-None-Match (a released .deb is never replaced; the role may not put to the pool otherwise)", .{});
    if (index_at == null) try c.problem(a, out, f ++ "every object of the index must be put with the condition `cond` (the role may not put to dists/ unconditionally)", .{});
    if (std.mem.indexOf(u8, src, cond) == null) {
        try c.problem(a, out, f ++ "the condition of an index put must be If-Match on the ETag that was read, or If-None-Match for an object that did not exist (and nothing else)", .{});
    }
    if (std.mem.count(u8, src, "\"put-object\"") != 1) try c.problem(a, out, f ++ "there must be exactly one put-object call, the one in `put`, which always carries a condition", .{});
    if (std.mem.indexOf(u8, src, "\"--body\", body, cond[0], cond[1] }") == null) try c.problem(a, out, f ++ "`put` must pass its condition to put-object", .{});
    if (std.mem.indexOf(u8, src, "\"get-object\"") == null) try c.problem(a, out, f ++ "the index must be read with s3api get-object (the CDN caches the index and hands back a stale ETag)", .{});
    const inval_at = std.mem.indexOf(u8, src, "\"create-invalidation\"");
    if (inval_at == null) try c.problem(a, out, f ++ "the index must be invalidated after the write", .{});
    if (pool_at != null and index_at != null and pool_at.? > index_at.?) try c.problem(a, out, f ++ "the .debs must be put before the index (the index must never list a file that is not there)", .{});
    if (byhash_at == null) try c.problem(a, out, f ++ "the Packages files must be written by their hash (by-hash/SHA256/<hash>) before the plain files change: a client that reads a Release must find the files it lists whatever part of the write has happened", .{});
    if (std.mem.indexOf(u8, src, byhash_cond) == null) try c.problem(a, out, f ++ "a by-hash file must be put with If-None-Match (it is named by its content and never replaced)", .{});
    if (byhash_at != null and index_at != null and byhash_at.? > index_at.?) try c.problem(a, out, f ++ "the by-hash files must be put before the plain files of the index", .{});
    if (pool_at != null and byhash_at != null and pool_at.? > byhash_at.?) try c.problem(a, out, f ++ "the .debs must be put before the by-hash files (the index must never list a file that is not there)", .{});
    if (inval_at != null and index_at != null and inval_at.? < index_at.?) try c.problem(a, out, f ++ "the invalidation must come after the index is written", .{});
}
