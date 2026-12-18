//! The push of the release's container image, after the release is published (release.yml, `image-push`, and its copy on
//! Docker Hub, `image-push-dockerhub`). One attempt:
//!
//!   0. for a copy (`same_as`, the repository it copies): `skopeo inspect --raw --no-creds docker://<same_as>:<version>` must
//!      serve this image index, byte for byte, so the copy has the same digests; anything else ends the push before the sign-in;
//!   1. sign in: `skopeo login --authfile <file> --username <user> --password-stdin <host>`, the token on standard input;
//!   2. the version tag: `skopeo inspect --raw docker://<repository>:<version>`. Absent (manifest or name unknown, or denied:
//!      a package that does not exist yet), the image
//!      is pushed. Present with this release's image index, byte for byte, nothing is pushed again (a re-run). Present with other
//!      bytes, the push is refused at once: a version tag is never pushed again with other bytes;
//!   3. the push: `skopeo copy --all --preserve-digests oci:<layout>:<version> docker://<repository>:<version>`, which puts
//!      each architecture's manifest by its digest, then the image index under the tag, and refuses any change of a digest;
//!   4. the read back, with no credential (`--no-creds`, as anyone pulls; on Docker Hub skopeo asks its token service for an
//!      anonymous token): the image index and each manifest by digest, byte for byte;
//!   5. `:latest`: when this version is the highest released version (`gh release list`, published releases that are not
//!      drafts or prereleases, `v<major>.<minor>.<patch>` tags), the same copy to `:latest` and its read back; otherwise
//!      `:latest` is left on the higher release.
//!
//! The registry has refused a valid token for single requests (unauthorized, "authentication required"), for minutes at
//! a time: an attempt that fails so is tried again whole, after 60, 120, 240 and 480 s, five attempts in all. Any other failure,
//! and other bytes served for a digest, end the push at once. Programs are reached through `Exec` and the wait through `Wait`,
//! so push_test.zig drives every path with fakes and no clock.

const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("layout.zig");

/// What a program did: whether it exited 0, and what it printed on each stream.
pub const Ran = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

/// Runs a program; `stdin` is written to its standard input when given.
pub const Exec = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, a: Allocator, argv: []const []const u8, stdin: ?[]const u8) anyerror!Ran,

    pub fn run(e: Exec, a: Allocator, argv: []const []const u8, stdin: ?[]const u8) !Ran {
        return e.runFn(e.ctx, a, argv, stdin);
    }
};

/// Waits `seconds` before the next attempt, saying why.
pub const Wait = struct {
    ctx: *anyopaque,
    waitFn: *const fn (ctx: *anyopaque, seconds: u64, why: []const u8) void,
};

/// The waits between attempts: five attempts over about a quarter of an hour.
pub const waits = [_]u64{ 60, 120, 240, 480 };

/// One architecture's manifest: its platform (`linux/amd64`), digest and bytes.
pub const Manifest = struct { platform: []const u8, digest: []const u8, bytes: []const u8 };

pub const Request = struct {
    version: []const u8,
    /// `<host>/<path>`, such as ghcr.io/komira-ai/mopm.
    repository: []const u8,
    /// The GitHub repository whose releases decide `:latest`, `<owner>/<name>`.
    repo: []const u8,
    username: []const u8,
    token: []const u8,
    /// The OCI layout layout.zig wrote, and the image index it names under the version.
    layout: []const u8,
    index: []const u8,
    index_digest: []const u8,
    manifests: []const Manifest,
    authfile: []const u8,
    /// The repository this push copies, `<host>/<path>` (ghcr.io/komira-ai/mopm for the copy on Docker Hub), or null.
    same_as: ?[]const u8 = null,
    skopeo: []const u8 = "skopeo",
    gh: []const u8 = "gh",
};

/// What the push did: whether the version tag held this image already, and `:latest`.
pub const Pushed = struct {
    already: bool,
    /// Null when `:latest` was moved to this version; else the higher release's tag that keeps it.
    latest_left_on: ?[]const u8,
};

const Attempt = union(enum) { done: Pushed, retry: []const u8, fail: []const u8 };

/// Whether a refusal is the registry's refusal of the token (tried again), not anything else.
pub fn isAuthRefusal(stderr: []const u8) bool {
    // Words, not the bare status number: a digest or a size in skopeo's text can hold "401".
    for ([_][]const u8{ "unauthorized", "authentication required", "unauthenticated" }) |needle| {
        if (std.ascii.indexOfIgnoreCase(stderr, needle) != null) return true;
    }
    return false;
}

