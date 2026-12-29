//! The pull request tier of farm.yml's build: the targets a pull request (or a merge group) builds on the farm.
//!
//! Every target of `//...` that does not depend on the Mojo compiler is in the tier, as it always was. A real-Mojo target (one
//! that does: the end-to-end tests that run the farm's Mojo toolchain, `rdeps(//..., <compiler>)`) is in it when the change
//! reaches it, worked out with buck2, not from a list of paths:
//!   - buck2's recursive target hash of the target differs between the head and the base (`buck2 targets --show-target-hash
//!     --target-hash-recursive=true`, files hashed with their contents): a source, a data directory, an attribute in a BUCK file
//!     or anything the target depends on changed. A target the base does not have is reached too;
//!   - or the build itself changed under every target, which a target hash does not see: a file the build files of the real-Mojo
//!     targets and their dependencies load (`buck2 audit includes`: the rules), the buckconfig (`buck2 audit config
//!     --all-cells`: the external cells' pins among it), or the buck2 version. Then every real-Mojo target is reached;
//!   - or the base cannot be read: then every real-Mojo target is reached as well, and the report says why.
//! A change that reaches none of them builds what the pull request tier built before: `//...` without the real-Mojo targets.
//!
//! To read the base it checks it out (`git checkout --detach`) and checks the head out again after, then makes sure HEAD is the
//! commit it started on; if it is not, it fails, so nothing is built from the base. Every process runs through `Exec`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a process did: whether it exited 0, and its standard output (its standard error goes to the job's log).
pub const Ran = struct { ok: bool, stdout: []const u8 };

/// Runs a program and waits for it.
pub const Exec = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, a: Allocator, argv: []const []const u8) anyerror!Ran,

    pub fn run(e: Exec, a: Allocator, argv: []const []const u8) !Ran {
        return e.runFn(e.ctx, a, argv);
    }
};

pub const usage =
    \\usage: pr_tier --base <rev> --compiler <label> --out <file>
    \\
    \\Writes to <file>, one per line, the targets a pull request builds on the farm: every target of //... that does not
    \\depend on <label> (the Mojo compiler), and each one that does whose inputs differ from those at <rev>. Run it from the
    \\root of a checkout with no local changes: it checks <rev> out to read it, then checks out the commit it started on.
    \\Exit 0 written, 1 failed, 2 usage.
    \\
;

pub const Cli = struct { base: []const u8, compiler: []const u8, out: []const u8 };

/// The command line, or null for a usage error: each of the three flags exactly once, with a value.
pub fn parseArgs(args: []const []const u8) ?Cli {
    var base: ?[]const u8 = null;
    var compiler: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return null;
        const slot = if (std.mem.eql(u8, args[i], "--base"))
            &base
        else if (std.mem.eql(u8, args[i], "--compiler"))
            &compiler
        else if (std.mem.eql(u8, args[i], "--out"))
            &out
        else
            return null;
        if (slot.* != null) return null;
        slot.* = args[i + 1];
    }
    return .{ .base = base orelse return null, .compiler = compiler orelse return null, .out = out orelse return null };
}

pub const buck2 = "./buck2";

/// A real-Mojo target, and why it is built, or null when it is not.
pub const Target = struct { label: []const u8, why: ?[]const u8 };

/// The tier: the targets that do not depend on the compiler, and each real-Mojo target with its verdict.
pub const Tier = struct {
    base: []const u8,
    head: []const u8,
    compiler: []const u8,
    unit: []const []const u8,
    mojo: []const Target,

    /// The file farm.yml builds from: the unit targets, then the reached real-Mojo targets, one per line.
    pub fn targets(t: Tier, a: Allocator) ![]const u8 {
        var text = std.ArrayList(u8).init(a);
        for (t.unit) |l| try text.writer().print("{s}\n", .{l});
        for (t.mojo) |m| if (m.why != null) try text.writer().print("{s}\n", .{m.label});
        return text.items;
    }

    /// What was chosen and why, for the job's log.
    pub fn report(t: Tier, a: Allocator) ![]const u8 {
        var text = std.ArrayList(u8).init(a);
        const w = text.writer();
        try w.print("pr-tier: the base is {s}, the head {s}\n", .{ t.base, t.head });
        try w.print("pr-tier: {d} targets do not depend on {s}: all of them are built\n", .{ t.unit.len, t.compiler });
        if (t.mojo.len == 0) {
            try w.print("pr-tier: no target depends on {s}; is it the MOJO_TOOLCHAIN of BUCK's _MOJO_TOOLS?\n", .{t.compiler});
            return text.items;
        }
        var built: usize = 0;
        for (t.mojo) |m| {
            if (m.why) |why| {
                built += 1;
                try w.print("pr-tier: {s}: built: {s}\n", .{ m.label, why });
            } else try w.print("pr-tier: {s}: not built: it and everything it depends on are as at the base\n", .{m.label});
        }
        try w.print("pr-tier: {d} of the {d} real-Mojo targets are built\n", .{ built, t.mojo.len });
        return text.items;
    }
};

