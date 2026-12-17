//! The smoke tests of mopm's container image (packaging/image/Dockerfile), run by release-image.yml on each architecture
//! against the image the runner's Docker loaded from the archive the build wrote, before the release is tagged. Every
//! container runs with no network (`--network none`), as the tutorial's sandboxes do.
//!
//!     image_smoke --image <ref> --version <v> --revision <commit> --tarball <mopm-v-target.tar.gz> --lessons <dir> --scaffold <file> [--docker <exe>]
//!
//!   --image     the loaded image (`docker load` of the archive)
//!   --version   the release's version: `mopm --version` must print `mopm <v>`, and the label org.opencontainers.image.version must be it
//!   --revision  the commit: the label org.opencontainers.image.revision must be it
//!   --tarball   the verified linux tarball of the release: /usr/local/bin/mopm in the image must be its `mopm-<v>-<target>/mopm`, byte for byte
//!   --lessons   tutorial/lessons: every lesson is copied in and run as the tutorial runs it
//!   --scaffold  src/core/scaffold.zig: its `default_mojo` is mopm's default Mojo, the one the image must hold
//!   --docker    the docker command line (default `docker`)
//!
//! The checks, each printed `ok` or `FAIL` with what differs; the program exits 1 when any fails, after running them all:
//!
//!   labels      org.opencontainers.image.source is https://github.com/komira-ai/mopm, version and revision are the ones given
//!   version     `mopm --version` prints `mopm <v>`
//!   binary      the sha256 of /usr/local/bin/mopm (read out with `cat`) is the sha256 of the tarball's binary
//!   user        `id` says uid 1000 (user), gid 1000 (user); `pwd` is /home/user
//!   telemetry   MODULAR_TELEMETRY_ENABLED is `false` in `docker run`, and in `bash -l` when the container was started with it
//!               `true` (so /etc/profile.d/mopm.sh sets it, for a sandbox that does not pass on the image's environment)
//!   toolchain   in the container of the lessons: `mopm new` makes a project that pins mopm's default Mojo (`default_mojo` of
//!               src/core/scaffold.zig, read here, never written down twice), and that project locks and syncs with
//!               --locked and downloads nothing: the image holds the default toolchain, not an older one
//!   lessons     in one container: each lesson's project/ copied to /home/user/lessons/<id> and given to `user`, then
//!               `mopm sync --locked` exits 0 and downloads nothing (the toolchain is the image's cache), each action of
//!               lesson.json exits 0 and prints its block of lesson.md (lesson_output.zig `sameOutput`), and `mopm build`
//!               exits 0 (`mojo build` links a program in the image)
//!
//! Docker is reached through `Docker`, so image_smoke_test.zig drives every check, the command line (`parseArgs`) and the
//! exit status (`verdict`) against a fake; image_smoke_main.zig is the program, which runs docker as a process.

const std = @import("std");
const lesson_output = @import("lesson_output.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The source label: the repository the image is built from (ghcr.io links the package to it).
pub const source = "https://github.com/komira-ai/mopm";
/// Where the binary is in the image.
pub const binary_path = "/usr/local/bin/mopm";
/// Where the lessons are copied, as the tutorial's sandbox template copies them.
pub const lessons_dir = "/home/user/lessons";

/// What one docker command did: its exit status (255 for a signal) and what it printed (standard output, and standard
/// error too unless only standard output was asked for).
pub const Ran = struct { code: u8, text: []const u8 };

/// What a command's text holds: both streams in the order written, or standard output alone (the bytes of a file).
pub const Capture = enum { both, stdout };

/// The docker command line.
pub const Docker = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, a: Allocator, argv: []const []const u8, capture: Capture) anyerror!Ran,

    pub fn run(d: Docker, a: Allocator, argv: []const []const u8, capture: Capture) !Ran {
        return d.runFn(d.ctx, a, argv, capture);
    }
};

pub const Opts = struct {
    image: []const u8,
    version: []const u8,
    revision: []const u8,
    tarball: []const u8,
    lessons: []const u8,
    /// src/core/scaffold.zig: its `default_mojo` is the Mojo the image must have preinstalled.
    scaffold: []const u8,
};

