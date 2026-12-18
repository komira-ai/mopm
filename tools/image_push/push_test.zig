//! The push (push.zig) against a fake that expects an exact sequence of command lines and answers each, and a wait that
//! records the seconds asked: every path of an attempt, the retries on a token refusal, and the refusals that end the push.

const std = @import("std");
const push = @import("push.zig");
const Allocator = std.mem.Allocator;
const Ran = push.Ran;

const repo_ref = "ghcr.io/komira-ai/mopm";
const login = "skopeo login --authfile /w/auth.json --username bot --password-stdin ghcr.io";
const look = "skopeo inspect --raw --authfile /w/auth.json docker://" ++ repo_ref ++ ":1.2.3";
const copy = "skopeo copy --all --preserve-digests --authfile /w/auth.json oci:/w/layout:1.2.3 docker://" ++ repo_ref ++ ":1.2.3";
const back_index = "skopeo inspect --raw --no-creds docker://" ++ repo_ref ++ "@sha256:i";
const back_amd = "skopeo inspect --raw --no-creds docker://" ++ repo_ref ++ "@sha256:a";
const back_arm = "skopeo inspect --raw --no-creds docker://" ++ repo_ref ++ "@sha256:b";
const list = "gh release list --repo komira-ai/mopm --exclude-drafts --exclude-pre-releases --limit 1000 --json tagName";
const latest = "skopeo copy --all --preserve-digests --authfile /w/auth.json oci:/w/layout:1.2.3 docker://" ++ repo_ref ++ ":latest";
const back_latest = "skopeo inspect --raw --no-creds docker://" ++ repo_ref ++ ":latest";

const ok_empty = Ran{ .ok = true, .stdout = "", .stderr = "" };
const absent = Ran{ .ok = false, .stdout = "", .stderr = "time=\"...\" level=fatal msg=\"Error parsing image name: reading manifest 1.2.3 in ghcr.io/komira-ai/mopm: manifest unknown\"\n" };
const refused = Ran{ .ok = false, .stdout = "", .stderr = "level=fatal msg=\"uploading layer chunked: unauthorized: unauthenticated: User cannot be authenticated with the token provided.\"\n" };
const index = Ran{ .ok = true, .stdout = "INDEX", .stderr = "" };
const amd = Ran{ .ok = true, .stdout = "AMD", .stderr = "" };
const arm = Ran{ .ok = true, .stdout = "ARM", .stderr = "" };
const ours_highest = Ran{ .ok = true, .stdout = "[{\"tagName\":\"v1.2.3\"},{\"tagName\":\"v1.2.2\"},{\"tagName\":\"v1.10.0-rc1\"},{\"tagName\":\"nightly\"},{\"name\":\"no tag\"}]", .stderr = "" };

const Step = struct { line: []const u8, ran: Ran };

const Fake = struct {
    steps: []const Step,
    next: usize = 0,
    unexpected: ?[]const u8 = null,
    stdins: std.ArrayList(?[]const u8),
    waits: std.ArrayList(u64),
    whys: std.ArrayList([]const u8),

    fn init(a: Allocator, steps: []const Step) Fake {
        return .{ .steps = steps, .stdins = std.ArrayList(?[]const u8).init(a), .waits = std.ArrayList(u64).init(a), .whys = std.ArrayList([]const u8).init(a) };
    }

    fn run(ctx: *anyopaque, a: Allocator, argv: []const []const u8, stdin: ?[]const u8) anyerror!Ran {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const line = try std.mem.join(a, " ", argv);
        try f.stdins.append(stdin);
        if (f.next >= f.steps.len or !std.mem.eql(u8, f.steps[f.next].line, line)) {
            if (f.unexpected == null) f.unexpected = line;
            return .{ .ok = false, .stdout = "", .stderr = "not expected" };
        }
        f.next += 1;
        return f.steps[f.next - 1].ran;
    }

    fn wait(ctx: *anyopaque, seconds: u64, why: []const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.waits.append(seconds) catch unreachable;
        f.whys.append(why) catch unreachable;
    }

    /// Every expected command ran, in order, and nothing else.
    fn done(f: *Fake) !void {
        if (f.unexpected) |l| std.debug.print("unexpected: {s} (step {d})\n", .{ l, f.next });
        try std.testing.expectEqual(@as(?[]const u8, null), f.unexpected);
        try std.testing.expectEqual(f.steps.len, f.next);
    }
};