pub const Outcome = union(enum) { ok: Tier, bad: []const u8 };

/// The tier of the checkout's HEAD against `base` (a revision), for the compiler `compiler` (a label).
pub fn plan(a: Allocator, exec: Exec, base: []const u8, compiler: []const u8) !Outcome {
    var r = Runner{ .a = a, .exec = exec };
    return .{ .ok = planOrFail(&r, base, compiler) catch |err| switch (err) {
        error.Failed => return .{ .bad = r.failure },
        else => return err,
    } };
}

const Failed = error{Failed};

const Runner = struct {
    a: Allocator,
    exec: Exec,
    failure: []const u8 = "",

    /// The standard output of `argv`; error.Failed, with `failure` set, when it does not exit 0.
    fn must(r: *Runner, argv: []const []const u8) ![]const u8 {
        const ran = try r.exec.run(r.a, argv);
        if (ran.ok) return ran.stdout;
        return r.fail("`{s}` failed", .{try std.mem.join(r.a, " ", argv)});
    }

    fn fail(r: *Runner, comptime fmt: []const u8, args: anytype) (Allocator.Error || Failed) {
        r.failure = std.fmt.allocPrint(r.a, fmt, args) catch return error.OutOfMemory;
        return error.Failed;
    }
};

/// The non-blank lines of `text`, trimmed.
fn lines(a: Allocator, text: []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len != 0) try list.append(t);
    }
    return list.items;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

const Hash = struct { label: []const u8, hash: []const u8 };

/// What is compared between the base and the head: the real-Mojo targets with their hashes, the buckconfig and the buck2 version.
const Side = struct { hashes: []const Hash, config: []const u8, version: []const u8 };

fn hashOf(hashes: []const Hash, label: []const u8) ?[]const u8 {
    for (hashes) |h| if (std.mem.eql(u8, h.label, label)) return h.hash;
    return null;
}

/// The side of the checkout as it is now, for the real-Mojo targets `mojo` (its own `uquery`).
fn readSide(r: *Runner, mojo: []const []const u8) !Side {
    var hashes = std.ArrayList(Hash).init(r.a);
    if (mojo.len != 0) {
        var argv = std.ArrayList([]const u8).init(r.a);
        try argv.appendSlice(&.{ buck2, "targets", "--show-target-hash", "--target-hash-file-mode=paths_and_contents", "--target-hash-recursive=true" });
        try argv.appendSlice(mojo);
        for (try lines(r.a, try r.must(argv.items))) |l| {
            var words = std.mem.tokenizeAny(u8, l, " \t");
            const label = words.next().?;
            const hash = words.next() orelse return r.fail("`buck2 targets --show-target-hash` printed {s}, not a target and its hash", .{l});
            if (words.next() != null) return r.fail("`buck2 targets --show-target-hash` printed {s}, not a target and its hash", .{l});
            try hashes.append(.{ .label = label, .hash = hash });
        }
    }
    const config = try r.must(&.{ buck2, "audit", "config", "--all-cells" });
    const version = try r.must(&.{ buck2, "--version" });
    return .{ .hashes = hashes.items, .config = config, .version = version };
}

/// The first changed file (`changed`, relative to the repository root) that a build file of the real-Mojo targets or of what
/// they depend on loads, or null.
fn changedRuleFile(r: *Runner, mojo_query: []const u8, changed: []const []const u8) !?[]const u8 {
    if (changed.len == 0) return null;
    const build_files = try lines(r.a, try r.must(&.{ buck2, "uquery", try std.fmt.allocPrint(r.a, "buildfile(deps({s}))", .{mojo_query}) }));
    // `buck2 audit includes` reads build files of this checkout; those of the external cells change only with their pins in the
    // buckconfig, which is compared whole.
    var ls = std.ArrayList([]const u8).init(r.a);
    try ls.appendSlice(&.{ "git", "ls-files", "--" });
    try ls.appendSlice(build_files);
    const tracked = try lines(r.a, try r.must(ls.items));
    if (tracked.len == 0) return null;
    var audit = std.ArrayList([]const u8).init(r.a);
    try audit.appendSlice(&.{ buck2, "audit", "includes" });
    try audit.appendSlice(tracked);
    const loaded = try lines(r.a, try r.must(audit.items));
    const top = trim(try r.must(&.{ "git", "rev-parse", "--show-toplevel" }));
    for (changed) |f| {
        const path = try std.fmt.allocPrint(r.a, "{s}/{s}", .{ top, f });
        for (loaded) |l| if (std.mem.eql(u8, l, path)) return f;
    }
    return null;
}