/// The checks that failed, each `<check>: <what differs>`; every check is printed as it is decided.
pub const Checks = struct {
    a: Allocator,
    failures: std.ArrayList([]const u8),
    passed: usize = 0,

    pub fn init(a: Allocator) Checks {
        return .{ .a = a, .failures = std.ArrayList([]const u8).init(a) };
    }

    pub fn check(self: *Checks, name: []const u8, ok: bool, detail: []const u8) !void {
        if (ok) {
            std.debug.print("ok   {s}\n", .{name});
            self.passed += 1;
            return;
        }
        std.debug.print("FAIL {s}: {s}\n", .{ name, detail });
        try self.failures.append(try std.fmt.allocPrint(self.a, "{s}: {s}", .{ name, detail }));
    }
};

/// The sha256 (hex) of `mopm-<version>-<target>/mopm` in the gzip-compressed tar `tgz`, or null when it holds none.
pub fn tarballBinarySha256(a: Allocator, tgz: []const u8, version: []const u8) !?[]const u8 {
    var fbs = std.io.fixedBufferStream(tgz);
    var gz = std.compress.gzip.decompressor(fbs.reader());
    var name_buf: [std.fs.MAX_PATH_BYTES]u8 = undefined;
    var link_buf: [std.fs.MAX_PATH_BYTES]u8 = undefined;
    var it = std.tar.iterator(gz.reader(), .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    const top = try std.fmt.allocPrint(a, "mopm-{s}-", .{version});
    while (try it.next()) |f| {
        if (f.kind != .file) continue;
        const slash = std.mem.indexOfScalar(u8, f.name, '/') orelse continue;
        if (!std.mem.startsWith(u8, f.name, top) or !std.mem.eql(u8, f.name[slash..], "/mopm")) continue;
        var bytes = std.ArrayList(u8).init(a);
        try f.writeAll(bytes.writer());
        return try sha256Hex(a, bytes.items);
    }
    return null;
}

pub fn sha256Hex(a: Allocator, bytes: []const u8) ![]const u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return std.fmt.allocPrint(a, "{s}", .{std.fmt.fmtSliceHexLower(&d)});
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// `docker run --rm --network none <extra...> <image> <cmd...>`.
fn runIn(c: *Ctx, extra: []const []const u8, cmd: []const []const u8, capture: Capture) !Ran {
    var argv = std.ArrayList([]const u8).init(c.a);
    try argv.appendSlice(&.{ "run", "--rm", "--network", "none" });
    try argv.appendSlice(extra);
    try argv.append(c.o.image);
    try argv.appendSlice(cmd);
    return c.d.run(c.a, argv.items, capture);
}

/// What a command did, for a failure's detail.
fn said(a: Allocator, r: Ran) ![]const u8 {
    return std.fmt.allocPrint(a, "exit {d}, printed:\n{s}", .{ r.code, r.text });
}

const Ctx = struct { a: Allocator, d: Docker, o: Opts, checks: *Checks };

/// A run whose trimmed text must be exactly `want`.
fn expectText(c: *Ctx, name: []const u8, extra: []const []const u8, cmd: []const []const u8, want: []const u8) !void {
    const r = try runIn(c, extra, cmd, .both);
    const ok = r.code == 0 and std.mem.eql(u8, trim(r.text), want);
    try c.checks.check(name, ok, if (ok) "" else try std.fmt.allocPrint(c.a, "want `{s}`; {s}", .{ want, try said(c.a, r) }));
}

fn labels(c: *Ctx) !void {
    const name = "labels: source, version and revision";
    const r = try c.d.run(c.a, &.{ "image", "inspect", "--format", "{{json .Config.Labels}}", c.o.image }, .stdout);
    if (r.code != 0) return c.checks.check(name, false, try said(c.a, r));
    const doc = std.json.parseFromSliceLeaky(std.json.Value, c.a, trim(r.text), .{}) catch return c.checks.check(name, false, try std.fmt.allocPrint(c.a, "not JSON: {s}", .{r.text}));
    var wrong = std.ArrayList(u8).init(c.a);
    const want = [_][2][]const u8{
        .{ "org.opencontainers.image.source", source },
        .{ "org.opencontainers.image.version", c.o.version },
        .{ "org.opencontainers.image.revision", c.o.revision },
    };
    for (want) |w| {
        const got: []const u8 = if (doc == .object) blk: {
            const v = doc.object.get(w[0]) orelse break :blk "(none)";
            break :blk if (v == .string) v.string else "(not a string)";
        } else "(no labels)";
        if (!std.mem.eql(u8, got, w[1])) try wrong.writer().print("{s} is `{s}`, want `{s}`; ", .{ w[0], got, w[1] });
    }
    try c.checks.check(name, wrong.items.len == 0, wrong.items);
}

fn binary(c: *Ctx, tgz: []const u8) !void {
    const name = "binary: " ++ binary_path ++ " is the verified tarball's mopm, byte for byte";
    const want = (try tarballBinarySha256(c.a, tgz, c.o.version)) orelse
        return c.checks.check(name, false, try std.fmt.allocPrint(c.a, "{s} holds no mopm-{s}-<target>/mopm", .{ c.o.tarball, c.o.version }));
    const r = try runIn(c, &.{}, &.{ "cat", binary_path }, .stdout);
    if (r.code != 0) return c.checks.check(name, false, try std.fmt.allocPrint(c.a, "cat exited {d}", .{r.code}));
    const got = try sha256Hex(c.a, r.text);
    try c.checks.check(name, std.mem.eql(u8, got, want), try std.fmt.allocPrint(c.a, "sha256 {s}, the tarball's is {s}", .{ got, want }));
}

fn user(c: *Ctx) !void {
    const name = "user: the container runs as user (uid 1000, gid 1000)";
    const r = try runIn(c, &.{}, &.{"id"}, .both);
    const ok = r.code == 0 and std.mem.startsWith(u8, r.text, "uid=1000(user) gid=1000(user)");
    try c.checks.check(name, ok, if (ok) "" else try said(c.a, r));
    try expectText(c, "user: the working directory is /home/user", &.{}, &.{"pwd"}, "/home/user");
}

fn telemetry(c: *Ctx) !void {
    try expectText(c, "telemetry: MODULAR_TELEMETRY_ENABLED is false in docker run", &.{}, &.{ "printenv", "MODULAR_TELEMETRY_ENABLED" }, "false");
    try expectText(c, "telemetry: MODULAR_TELEMETRY_ENABLED is false in bash -l, even when the container was given true", &.{ "--env", "MODULAR_TELEMETRY_ENABLED=true" }, &.{ "bash", "-l", "-c", "printenv MODULAR_TELEMETRY_ENABLED" }, "false");
}

/// The lesson ids under `root`, sorted: each directory.
pub fn lessonIds(a: Allocator, root: []const u8) ![]const []const u8 {
    var dir = try std.fs.cwd().openDir(root, .{ .iterate = true });
    defer dir.close();
    var ids = std.ArrayList([]const u8).init(a);
    var it = dir.iterate();
    while (try it.next()) |e| {
        if (e.kind == .directory) try ids.append(try a.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return ids.items;
}

/// `docker exec [--user root] [--workdir <dir>] <container> <cmd...>`.
fn exec(c: *Ctx, container: []const u8, root: bool, workdir: ?[]const u8, cmd: []const []const u8) !Ran {
    var argv = std.ArrayList([]const u8).init(c.a);
    try argv.append("exec");
    if (root) try argv.appendSlice(&.{ "--user", "root" });
    if (workdir) |w| try argv.appendSlice(&.{ "--workdir", w });
    try argv.append(container);
    try argv.appendSlice(cmd);
    return c.d.run(c.a, argv.items, .both);
}

/// A command that must exit 0, as a check.
fn mustExec(c: *Ctx, name: []const u8, container: []const u8, root: bool, workdir: ?[]const u8, cmd: []const []const u8) !bool {
    const r = try exec(c, container, root, workdir, cmd);
    try c.checks.check(name, r.code == 0, try said(c.a, r));
    return r.code == 0;
}

fn lessons(c: *Ctx) !void {
    const a = c.a;
    const ids = try lessonIds(a, c.o.lessons);
    try c.checks.check("lessons: there is a lesson to run", ids.len != 0, c.o.lessons);
    if (ids.len == 0) return;
    const started = try runIn(c, &.{"--detach"}, &.{ "sleep", "infinity" }, .stdout);
    try c.checks.check("lessons: a container starts, with no network", started.code == 0, try said(a, started));
    if (started.code != 0) return;
    // `docker run --rm` could not be used here: one container holds every lesson, and is removed whatever happens.
    const container = trim(started.text);
    defer if (c.d.run(a, &.{ "rm", "--force", container }, .both)) |_| {} else |_| {};
    if (!try mustExec(c, "lessons: " ++ lessons_dir ++ " is made", container, false, null, &.{ "mkdir", "-p", lessons_dir })) return;
    try toolchain(c, container);
    for (ids) |id| try lesson(c, container, id);
}

/// The `default_mojo` of src/core/scaffold.zig's text, or null.
pub fn defaultMojo(scaffold: []const u8) ?[]const u8 {
    const key = "pub const default_mojo = \"";
    const at = (std.mem.indexOf(u8, scaffold, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, scaffold, at, '"') orelse return null;
    if (end == at) return null;
    return scaffold[at..end];
}

/// The project `mopm new` makes in the image pins mopm's default Mojo, and that toolchain is the image's: it syncs with no download.
fn toolchain(c: *Ctx, container: []const u8) !void {
    const a = c.a;
    const want = defaultMojo(try std.fs.cwd().readFileAlloc(a, c.o.scaffold, 1 << 20)) orelse
        return c.checks.check("toolchain: src/core/scaffold.zig names mopm's default Mojo", false, try std.fmt.allocPrint(a, "{s} has no `pub const default_mojo = \"<version>\"`", .{c.o.scaffold}));
    const dir = lessons_dir ++ "/default_mojo";
    if (!try mustExec(c, "toolchain: mopm new makes a project in the image", container, false, lessons_dir, &.{ "mopm", "new", "example/default_mojo", "--bin" })) return;
    const toml = try exec(c, container, false, dir, &.{ "cat", "mopm.toml" });
    const pin = try std.fmt.allocPrint(a, "\nmojo = \"{s}\"\n", .{want});
    try c.checks.check(try std.fmt.allocPrint(a, "toolchain: a new project pins mopm's default Mojo {s} (src/core/scaffold.zig)", .{want}), toml.code == 0 and std.mem.indexOf(u8, toml.text, pin) != null, try said(a, toml));
    if (!try mustExec(c, "toolchain: the new project locks offline", container, false, dir, &.{ "mopm", "lock" })) return;
    const synced = try exec(c, container, false, dir, &.{ "mopm", "sync", "--locked" });
    const ok = synced.code == 0 and std.mem.indexOf(u8, synced.text, "downloading ") == null;
    try c.checks.check(try std.fmt.allocPrint(a, "toolchain: Mojo {s} is preinstalled: the new project syncs with --locked and downloads nothing", .{want}), ok, try said(a, synced));
}

fn lesson(c: *Ctx, container: []const u8, id: []const u8) !void {
    const a = c.a;
    const here = try std.fs.path.join(a, &.{ c.o.lessons, id });
    const dest = try std.fmt.allocPrint(a, "{s}/{s}", .{ lessons_dir, id });
    const copied = try c.d.run(a, &.{ "cp", try std.fs.path.join(a, &.{ here, "project" }), try std.fmt.allocPrint(a, "{s}:{s}", .{ container, dest }) }, .both);
    try c.checks.check(try std.fmt.allocPrint(a, "lesson {s}: its project/ is copied to {s}", .{ id, dest }), copied.code == 0, try said(a, copied));
    if (copied.code != 0) return;
    if (!try mustExec(c, try std.fmt.allocPrint(a, "lesson {s}: its directory is given to user", .{id}), container, true, null, &.{ "chown", "-R", "user:user", dest })) return;

    const synced = try exec(c, container, false, dest, &.{ "mopm", "sync", "--locked" });
    const downloads = std.mem.indexOf(u8, synced.text, "downloading ") != null;
    const sync_ok = synced.code == 0 and !downloads;
    try c.checks.check(try std.fmt.allocPrint(a, "lesson {s}: mopm sync --locked succeeds offline and downloads nothing", .{id}), sync_ok, try said(a, synced));
    if (!sync_ok) return;

    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ here, "lesson.json" }), 1 << 20), .{});
    const shown = try lesson_output.outputBlocks(a, try std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ here, "lesson.md" }), 1 << 20));
    const actions = if (doc == .object) doc.object.get("actions") else null;
    if (actions == null or actions.? != .object) return c.checks.check(try std.fmt.allocPrint(a, "lesson {s}: lesson.json has actions", .{id}), false, "no `actions` object");
    var it = actions.?.object.iterator();
    while (it.next()) |e| {
        const action = if (e.value_ptr.* == .string) e.value_ptr.string else "";
        const name = try std.fmt.allocPrint(a, "lesson {s}: `{s}` exits 0 and prints the ```output {s} block of lesson.md", .{ id, action, e.key_ptr.* });
        const want = (lesson_output.find(shown.blocks, e.key_ptr.*) orelse {
            try c.checks.check(name, false, "lesson.md has no such block");
            continue;
        }).text;
        var words = std.ArrayList([]const u8).init(a);
        var split = std.mem.tokenizeScalar(u8, action, ' ');
        while (split.next()) |w| try words.append(w);
        if (words.items.len == 0) {
            try c.checks.check(name, false, "the action is empty");
            continue;
        }
        const r = try exec(c, container, false, dest, words.items);
        const ok = r.code == 0 and try lesson_output.sameOutput(a, want, r.text);
        try c.checks.check(name, ok, try std.fmt.allocPrint(a, "exit {d}\n--- want\n{s}--- got\n{s}---", .{ r.code, want, r.text }));
    }
    _ = try mustExec(c, try std.fmt.allocPrint(a, "lesson {s}: mopm build links its programs", .{id}), container, false, dest, &.{ "mopm", "build" });
}