const request = push.Request{
    .version = "1.2.3",
    .repository = repo_ref,
    .repo = "komira-ai/mopm",
    .username = "bot",
    .token = "the-token",
    .layout = "/w/layout",
    .index = "INDEX",
    .index_digest = "sha256:i",
    .manifests = &.{
        .{ .platform = "linux/amd64", .digest = "sha256:a", .bytes = "AMD" },
        .{ .platform = "linux/arm64", .digest = "sha256:b", .bytes = "ARM" },
    },
    .authfile = "/w/auth.json",
};

fn runPush(a: Allocator, f: *Fake) !push.Result(push.Pushed) {
    return push.push(a, .{ .ctx = f, .runFn = Fake.run }, .{ .ctx = f, .waitFn = Fake.wait }, request);
}

/// The steps of one whole attempt that pushes a new version and moves :latest.
const fresh = [_]Step{
    .{ .line = login, .ran = ok_empty },
    .{ .line = look, .ran = absent },
    .{ .line = copy, .ran = ok_empty },
    .{ .line = back_index, .ran = index },
    .{ .line = back_amd, .ran = amd },
    .{ .line = back_arm, .ran = arm },
    .{ .line = list, .ran = ours_highest },
    .{ .line = latest, .ran = ok_empty },
    .{ .line = back_latest, .ran = index },
};

test "a new version: signed in with the token on standard input, pushed, read back by digest with no credential, and :latest moved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Fake.init(a, &fresh);
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expect(!got.ok.already);
    try std.testing.expectEqual(@as(?[]const u8, null), got.ok.latest_left_on);
    try std.testing.expectEqual(@as(usize, 0), f.waits.items.len);
    // The token is on the sign-in's standard input and nowhere else.
    try std.testing.expectEqualStrings("the-token", f.stdins.items[0].?);
    for (f.stdins.items[1..]) |s| try std.testing.expectEqual(@as(?[]const u8, null), s);
    try std.testing.expectEqualStrings(
        "### Container image\n\n`ghcr.io/komira-ai/mopm:1.2.3` is `sha256:i` (pushed by this run); pull it by digest as `ghcr.io/komira-ai/mopm@sha256:i`.\n\n| platform | manifest digest |\n|---|---|\n| linux/amd64 | `sha256:a` |\n| linux/arm64 | `sha256:b` |\n\n`ghcr.io/komira-ai/mopm:latest` names this version.\n",
        try push.summary(a, request, got.ok),
    );
}

test "a re-run: the tag holds these bytes, nothing is pushed again, and :latest stays on a higher release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Fake.init(a, &.{
        .{ .line = login, .ran = ok_empty },
        .{ .line = look, .ran = index },
        .{ .line = back_index, .ran = index },
        .{ .line = back_amd, .ran = amd },
        .{ .line = back_arm, .ran = arm },
        .{ .line = list, .ran = .{ .ok = true, .stdout = "[{\"tagName\":\"v1.2.3\"},{\"tagName\":\"v1.10.0\"},{\"tagName\":\"v1.9.9\"}]", .stderr = "" } },
    });
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expect(got.ok.already);
    try std.testing.expectEqualStrings("v1.10.0", got.ok.latest_left_on.?);
    try std.testing.expectEqualStrings(
        "### Container image\n\n`ghcr.io/komira-ai/mopm:1.2.3` is `sha256:i` (the registry held these bytes already); pull it by digest as `ghcr.io/komira-ai/mopm@sha256:i`.\n\n| platform | manifest digest |\n|---|---|\n| linux/amd64 | `sha256:a` |\n| linux/arm64 | `sha256:b` |\n\n`ghcr.io/komira-ai/mopm:latest` is left on v1.10.0, the highest release.\n",
        try push.summary(a, request, got.ok),
    );
}