/// The checkout of the base and its side, or error.Failed (with `failure` set) when either fails.
fn baseSide(r: *Runner, base: []const u8, mojo_query: []const u8) !Side {
    _ = try r.must(&.{ "git", "checkout", "-q", "--detach", base });
    return readSide(r, try lines(r.a, try r.must(&.{ buck2, "uquery", mojo_query })));
}

/// The head checked out again, and HEAD made sure to be it.
fn restore(r: *Runner, head: []const u8) !void {
    _ = try r.must(&.{ "git", "checkout", "-q", "--detach", head });
    const back = trim(try r.must(&.{ "git", "rev-parse", "--verify", "HEAD^{commit}" }));
    if (!std.mem.eql(u8, back, head)) return r.fail("after reading the base the checkout is at {s}, not at {s}: nothing is built", .{ back, head });
}

/// The base's side, or null when it cannot be read (`failure` says why). The head is checked out again on every way out, an
/// error of the run included (then the error is returned whatever the restore did: the run fails, so nothing is built).
fn readBase(r: *Runner, base: []const u8, head: []const u8, mojo_query: []const u8) !?Side {
    const side = baseSide(r, base, mojo_query) catch |err| switch (err) {
        error.Failed => null,
        else => {
            restore(r, head) catch {};
            return err;
        },
    };
    const why = r.failure;
    try restore(r, head);
    r.failure = why;
    return side;
}

fn planOrFail(r: *Runner, base_rev: []const u8, compiler: []const u8) !Tier {
    const a = r.a;
    const head = trim(try r.must(&.{ "git", "rev-parse", "--verify", "HEAD^{commit}" }));
    const base = trim(r.must(&.{ "git", "rev-parse", "--verify", try std.fmt.allocPrint(a, "{s}^{{commit}}", .{base_rev}) }) catch |err| switch (err) {
        error.Failed => return r.fail("the base {s} is not a commit of this checkout (farm.yml checks out with fetch-depth: 2, so that HEAD^1 is here)", .{base_rev}),
        else => return err,
    });
    const unit = try lines(a, try r.must(&.{ buck2, "uquery", try std.fmt.allocPrint(a, "//... - rdeps(//..., {s})", .{compiler}) }));
    const mojo_query = try std.fmt.allocPrint(a, "//... ^ rdeps(//..., {s})", .{compiler});
    const mojo = try lines(a, try r.must(&.{ buck2, "uquery", mojo_query }));
    var tier = Tier{ .base = base, .head = head, .compiler = compiler, .unit = unit, .mojo = &.{} };
    if (mojo.len == 0) return tier;

    const now = try readSide(r, mojo);
    for (mojo) |m| if (hashOf(now.hashes, m) == null) return r.fail("`buck2 targets --show-target-hash` printed no hash for {s}", .{m});
    const changed = try lines(a, try r.must(&.{ "git", "diff", "--name-only", "--no-renames", base, head }));

    // One reason for every real-Mojo target, or null when each is judged by its own hash.
    var all: ?[]const u8 = null;
    var then: ?Side = null;
    if (try changedRuleFile(r, mojo_query, changed)) |f| {
        all = try std.fmt.allocPrint(a, "{s} changed, and the build files of the real-Mojo targets load it", .{f});
    } else {
        // The base: checked out, read, and the head checked out again whatever the read did.
        then = try readBase(r, base, head, mojo_query);
        const unreadable = r.failure;
        if (then) |old| {
            if (!std.mem.eql(u8, old.version, now.version)) {
                all = "buck2 at the base is another version";
            } else if (!std.mem.eql(u8, old.config, now.config)) {
                all = "the buckconfig differs from the base's (the external cells' pins are in it)";
            }
        } else all = try std.fmt.allocPrint(a, "the base could not be read ({s}), so every real-Mojo target is built", .{unreadable});
    }

    var verdicts = std.ArrayList(Target).init(a);
    for (mojo) |m| {
        const why: ?[]const u8 = if (all) |reason| reason else if (hashOf(then.?.hashes, m)) |old|
            (if (std.mem.eql(u8, old, hashOf(now.hashes, m).?)) null else "it, or something it depends on, differs from the base")
        else
            "the base has no such target";
        try verdicts.append(.{ .label = m, .why = why });
    }
    tier.mojo = verdicts.items;
    return tier;
}