/// Every check, against `d`; the tarball is read from the file `o.tarball`.
pub fn smoke(a: Allocator, d: Docker, o: Opts) !Checks {
    var checks = Checks.init(a);
    var c = Ctx{ .a = a, .d = d, .o = o, .checks = &checks };
    try labels(&c);
    try expectText(&c, "version: mopm --version prints the release's version", &.{}, &.{ "mopm", "--version" }, try std.fmt.allocPrint(a, "mopm {s}", .{o.version}));
    try binary(&c, try std.fs.cwd().readFileAlloc(a, o.tarball, 1 << 30));
    try user(&c);
    try telemetry(&c);
    try lessons(&c);
    return checks;
}

/// The real docker: the program `exe`, in this process's environment.
/// The command line: the options, and the docker command (`--docker`, default `docker`).
pub const Cli = struct { opts: Opts, docker: []const u8 = "docker" };

pub const usage = "usage: image_smoke --image <ref> --version <v> --revision <commit> --tarball <tgz> --lessons <dir> --scaffold <file> [--docker <exe>]\n";

/// The command line `args` (without the program's name), or null when a flag is unknown, lacks its value, or a required one is missing.
pub fn parseArgs(args: []const []const u8) ?Cli {
    var cli = Cli{ .opts = .{ .image = "", .version = "", .revision = "", .tarball = "", .lessons = "", .scaffold = "" } };
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return null;
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--image")) {
            cli.opts.image = v;
        } else if (std.mem.eql(u8, k, "--version")) {
            cli.opts.version = v;
        } else if (std.mem.eql(u8, k, "--revision")) {
            cli.opts.revision = v;
        } else if (std.mem.eql(u8, k, "--tarball")) {
            cli.opts.tarball = v;
        } else if (std.mem.eql(u8, k, "--lessons")) {
            cli.opts.lessons = v;
        } else if (std.mem.eql(u8, k, "--scaffold")) {
            cli.opts.scaffold = v;
        } else if (std.mem.eql(u8, k, "--docker")) {
            cli.docker = v;
        } else return null;
    }
    const o = cli.opts;
    if (o.image.len == 0 or o.version.len == 0 or o.revision.len == 0 or o.tarball.len == 0 or o.lessons.len == 0 or o.scaffold.len == 0) return null;
    return cli;
}

/// The last line the program prints, and its exit status: 1 when any check failed, else 0.
pub fn verdict(a: Allocator, checks: Checks) !struct { line: []const u8, code: u8 } {
    if (checks.failures.items.len != 0) return .{ .line = try std.fmt.allocPrint(a, "{d} check(s) failed, {d} passed\n", .{ checks.failures.items.len, checks.passed }), .code = 1 };
    return .{ .line = try std.fmt.allocPrint(a, "every check passed ({d})\n", .{checks.passed}), .code = 0 };
}