test "a version tag that names other bytes is never pushed again: refused at once, with no wait" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Fake.init(a, &.{
        .{ .line = login, .ran = ok_empty },
        .{ .line = look, .ran = .{ .ok = true, .stdout = "OTHER", .stderr = "" } },
    });
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "ghcr.io/komira-ai/mopm:1.2.3 already names other bytes (sha256 {s}) than this release's image index (sha256:i); a version tag is never pushed again with other bytes", .{try sha(a, "OTHER")}),
        got.bad,
    );
    try std.testing.expectEqual(@as(usize, 0), f.waits.items.len);
}

fn sha(a: Allocator, s: []const u8) ![]const u8 {
    return @import("layout.zig").sha256Hex(a, s);
}

test "a token refusal is tried again whole after 60 and 120 s, then succeeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var steps = std.ArrayList(Step).init(a);
    try steps.appendSlice(&.{ .{ .line = login, .ran = ok_empty }, .{ .line = look, .ran = absent }, .{ .line = copy, .ran = refused } });
    // The second attempt: the anonymous read back of a package not readable yet.
    try steps.appendSlice(&.{ .{ .line = login, .ran = ok_empty }, .{ .line = look, .ran = absent }, .{ .line = copy, .ran = ok_empty }, .{ .line = back_index, .ran = .{ .ok = false, .stdout = "", .stderr = "reading manifest: authentication required\n" } } });
    try steps.appendSlice(&fresh);
    var f = Fake.init(a, steps.items);
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expect(!got.ok.already);
    try std.testing.expectEqualSlices(u64, &.{ 60, 120 }, f.waits.items);
    try std.testing.expectEqualStrings("push ghcr.io/komira-ai/mopm:1.2.3: level=fatal msg=\"uploading layer chunked: unauthorized: unauthenticated: User cannot be authenticated with the token provided.\"", f.whys.items[0]);
    try std.testing.expectEqualStrings("read back ghcr.io/komira-ai/mopm@sha256:i with no credential: reading manifest: authentication required", f.whys.items[1]);
}

test "five token refusals end the push with every reason, after waits of 60, 120, 240 and 480 s and none after the last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var steps = std.ArrayList(Step).init(a);
    for (0..5) |_| try steps.append(.{ .line = login, .ran = .{ .ok = false, .stdout = "", .stderr = "Error: logging into \"ghcr.io\": invalid username/password: unauthorized\n" } });
    var f = Fake.init(a, steps.items);
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expectEqualSlices(u64, &.{ 60, 120, 240, 480 }, f.waits.items);
    const why = "sign in to ghcr.io: Error: logging into \"ghcr.io\": invalid username/password: unauthorized";
    try std.testing.expectEqualStrings("the registry refused the token in each of 5 attempts:\n  attempt 1: " ++ why ++ "\n  attempt 2: " ++ why ++ "\n  attempt 3: " ++ why ++ "\n  attempt 4: " ++ why ++ "\n  attempt 5: " ++ why, got.bad);
}

/// One attempt whose `steps` end in a refusal that is not the token's: the push ends with `want` and no wait.
fn expectEndsAt(steps: []const Step, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Fake.init(a, steps);
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expectEqualStrings(want, got.bad);
    try std.testing.expectEqual(@as(usize, 0), f.waits.items.len);
}