/// Whether `skopeo inspect` of the version tag failed because the tag (or the repository) does not exist. ghcr.io may answer
/// `denied` for a package that does not exist yet (the first push creates it): that counts as absent too, and if it was in
/// truth a refusal, the push that follows fails with the registry's own words.
pub fn isAbsent(stderr: []const u8) bool {
    for ([_][]const u8{ "manifest unknown", "name unknown", "denied" }) |needle| {
        if (std.ascii.indexOfIgnoreCase(stderr, needle) != null) return true;
    }
    return false;
}

/// `v<major>.<minor>.<patch>` as numbers, or null.
pub fn parseTag(tag: []const u8) ?[3]u64 {
    if (tag.len < 2 or tag[0] != 'v') return null;
    var out: [3]u64 = undefined;
    var parts = std.mem.splitScalar(u8, tag[1..], '.');
    for (&out) |*n| {
        const p = parts.next() orelse return null;
        n.* = std.fmt.parseInt(u64, p, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

fn newer(x: [3]u64, y: [3]u64) bool {
    for (x, y) |p, q| {
        if (p != q) return p > q;
    }
    return false;
}

/// The highest `v<major>.<minor>.<patch>` among the `tagName`s of `gh release list --json tagName` output, or null.
pub fn highestRelease(a: Allocator, json: []const u8) !Result([]const u8) {
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return .{ .bad = "gh release list: not JSON" };
    if (doc != .array) return .{ .bad = "gh release list: not a list" };
    var best: ?[]const u8 = null;
    for (doc.array.items) |r| {
        const t = if (r == .object) r.object.get("tagName") else null;
        if (t == null or t.? != .string) continue;
        const v = parseTag(t.?.string) orelse continue;
        if (best == null or newer(v, parseTag(best.?).?)) best = t.?.string;
    }
    return if (best) |b| .{ .ok = b } else .{ .bad = "gh release list: no published release" };
}

pub const Result = layout.Result;

const Ctx = struct { a: Allocator, exec: Exec, r: Request };

/// A failed step: tried again when the registry refused the token, else the end of the push.
fn failed(c: Ctx, step: []const u8, ran: Ran) !Attempt {
    const why = try std.fmt.allocPrint(c.a, "{s}: {s}", .{ step, std.mem.trim(u8, ran.stderr, " \t\r\n") });
    return if (isAuthRefusal(ran.stderr)) .{ .retry = why } else .{ .fail = why };
}

fn skopeo(c: Ctx, args: []const []const u8, stdin: ?[]const u8) !Ran {
    var argv = std.ArrayList([]const u8).init(c.a);
    try argv.append(c.r.skopeo);
    try argv.appendSlice(args);
    return c.exec.run(c.a, argv.items, stdin);
}

/// The registry serves `ref` (`<repository>@<digest>` or `:<tag>`), with no credential, as `want`.
fn readBack(c: Ctx, ref: []const u8, want: []const u8) !?Attempt {
    const docker_ref = try std.fmt.allocPrint(c.a, "docker://{s}", .{ref});
    const r = try skopeo(c, &.{ "inspect", "--raw", "--no-creds", docker_ref }, null);
    if (!r.ok) return try failed(c, try std.fmt.allocPrint(c.a, "read back {s} with no credential", .{ref}), r);
    if (!std.mem.eql(u8, r.stdout, want)) return .{ .fail = try std.fmt.allocPrint(c.a, "{s} is served with other bytes (sha256 {s}) than the release's (sha256 {s})", .{ ref, try layout.sha256Hex(c.a, r.stdout), try layout.sha256Hex(c.a, want) }) };
    return null;
}

fn attempt(c: Ctx) !Attempt {
    const a = c.a;
    const r = c.r;
    const host = r.repository[0 .. std.mem.indexOfScalar(u8, r.repository, '/') orelse r.repository.len];
    const tag_ref = try std.fmt.allocPrint(a, "{s}:{s}", .{ r.repository, r.version });
    const source = try std.fmt.allocPrint(a, "oci:{s}:{s}", .{ r.layout, r.version });

    if (r.same_as) |orig| {
        const orig_ref = try std.fmt.allocPrint(a, "{s}:{s}", .{ orig, r.version });
        const served = try skopeo(c, &.{ "inspect", "--raw", "--no-creds", try std.fmt.allocPrint(a, "docker://{s}", .{orig_ref}) }, null);
        if (!served.ok) return failed(c, try std.fmt.allocPrint(a, "read {s} with no credential", .{orig_ref}), served);
        if (!std.mem.eql(u8, served.stdout, r.index)) return .{ .fail = try std.fmt.allocPrint(a, "{s} serves other bytes (sha256 {s}) than this run's image index ({s}): the copy would not be the same image; nothing was pushed", .{ orig_ref, try layout.sha256Hex(a, served.stdout), r.index_digest }) };
    }

    const login = try skopeo(c, &.{ "login", "--authfile", r.authfile, "--username", r.username, "--password-stdin", host }, r.token);
    if (!login.ok) return failed(c, try std.fmt.allocPrint(a, "sign in to {s}", .{host}), login);

    var already = false;
    const held = try skopeo(c, &.{ "inspect", "--raw", "--authfile", r.authfile, try std.fmt.allocPrint(a, "docker://{s}", .{tag_ref}) }, null);
    if (held.ok) {
        if (!std.mem.eql(u8, held.stdout, r.index)) return .{ .fail = try std.fmt.allocPrint(a, "{s} already names other bytes (sha256 {s}) than this release's image index ({s}); a version tag is never pushed again with other bytes", .{ tag_ref, try layout.sha256Hex(a, held.stdout), r.index_digest }) };
        already = true;
    } else if (!isAbsent(held.stderr)) return failed(c, try std.fmt.allocPrint(a, "look for {s}", .{tag_ref}), held);

    if (!already) {
        const copied = try skopeo(c, &.{ "copy", "--all", "--preserve-digests", "--authfile", r.authfile, source, try std.fmt.allocPrint(a, "docker://{s}", .{tag_ref}) }, null);
        if (!copied.ok) return failed(c, try std.fmt.allocPrint(a, "push {s}", .{tag_ref}), copied);
    }
    if (try readBack(c, try std.fmt.allocPrint(a, "{s}@{s}", .{ r.repository, r.index_digest }), r.index)) |x| return x;
    for (r.manifests) |m| {
        if (try readBack(c, try std.fmt.allocPrint(a, "{s}@{s}", .{ r.repository, m.digest }), m.bytes)) |x| return x;
    }

    const listed = try c.exec.run(a, &.{ r.gh, "release", "list", "--repo", r.repo, "--exclude-drafts", "--exclude-pre-releases", "--limit", "1000", "--json", "tagName" }, null);
    if (!listed.ok) return .{ .fail = try std.fmt.allocPrint(a, "list the releases of {s}: {s}", .{ r.repo, std.mem.trim(u8, listed.stderr, " \t\r\n") }) };
    const highest = switch (try highestRelease(a, listed.stdout)) {
        .ok => |t| t,
        .bad => |why| return .{ .fail = why },
    };
    if (!std.mem.eql(u8, highest[1..], r.version)) return .{ .done = .{ .already = already, .latest_left_on = highest } };
    const latest_ref = try std.fmt.allocPrint(a, "{s}:latest", .{r.repository});
    const moved = try skopeo(c, &.{ "copy", "--all", "--preserve-digests", "--authfile", r.authfile, source, try std.fmt.allocPrint(a, "docker://{s}", .{latest_ref}) }, null);
    if (!moved.ok) return failed(c, try std.fmt.allocPrint(a, "move {s}", .{latest_ref}), moved);
    if (try readBack(c, latest_ref, r.index)) |x| return x;
    return .{ .done = .{ .already = already, .latest_left_on = null } };
}

/// The push, tried again whole after each wait of `waits` while the registry refuses the token.
pub fn push(a: Allocator, exec: Exec, wait: Wait, r: Request) !Result(Pushed) {
    const c = Ctx{ .a = a, .exec = exec, .r = r };
    var reasons = std.ArrayList(u8).init(a);
    for (0..waits.len + 1) |i| {
        switch (try attempt(c)) {
            .done => |p| return .{ .ok = p },
            .fail => |why| return .{ .bad = why },
            .retry => |why| {
                try reasons.writer().print("\n  attempt {d}: {s}", .{ i + 1, why });
                if (i < waits.len) wait.waitFn(wait.ctx, waits[i], why);
            },
        }
    }
    return .{ .bad = try std.fmt.allocPrint(a, "the registry refused the token in each of {d} attempts:{s}", .{ waits.len + 1, reasons.items }) };
}

/// The job summary: the pull references and the digests.
pub fn summary(a: Allocator, r: Request, p: Pushed) ![]const u8 {
    var out = std.ArrayList(u8).init(a);
    const w = out.writer();
    try w.print("### Container image\n\n`{s}:{s}` is `{s}` ({s}); pull it by digest as `{s}@{s}`.\n\n| platform | manifest digest |\n|---|---|\n", .{ r.repository, r.version, r.index_digest, if (p.already) "the registry held these bytes already" else "pushed by this run", r.repository, r.index_digest });
    for (r.manifests) |m| try w.print("| {s} | `{s}` |\n", .{ m.platform, m.digest });
    if (p.latest_left_on) |t| {
        try w.print("\n`{s}:latest` is left on {s}, the highest release.\n", .{ r.repository, t });
    } else {
        try w.print("\n`{s}:latest` names this version.\n", .{r.repository});
    }
    if (r.same_as) |orig| try w.print("\n`{s}:{s}` serves the same image index: these digests are the same on both registries.\n", .{ orig, r.version });
    return out.items;
}