test "any other failure ends the push at once: the sign-in, the look-up, the push, the read back, the release list, the move of :latest" {
    const other = Ran{ .ok = false, .stdout = "", .stderr = "denied: permission_denied: write_package\n" };
    try expectEndsAt(&.{.{ .line = login, .ran = other }}, "sign in to ghcr.io: denied: permission_denied: write_package");
    try expectEndsAt(&.{ .{ .line = login, .ran = ok_empty }, .{ .line = look, .ran = .{ .ok = false, .stdout = "", .stderr = "dial tcp: connection refused\n" } } }, "look for ghcr.io/komira-ai/mopm:1.2.3: dial tcp: connection refused");
    try expectEndsAt(fresh[0..2] ++ [_]Step{.{ .line = copy, .ran = other }}, "push ghcr.io/komira-ai/mopm:1.2.3: denied: permission_denied: write_package");
    try expectEndsAt(fresh[0..5] ++ [_]Step{.{ .line = back_arm, .ran = .{ .ok = false, .stdout = "", .stderr = "manifest unknown\n" } }}, "read back ghcr.io/komira-ai/mopm@sha256:b with no credential: manifest unknown");
    try expectEndsAt(fresh[0..6] ++ [_]Step{.{ .line = list, .ran = .{ .ok = false, .stdout = "", .stderr = "HTTP 502\n" } }}, "list the releases of komira-ai/mopm: HTTP 502");
    try expectEndsAt(fresh[0..6] ++ [_]Step{.{ .line = list, .ran = .{ .ok = true, .stdout = "{}", .stderr = "" } }}, "gh release list: not a list");
    try expectEndsAt(fresh[0..6] ++ [_]Step{.{ .line = list, .ran = .{ .ok = true, .stdout = "nope", .stderr = "" } }}, "gh release list: not JSON");
    try expectEndsAt(fresh[0..6] ++ [_]Step{.{ .line = list, .ran = .{ .ok = true, .stdout = "[]", .stderr = "" } }}, "gh release list: no published release");
    try expectEndsAt(fresh[0..7] ++ [_]Step{.{ .line = latest, .ran = other }}, "move ghcr.io/komira-ai/mopm:latest: denied: permission_denied: write_package");
}

test "other bytes served for a digest or for :latest end the push at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectEndsAt(fresh[0..4] ++ [_]Step{.{ .line = back_amd, .ran = .{ .ok = true, .stdout = "ARM", .stderr = "" } }}, try std.fmt.allocPrint(a, "ghcr.io/komira-ai/mopm@sha256:a is served with other bytes (sha256 {s}) than the release's (sha256 {s})", .{ try sha(a, "ARM"), try sha(a, "AMD") }));
    try expectEndsAt(fresh[0..8] ++ [_]Step{.{ .line = back_latest, .ran = .{ .ok = true, .stdout = "OLD", .stderr = "" } }}, try std.fmt.allocPrint(a, "ghcr.io/komira-ai/mopm:latest is served with other bytes (sha256 {s}) than the release's (sha256 {s})", .{ try sha(a, "OLD"), try sha(a, "INDEX") }));
}

test "isAuthRefusal and isAbsent read skopeo's error text, without regard to case, and never a bare 401" {
    try std.testing.expect(push.isAuthRefusal("received unexpected HTTP status: 401 Unauthorized"));
    try std.testing.expect(push.isAuthRefusal("Authentication Required"));
    try std.testing.expect(push.isAuthRefusal("unauthenticated: User cannot be authenticated"));
    try std.testing.expect(!push.isAuthRefusal("denied: permission_denied"));
    // A digest or a size that holds the digits 401 is not a refusal of the token.
    try std.testing.expect(!push.isAuthRefusal("writing blob sha256:4019ab00: 4013 bytes: connection reset by peer"));
    try std.testing.expect(push.isAbsent("reading manifest 1.2.3: MANIFEST UNKNOWN"));
    try std.testing.expect(push.isAbsent("name unknown: repository name not known to registry"));
    try std.testing.expect(!push.isAbsent("unauthorized"));
    try std.testing.expect(push.isAbsent("denied: requested access to the resource is denied"));
}

test "parseTag takes v<major>.<minor>.<patch> only, and highestRelease compares numbers, not text" {
    try std.testing.expectEqual([3]u64{ 1, 10, 0 }, push.parseTag("v1.10.0").?);
    for ([_][]const u8{ "1.2.3", "v", "v1.2", "v1.2.3.4", "v1.2.x", "v1.2.3-rc1" }) |t| try std.testing.expectEqual(@as(?[3]u64, null), push.parseTag(t));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("v2.0.0", (try push.highestRelease(a, "[{\"tagName\":\"v1.9.0\"},{\"tagName\":\"v2.0.0\"},{\"tagName\":\"v1.10.0\"},{\"tagName\":\"v2.0.0\"}]")).ok);
    try std.testing.expectEqualStrings("v0.0.10", (try push.highestRelease(a, "[{\"tagName\":\"v0.0.9\"},\"x\",{\"tagName\":\"v0.0.10\"},{\"tagName\":7}]")).ok);
}

test "the first push: a look-up the registry denies (no package yet) counts as absent, and the image is pushed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var steps = std.ArrayList(Step).init(a);
    try steps.appendSlice(&fresh);
    steps.items[1] = .{ .line = look, .ran = .{ .ok = false, .stdout = "", .stderr = "Error reading manifest 1.2.3 in ghcr.io/komira-ai/mopm: denied: requested access to the resource is denied\n" } };
    var f = Fake.init(a, steps.items);
    const got = try runPush(a, &f);
    try f.done();
    try std.testing.expect(!got.ok.already);
    try std.testing.expectEqual(@as(?[]const u8, null), got.ok.latest_left_on);
}

// ---- the copy on Docker Hub (release.yml, image-push-dockerhub): the same archives, checked against ghcr.io first ----

const hub_ref = "docker.io/komira/mopm";
const hub_same = "skopeo inspect --raw --no-creds docker://" ++ repo_ref ++ ":1.2.3";
const hub_login = "skopeo login --authfile /w/auth.json --username komira --password-stdin docker.io";
const hub_look = "skopeo inspect --raw --authfile /w/auth.json docker://" ++ hub_ref ++ ":1.2.3";
const hub_copy = "skopeo copy --all --preserve-digests --authfile /w/auth.json oci:/w/layout:1.2.3 docker://" ++ hub_ref ++ ":1.2.3";
const hub_back_index = "skopeo inspect --raw --no-creds docker://" ++ hub_ref ++ "@sha256:i";
const hub_back_amd = "skopeo inspect --raw --no-creds docker://" ++ hub_ref ++ "@sha256:a";
const hub_back_arm = "skopeo inspect --raw --no-creds docker://" ++ hub_ref ++ "@sha256:b";
const hub_latest = "skopeo copy --all --preserve-digests --authfile /w/auth.json oci:/w/layout:1.2.3 docker://" ++ hub_ref ++ ":latest";
const hub_back_latest = "skopeo inspect --raw --no-creds docker://" ++ hub_ref ++ ":latest";

const hub_request = blk: {
    var r = request;
    r.repository = hub_ref;
    r.username = "komira";
    r.same_as = repo_ref;
    break :blk r;
};

fn runHub(a: Allocator, f: *Fake) !push.Result(push.Pushed) {
    return push.push(a, .{ .ctx = f, .runFn = Fake.run }, .{ .ctx = f, .waitFn = Fake.wait }, hub_request);
}

/// Docker Hub's answer to a look-up in a repository that does not exist yet (the first push creates it).
const hub_absent = Ran{ .ok = false, .stdout = "", .stderr = "time=\"...\" level=fatal msg=\"Error parsing image name: reading manifest 1.2.3 in docker.io/komira/mopm: requested access to the resource is denied\"\n" };

const hub_fresh = [_]Step{
    .{ .line = hub_same, .ran = index },
    .{ .line = hub_login, .ran = ok_empty },
    .{ .line = hub_look, .ran = hub_absent },
    .{ .line = hub_copy, .ran = ok_empty },
    .{ .line = hub_back_index, .ran = index },
    .{ .line = hub_back_amd, .ran = amd },
    .{ .line = hub_back_arm, .ran = arm },
    .{ .line = list, .ran = ours_highest },
    .{ .line = hub_latest, .ran = ok_empty },
    .{ .line = hub_back_latest, .ran = index },
};

test "Docker Hub: ghcr.io's version tag read with no credential first, then signed in to docker.io, pushed by digest and read back with Docker Hub's anonymous token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Fake.init(a, &hub_fresh);
    const got = try runHub(a, &f);
    try f.done();
    try std.testing.expect(!got.ok.already);
    try std.testing.expectEqual(@as(?[]const u8, null), got.ok.latest_left_on);
    // The token is on the sign-in's standard input and nowhere else; the read of ghcr.io before it holds nothing.
    try std.testing.expectEqual(@as(?[]const u8, null), f.stdins.items[0]);
    try std.testing.expectEqualStrings("the-token", f.stdins.items[1].?);
    for (f.stdins.items[2..]) |s| try std.testing.expectEqual(@as(?[]const u8, null), s);
    try std.testing.expectEqualStrings(
        "### Container image\n\n`docker.io/komira/mopm:1.2.3` is `sha256:i` (pushed by this run); pull it by digest as `docker.io/komira/mopm@sha256:i`.\n\n| platform | manifest digest |\n|---|---|\n| linux/amd64 | `sha256:a` |\n| linux/arm64 | `sha256:b` |\n\n`docker.io/komira/mopm:latest` names this version.\n\n`ghcr.io/komira-ai/mopm:1.2.3` serves the same image index: these digests are the same on both registries.\n",
        try push.summary(a, hub_request, got.ok),
    );
}

test "Docker Hub: ghcr.io serving other bytes for the version, or not serving it, ends the copy at once, before the sign-in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { ran: Ran, want: []const u8 }{
        .{ .ran = .{ .ok = true, .stdout = "OTHER", .stderr = "" }, .want = try std.fmt.allocPrint(a, "ghcr.io/komira-ai/mopm:1.2.3 serves other bytes (sha256 {s}) than this run's image index (sha256:i): the copy would not be the same image; nothing was pushed", .{try sha(a, "OTHER")}) },
        .{ .ran = .{ .ok = false, .stdout = "", .stderr = "reading manifest 1.2.3 in ghcr.io/komira-ai/mopm: manifest unknown\n" }, .want = "read ghcr.io/komira-ai/mopm:1.2.3 with no credential: reading manifest 1.2.3 in ghcr.io/komira-ai/mopm: manifest unknown" },
    };
    for (cases) |cs| {
        var f = Fake.init(a, &.{.{ .line = hub_same, .ran = cs.ran }});
        const got = try runHub(a, &f);
        try f.done();
        try std.testing.expectEqualStrings(cs.want, got.bad);
        try std.testing.expectEqual(@as(usize, 0), f.waits.items.len);
    }
}

test "Docker Hub: a refusal of the anonymous token at the read of ghcr.io, or of the organization token at docker.io, tries the whole copy again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var steps = std.ArrayList(Step).init(a);
    try steps.append(.{ .line = hub_same, .ran = .{ .ok = false, .stdout = "", .stderr = "reading manifest 1.2.3: authentication required\n" } });
    try steps.appendSlice(&.{ .{ .line = hub_same, .ran = index }, .{ .line = hub_login, .ran = .{ .ok = false, .stdout = "", .stderr = "Error: logging into \"docker.io\": invalid username/password: unauthorized: incorrect username or password\n" } } });
    try steps.appendSlice(&hub_fresh);
    var f = Fake.init(a, steps.items);
    const got = try runHub(a, &f);
    try f.done();
    try std.testing.expect(!got.ok.already);
    try std.testing.expectEqualSlices(u64, &.{ 60, 120 }, f.waits.items);
    try std.testing.expectEqualStrings("read ghcr.io/komira-ai/mopm:1.2.3 with no credential: reading manifest 1.2.3: authentication required", f.whys.items[0]);
    try std.testing.expectEqualStrings("sign in to docker.io: Error: logging into \"docker.io\": invalid username/password: unauthorized: incorrect username or password", f.whys.items[1]);
}
