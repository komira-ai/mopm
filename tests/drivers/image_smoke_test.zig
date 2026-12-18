//! //:image_smoke_test: the smoke tests of the container image (tests/drivers/image_smoke.zig) against a fake docker. The fake is a
//! good image (the labels, the version, the tarball's binary, `user`, telemetry off, lessons that sync from the cache and print
//! their blocks); each test turns one of those wrong, or one docker command red, and requires the exact failure it causes and no
//! other. The lessons and the tarball are written to a scratch directory.

const std = @import("std");
const smoke = @import("image_smoke.zig");
const cp = @import("conda_pkg.zig");
const Allocator = std.mem.Allocator;
const Ran = smoke.Ran;

const image = "mopm-image:1.2.3-amd64";
const container = "c0ffee";
const good_labels = "{\"org.opencontainers.image.source\":\"https://github.com/komira-ai/mopm\",\"org.opencontainers.image.version\":\"1.2.3\",\"org.opencontainers.image.revision\":\"abc123\",\"org.opencontainers.image.title\":\"mopm\"}\n";

/// A docker that is a good image, each answer a field a test may change. Every command is recorded, joined by spaces.
const World = struct {
    a: Allocator,
    labels: Ran = .{ .code = 0, .text = good_labels },
    version: Ran = .{ .code = 0, .text = "mopm 1.2.3\n" },
    binary: Ran = .{ .code = 0, .text = "the mopm binary" },
    id: Ran = .{ .code = 0, .text = "uid=1000(user) gid=1000(user) groups=1000(user)\n" },
    pwd: Ran = .{ .code = 0, .text = "/home/user\n" },
    env: Ran = .{ .code = 0, .text = "false\n" },
    login: Ran = .{ .code = 0, .text = "false\n" },
    start: Ran = .{ .code = 0, .text = container ++ "\n" },
    mkdir: Ran = .{ .code = 0, .text = "" },
    copy: Ran = .{ .code = 0, .text = "" },
    chown: Ran = .{ .code = 0, .text = "" },
    sync: Ran = .{ .code = 0, .text = "installed 0 packages for linux-64 (mojo 1.0.0, 52 toolchain files) from the cache\n" },
    run: Ran = .{ .code = 0, .text = "Hello, world!\n" },
    test_: Ran = .{ .code = 0, .text = "\nPASS test_add (12 ms)\n1 passed\n" },
    build: Ran = .{ .code = 0, .text = "" },
    new_: Ran = .{ .code = 0, .text = "mopm new: example/default_mojo\n" },
    toml: Ran = .{ .code = 0, .text = "[package]\nname = \"example/default_mojo\"\n\n[toolchain]\nmojo = \"1.0.0\"\n" },
    lock: Ran = .{ .code = 0, .text = "" },
    default_sync: Ran = .{ .code = 0, .text = "installed 0 packages for linux-64 (mojo 1.0.0, 52 toolchain files) from the cache\n" },
    calls: std.ArrayList([]const u8),

    fn init(a: Allocator) World {
        return .{ .a = a, .calls = std.ArrayList([]const u8).init(a) };
    }

    fn docker(w: *World) smoke.Docker {
        return .{ .ctx = w, .runFn = answer };
    }

    fn answer(ctx: *anyopaque, a: Allocator, argv: []const []const u8, capture: smoke.Capture) anyerror!Ran {
        const w: *World = @ptrCast(@alignCast(ctx));
        const line = try std.mem.join(a, " ", argv);
        try w.calls.append(line);
        if (std.mem.eql(u8, line, "image inspect --format {{json .Config.Labels}} " ++ image)) return w.labels;
        if (std.mem.startsWith(u8, line, "run --rm --network none ")) {
            const cmd = line[(std.mem.indexOf(u8, line, image) orelse return error.NoImage) + image.len ..];
            if (std.mem.eql(u8, cmd, " mopm --version")) return w.version;
            if (std.mem.eql(u8, cmd, " cat /usr/local/bin/mopm")) {
                try std.testing.expectEqual(smoke.Capture.stdout, capture);
                return w.binary;
            }
            if (std.mem.eql(u8, cmd, " id")) return w.id;
            if (std.mem.eql(u8, cmd, " pwd")) return w.pwd;
            if (std.mem.eql(u8, cmd, " printenv MODULAR_TELEMETRY_ENABLED")) return w.env;
            if (std.mem.eql(u8, line, "run --rm --network none --env MODULAR_TELEMETRY_ENABLED=true " ++ image ++ " bash -l -c printenv MODULAR_TELEMETRY_ENABLED")) return w.login;
            if (std.mem.eql(u8, line, "run --rm --network none --detach " ++ image ++ " sleep infinity")) return w.start;
        }
        if (std.mem.eql(u8, line, "exec " ++ container ++ " mkdir -p /home/user/lessons")) return w.mkdir;
        if (std.mem.startsWith(u8, line, "cp ")) return w.copy;
        if (std.mem.startsWith(u8, line, "exec --user root " ++ container ++ " chown -R user:user /home/user/lessons/")) return w.chown;
        const fresh = "exec --workdir /home/user/lessons/default_mojo " ++ container ++ " ";
        if (std.mem.eql(u8, line, "exec --workdir /home/user/lessons " ++ container ++ " mopm new example/default_mojo --bin")) return w.new_;
        if (std.mem.eql(u8, line, fresh ++ "cat mopm.toml")) return w.toml;
        if (std.mem.eql(u8, line, fresh ++ "mopm lock")) return w.lock;
        if (std.mem.eql(u8, line, fresh ++ "mopm sync --locked")) return w.default_sync;
        if (std.mem.startsWith(u8, line, "exec --workdir /home/user/lessons/")) {
            const cmd = line[std.mem.indexOf(u8, line, " " ++ container ++ " ").? + container.len + 2 ..];
            if (std.mem.eql(u8, cmd, "mopm sync --locked")) return w.sync;
            if (std.mem.eql(u8, cmd, "mopm run src/main.mojo")) return w.run;
            if (std.mem.eql(u8, cmd, "mopm test")) return w.test_;
            if (std.mem.eql(u8, cmd, "mopm build")) return w.build;
        }
        if (std.mem.eql(u8, line, "rm --force " ++ container)) return .{ .code = 0, .text = "" };
        return .{ .code = 127, .text = try std.fmt.allocPrint(a, "the fake has no answer for `{s}`", .{line}) };
    }

    fn count(w: *World, prefix: []const u8) usize {
        var n: usize = 0;
        for (w.calls.items) |l| {
            if (std.mem.startsWith(u8, l, prefix)) n += 1;
        }
        return n;
    }
};

/// A scratch directory holding a tarball with the binary and a lessons directory of two lessons: `hello` (run) and `tests` (run
/// and test).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(a: Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        const root = try tmp.dir.realpathAlloc(a, ".");
        try writeTarball(a, tmp.dir, "mopm.tar.gz", &.{
            .{ .path = "mopm-1.2.3-linux-x86_64/LICENSE", .data = "license" },
            .{ .path = "mopm-1.2.3-linux-x86_64/mopm", .data = "the mopm binary", .mode = 0o755 },
        });
        try lessonAt(tmp.dir, "hello", "{\"actions\": {\"run\": \"mopm run src/main.mojo\"}}", "Text.\n\n```output run\nHello, world!\n```\n");
        try lessonAt(tmp.dir, "tests", "{\"actions\": {\"run\": \"mopm run src/main.mojo\", \"test\": \"mopm test\"}}", "```output run\nHello, world!\n```\n\n```output test\nPASS test_add (81 ms)\n1 passed\n```\n");
        try tmp.dir.writeFile("scaffold.zig", "/// The Mojo a new package gets.\npub const default_mojo = \"1.0.0\";\n");
        // A file beside the lessons is not a lesson.
        try tmp.dir.writeFile("lessons/README.md", "not a lesson");
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    fn opts(f: Fixture, a: Allocator) !smoke.Opts {
        return .{
            .image = image,
            .version = "1.2.3",
            .revision = "abc123",
            .tarball = try std.fs.path.join(a, &.{ f.root, "mopm.tar.gz" }),
            .lessons = try std.fs.path.join(a, &.{ f.root, "lessons" }),
            .scaffold = try std.fs.path.join(a, &.{ f.root, "scaffold.zig" }),
        };
    }
};

fn lessonAt(dir: std.fs.Dir, id: []const u8, json: []const u8, md: []const u8) !void {
    var buf: [256]u8 = undefined;
    try dir.makePath(try std.fmt.bufPrint(&buf, "lessons/{s}/project/src", .{id}));
    try dir.writeFile(try std.fmt.bufPrint(&buf, "lessons/{s}/lesson.json", .{id}), json);
    try dir.writeFile(try std.fmt.bufPrint(&buf, "lessons/{s}/lesson.md", .{id}), md);
    try dir.writeFile(try std.fmt.bufPrint(&buf, "lessons/{s}/project/src/main.mojo", .{id}), "def main():\n    print(\"Hello, world!\")\n");
}

fn writeTarball(a: Allocator, dir: std.fs.Dir, name: []const u8, entries: []const cp.Entry) !void {
    const tar = try cp.tar(a, entries);
    var out = std.ArrayList(u8).init(a);
    var fbs = std.io.fixedBufferStream(tar);
    try std.compress.gzip.compress(fbs.reader(), out.writer(), .{});
    try dir.writeFile(name, out.items);
}

/// The checks against `w`, and their failures.
fn run(a: Allocator, w: *World, o: smoke.Opts) !smoke.Checks {
    return smoke.smoke(a, w.docker(), o);
}

/// Exactly these failures, in this order.
fn expectFailures(checks: smoke.Checks, want: []const []const u8) !void {
    for (checks.failures.items) |f| std.debug.print("failure: {s}\n", .{f});
    try std.testing.expectEqual(want.len, checks.failures.items.len);
    for (want, checks.failures.items) |x, y| try std.testing.expectEqualStrings(x, y);
}

const Setup = struct {
    arena: std.heap.ArenaAllocator,
    fixture: Fixture,
    world: World,

    fn a(s: *Setup) Allocator {
        return s.arena.allocator();
    }
};

fn setup() !*Setup {
    const s = try std.testing.allocator.create(Setup);
    s.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    s.fixture = try Fixture.init(s.arena.allocator());
    s.world = World.init(s.arena.allocator());
    return s;
}

fn teardown(s: *Setup) void {
    s.fixture.deinit();
    s.arena.deinit();
    std.testing.allocator.destroy(s);
}

fn check(s: *Setup) !smoke.Checks {
    return run(s.a(), &s.world, try s.fixture.opts(s.a()));
}

test "a good image passes every check, every container has no network, and the lesson container is removed" {
    const s = try setup();
    defer teardown(s);
    const checks = try check(s);
    try expectFailures(checks, &.{});
    // labels, version, binary, id, pwd, two telemetry, lessons found, container, mkdir, the toolchain (new, pin, lock, sync),
    // then per lesson: copy, chown, sync, its actions (1 and 2) and the build.
    try std.testing.expectEqual(@as(usize, 7 + 3 + 4 + 2 * 4 + 1 + 2), checks.passed);
    for (s.world.calls.items) |l| {
        if (std.mem.startsWith(u8, l, "run ")) try std.testing.expect(std.mem.startsWith(u8, l, "run --rm --network none "));
    }
    try std.testing.expectEqual(@as(usize, 1), s.world.count("rm --force " ++ container));
    try std.testing.expectEqualStrings("rm --force " ++ container, s.world.calls.items[s.world.calls.items.len - 1]);
    // The lessons in order, each copied to its own directory.
    try std.testing.expectEqual(@as(usize, 1), s.world.count(try std.fmt.allocPrint(s.a(), "cp {s}/lessons/hello/project " ++ container ++ ":/home/user/lessons/hello", .{s.fixture.root})));
    try std.testing.expectEqual(@as(usize, 1), s.world.count(try std.fmt.allocPrint(s.a(), "cp {s}/lessons/tests/project " ++ container ++ ":/home/user/lessons/tests", .{s.fixture.root})));
    try std.testing.expectEqual(@as(usize, 1), s.world.count("exec --workdir /home/user/lessons/tests " ++ container ++ " mopm test"));
}

test "labels: a wrong version and revision are named; a missing label, no labels, an inspect that fails and text that is not JSON fail" {
    const s = try setup();
    defer teardown(s);
    s.world.labels = .{ .code = 0, .text = "{\"org.opencontainers.image.source\":\"https://github.com/komira-ai/mopm\",\"org.opencontainers.image.version\":\"1.2.2\",\"org.opencontainers.image.revision\":7}\n" };
    try expectFailures(try check(s), &.{"labels: source, version and revision: org.opencontainers.image.version is `1.2.2`, want `1.2.3`; org.opencontainers.image.revision is `(not a string)`, want `abc123`; "});

    s.world.labels = .{ .code = 0, .text = "{\"org.opencontainers.image.version\":\"1.2.3\",\"org.opencontainers.image.revision\":\"abc123\"}" };
    try expectFailures(try check(s), &.{"labels: source, version and revision: org.opencontainers.image.source is `(none)`, want `https://github.com/komira-ai/mopm`; "});

    s.world.labels = .{ .code = 0, .text = "null\n" };
    try expectFailures(try check(s), &.{"labels: source, version and revision: org.opencontainers.image.source is `(no labels)`, want `https://github.com/komira-ai/mopm`; org.opencontainers.image.version is `(no labels)`, want `1.2.3`; org.opencontainers.image.revision is `(no labels)`, want `abc123`; "});

    s.world.labels = .{ .code = 1, .text = "Error: No such image\n" };
    try expectFailures(try check(s), &.{"labels: source, version and revision: exit 1, printed:\nError: No such image\n"});

    s.world.labels = .{ .code = 0, .text = "<no value>\n" };
    try expectFailures(try check(s), &.{"labels: source, version and revision: not JSON: <no value>\n"});
}

test "version: another version, or a mopm that does not run, fails" {
    const s = try setup();
    defer teardown(s);
    s.world.version = .{ .code = 0, .text = "mopm 1.2.2\n" };
    try expectFailures(try check(s), &.{"version: mopm --version prints the release's version: want `mopm 1.2.3`; exit 0, printed:\nmopm 1.2.2\n"});
    s.world.version = .{ .code = 127, .text = "exec: \"mopm\": executable file not found in $PATH\n" };
    try expectFailures(try check(s), &.{"version: mopm --version prints the release's version: want `mopm 1.2.3`; exit 127, printed:\nexec: \"mopm\": executable file not found in $PATH\n"});
}

test "binary: another binary in the image, a binary that cannot be read, and a tarball without it fail" {
    const s = try setup();
    defer teardown(s);
    s.world.binary = .{ .code = 0, .text = "a rebuilt mopm" };
    const want_sha = try smoke.sha256Hex(s.a(), "the mopm binary");
    const got_sha = try smoke.sha256Hex(s.a(), "a rebuilt mopm");
    try expectFailures(try check(s), &.{try std.fmt.allocPrint(s.a(), "binary: /usr/local/bin/mopm is the verified tarball's mopm, byte for byte: sha256 {s}, the tarball's is {s}", .{ got_sha, want_sha })});

    s.world.binary = .{ .code = 1, .text = "" };
    try expectFailures(try check(s), &.{"binary: /usr/local/bin/mopm is the verified tarball's mopm, byte for byte: cat exited 1"});

    s.world.binary = .{ .code = 0, .text = "the mopm binary" };
    try writeTarball(s.a(), s.fixture.tmp.dir, "mopm.tar.gz", &.{.{ .path = "mopm-1.2.2-linux-x86_64/mopm", .data = "the mopm binary" }});
    const o = try s.fixture.opts(s.a());
    try expectFailures(try run(s.a(), &s.world, o), &.{try std.fmt.allocPrint(s.a(), "binary: /usr/local/bin/mopm is the verified tarball's mopm, byte for byte: {s} holds no mopm-1.2.3-<target>/mopm", .{o.tarball})});
}

test "tarballBinarySha256: the file mopm directly under mopm-<version>-<target>/, not a directory, another version's or a deeper one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tar = try cp.tar(a, &.{
        .{ .path = "mopm-1.2.3-linux-aarch64/share/mopm", .data = "deeper" },
        .{ .path = "mopm-1.2.2-linux-aarch64/mopm", .data = "older" },
        .{ .path = "mopm", .data = "at the top" },
        .{ .path = "other-1.2.3-x/mopm", .data = "another top" },
        .{ .path = "mopm-1.2.3-linux-aarch64/mopm", .data = "this one" },
    });
    var gz = std.ArrayList(u8).init(a);
    var fbs = std.io.fixedBufferStream(tar);
    try std.compress.gzip.compress(fbs.reader(), gz.writer(), .{});
    try std.testing.expectEqualStrings(try smoke.sha256Hex(a, "this one"), (try smoke.tarballBinarySha256(a, gz.items, "1.2.3")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try smoke.tarballBinarySha256(a, gz.items, "9.9.9"));
}

test "user: another uid, or another working directory, fails" {
    const s = try setup();
    defer teardown(s);
    s.world.id = .{ .code = 0, .text = "uid=0(root) gid=0(root) groups=0(root)\n" };
    try expectFailures(try check(s), &.{"user: the container runs as user (uid 1000, gid 1000): exit 0, printed:\nuid=0(root) gid=0(root) groups=0(root)\n"});
    s.world.id = .{ .code = 0, .text = "uid=1000(user) gid=1000(user)\n" };
    s.world.pwd = .{ .code = 0, .text = "/\n" };
    try expectFailures(try check(s), &.{"user: the working directory is /home/user: want `/home/user`; exit 0, printed:\n/\n"});
}

test "telemetry: left on in the image's environment, or not set by the login profile, fails" {
    const s = try setup();
    defer teardown(s);
    s.world.env = .{ .code = 1, .text = "" };
    try expectFailures(try check(s), &.{"telemetry: MODULAR_TELEMETRY_ENABLED is false in docker run: want `false`; exit 1, printed:\n"});
    s.world.env = .{ .code = 0, .text = "false\n" };
    s.world.login = .{ .code = 0, .text = "true\n" };
    try expectFailures(try check(s), &.{"telemetry: MODULAR_TELEMETRY_ENABLED is false in bash -l, even when the container was given true: want `false`; exit 0, printed:\ntrue\n"});
}

test "lessons: a sync that downloads fails and runs nothing more of the lesson; a sync that fails too" {
    const s = try setup();
    defer teardown(s);
    s.world.sync = .{ .code = 0, .text = "downloading mojo-compiler-1.0.0-0.conda (123 bytes)\n" };
    try expectFailures(try check(s), &.{
        "lesson hello: mopm sync --locked succeeds offline and downloads nothing: exit 0, printed:\ndownloading mojo-compiler-1.0.0-0.conda (123 bytes)\n",
        "lesson tests: mopm sync --locked succeeds offline and downloads nothing: exit 0, printed:\ndownloading mojo-compiler-1.0.0-0.conda (123 bytes)\n",
    });
    try std.testing.expectEqual(@as(usize, 0), s.world.count("exec --workdir /home/user/lessons/hello " ++ container ++ " mopm run"));
    s.world.calls.clearRetainingCapacity();
    s.world.sync = .{ .code = 1, .text = "mopm sync: cannot reach conda.mopm.dev\n" };
    const checks = try check(s);
    try std.testing.expectEqual(@as(usize, 2), checks.failures.items.len);
    try std.testing.expectEqualStrings("lesson hello: mopm sync --locked succeeds offline and downloads nothing: exit 1, printed:\nmopm sync: cannot reach conda.mopm.dev\n", checks.failures.items[0]);
    try std.testing.expectEqual(@as(usize, 0), s.world.count("exec --workdir /home/user/lessons/tests " ++ container ++ " mopm build"));
}

test "lessons: an action that prints another output, a test output with other timings passes, a build that fails" {
    const s = try setup();
    defer teardown(s);
    s.world.run = .{ .code = 0, .text = "Hello, Mojo!\n" };
    try expectFailures(try check(s), &.{
        "lesson hello: `mopm run src/main.mojo` exits 0 and prints the ```output run block of lesson.md: exit 0\n--- want\nHello, world!\n--- got\nHello, Mojo!\n---",
        "lesson tests: `mopm run src/main.mojo` exits 0 and prints the ```output run block of lesson.md: exit 0\n--- want\nHello, world!\n--- got\nHello, Mojo!\n---",
    });
    s.world.run = .{ .code = 0, .text = "Hello, world!\n" };
    s.world.build = .{ .code = 1, .text = "mojo: error: unable to find a linker\n" };
    try expectFailures(try check(s), &.{
        "lesson hello: mopm build links its programs: exit 1, printed:\nmojo: error: unable to find a linker\n",
        "lesson tests: mopm build links its programs: exit 1, printed:\nmojo: error: unable to find a linker\n",
    });
}

test "lessons: an action lesson.md shows no block for, an empty action and a lesson.json without actions fail" {
    const s = try setup();
    defer teardown(s);
    try lessonAt(s.fixture.tmp.dir, "hello", "{\"actions\": {\"run\": \"mopm run src/main.mojo\", \"repl\": \"  \"}}", "```output run\nHello, world!\n```\n\n```output repl\n```\n");
    try lessonAt(s.fixture.tmp.dir, "tests", "{\"actions\": {\"bench\": \"mopm run src/main.mojo\"}}", "```output run\nHello, world!\n```\n");
    try lessonAt(s.fixture.tmp.dir, "zero", "{\"title\": \"no actions\"}", "");
    try expectFailures(try check(s), &.{
        "lesson hello: `  ` exits 0 and prints the ```output repl block of lesson.md: the action is empty",
        "lesson tests: `mopm run src/main.mojo` exits 0 and prints the ```output bench block of lesson.md: lesson.md has no such block",
        "lesson zero: lesson.json has actions: no `actions` object",
    });
}

test "lessons: none to run, a container that does not start, and each setup command that fails stop what depends on it" {
    const s = try setup();
    defer teardown(s);
    s.world.start = .{ .code = 125, .text = "docker: Error response from daemon\n" };
    try expectFailures(try check(s), &.{"lessons: a container starts, with no network: exit 125, printed:\ndocker: Error response from daemon\n"});
    try std.testing.expectEqual(@as(usize, 0), s.world.count("rm --force"));
    s.world.start = .{ .code = 0, .text = container ++ "\n" };

    s.world.mkdir = .{ .code = 1, .text = "mkdir: Permission denied\n" };
    try expectFailures(try check(s), &.{"lessons: /home/user/lessons is made: exit 1, printed:\nmkdir: Permission denied\n"});
    try std.testing.expectEqual(@as(usize, 0), s.world.count("cp "));
    s.world.mkdir = .{ .code = 0, .text = "" };

    s.world.copy = .{ .code = 1, .text = "no space left\n" };
    try expectFailures(try check(s), &.{
        "lesson hello: its project/ is copied to /home/user/lessons/hello: exit 1, printed:\nno space left\n",
        "lesson tests: its project/ is copied to /home/user/lessons/tests: exit 1, printed:\nno space left\n",
    });
    // Nothing of a lesson that was not copied runs.
    try std.testing.expectEqual(@as(usize, 0), s.world.count("exec --user root"));
    s.world.copy = .{ .code = 0, .text = "" };

    s.world.chown = .{ .code = 1, .text = "chown: invalid user\n" };
    try expectFailures(try check(s), &.{
        "lesson hello: its directory is given to user: exit 1, printed:\nchown: invalid user\n",
        "lesson tests: its directory is given to user: exit 1, printed:\nchown: invalid user\n",
    });
    s.world.chown = .{ .code = 0, .text = "" };

    try s.fixture.tmp.dir.deleteTree("lessons/hello");
    try s.fixture.tmp.dir.deleteTree("lessons/tests");
    const o = try s.fixture.opts(s.a());
    try expectFailures(try run(s.a(), &s.world, o), &.{try std.fmt.allocPrint(s.a(), "lessons: there is a lesson to run: {s}", .{o.lessons})});
}

test "lessonIds: the directories, sorted, and no file" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.makePath("l/structs");
    try tmp.dir.makePath("l/hello");
    try tmp.dir.makePath("l/tests");
    try tmp.dir.writeFile("l/notes.txt", "");
    const ids = try smoke.lessonIds(a, try tmp.dir.realpathAlloc(a, "l"));
    try std.testing.expectEqual(@as(usize, 3), ids.len);
    try std.testing.expectEqualStrings("hello", ids[0]);
    try std.testing.expectEqualStrings("structs", ids[1]);
    try std.testing.expectEqualStrings("tests", ids[2]);
}

test "parseArgs: every flag read, --docker defaulted; an unknown flag, a flag without its value and a missing flag refused" {
    const full = [_][]const u8{ "--image", "i", "--version", "1.2.3", "--revision", "abc", "--tarball", "t.tgz", "--lessons", "l", "--scaffold", "s.zig" };
    const cli = smoke.parseArgs(&full).?;
    try std.testing.expectEqualStrings("i", cli.opts.image);
    try std.testing.expectEqualStrings("1.2.3", cli.opts.version);
    try std.testing.expectEqualStrings("abc", cli.opts.revision);
    try std.testing.expectEqualStrings("t.tgz", cli.opts.tarball);
    try std.testing.expectEqualStrings("l", cli.opts.lessons);
    try std.testing.expectEqualStrings("s.zig", cli.opts.scaffold);
    try std.testing.expectEqualStrings("docker", cli.docker);
    try std.testing.expectEqualStrings("podman", smoke.parseArgs(&(full ++ [_][]const u8{ "--docker", "podman" })).?.docker);
    try std.testing.expect(smoke.parseArgs(&(full ++ [_][]const u8{ "--network", "host" })) == null);
    try std.testing.expect(smoke.parseArgs(&(full ++ [_][]const u8{"--docker"})) == null);
    // Each required flag left out in turn.
    var i: usize = 0;
    while (i < full.len) : (i += 2) {
        const without = try std.mem.concat(std.testing.allocator, []const u8, &.{ full[0..i], full[i + 2 ..] });
        defer std.testing.allocator.free(without);
        try std.testing.expect(smoke.parseArgs(without) == null);
    }
}

test "verdict: exit 1 with the count when any check failed, 0 when none did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var checks = smoke.Checks.init(a);
    try checks.check("one", true, "");
    try checks.check("two", true, "");
    const good = try smoke.verdict(a, checks);
    try std.testing.expectEqual(@as(u8, 0), good.code);
    try std.testing.expectEqualStrings("every check passed (2)\n", good.line);
    try checks.check("three", false, "why");
    const bad = try smoke.verdict(a, checks);
    try std.testing.expectEqual(@as(u8, 1), bad.code);
    try std.testing.expectEqualStrings("1 check(s) failed, 2 passed\n", bad.line);
}

test "toolchain: an older Mojo pinned or preinstalled than mopm's default, a default the scaffold does not name, and a new, lock or sync that fails" {
    const s = try setup();
    defer teardown(s);
    // The image's mopm pins another Mojo than the code's default (a binary of another commit).
    s.world.toml = .{ .code = 0, .text = "[toolchain]\nmojo = \"0.9.0\"\n" };
    try expectFailures(try check(s), &.{"toolchain: a new project pins mopm's default Mojo 1.0.0 (src/core/scaffold.zig): exit 0, printed:\n[toolchain]\nmojo = \"0.9.0\"\n"});
    s.world.toml = .{ .code = 0, .text = "[toolchain]\nmojo = \"1.0.0\"\n" };
    // The default's toolchain is not in the cache (an older one was preinstalled): the sync downloads.
    s.world.default_sync = .{ .code = 0, .text = "downloading mojo-compiler-1.0.0-0.conda (91234567 bytes)\n" };
    try expectFailures(try check(s), &.{"toolchain: Mojo 1.0.0 is preinstalled: the new project syncs with --locked and downloads nothing: exit 0, printed:\ndownloading mojo-compiler-1.0.0-0.conda (91234567 bytes)\n"});
    s.world.default_sync = .{ .code = 1, .text = "mopm sync: no network\n" };
    try expectFailures(try check(s), &.{"toolchain: Mojo 1.0.0 is preinstalled: the new project syncs with --locked and downloads nothing: exit 1, printed:\nmopm sync: no network\n"});
    s.world.default_sync = .{ .code = 0, .text = "" };
    s.world.lock = .{ .code = 1, .text = "mopm lock: no network\n" };
    var calls_before = s.world.calls.items.len;
    try expectFailures(try check(s), &.{"toolchain: the new project locks offline: exit 1, printed:\nmopm lock: no network\n"});
    for (s.world.calls.items[calls_before..]) |l| try std.testing.expect(!std.mem.eql(u8, l, "exec --workdir /home/user/lessons/default_mojo " ++ container ++ " mopm sync --locked"));
    s.world.lock = .{ .code = 0, .text = "" };
    calls_before = s.world.calls.items.len;
    s.world.new_ = .{ .code = 1, .text = "mopm new: exists\n" };
    try expectFailures(try check(s), &.{"toolchain: mopm new makes a project in the image: exit 1, printed:\nmopm new: exists\n"});
    for (s.world.calls.items[calls_before..]) |l| try std.testing.expect(std.mem.indexOf(u8, l, "default_mojo " ++ container) == null);
    s.world.new_ = .{ .code = 0, .text = "" };
    // The lessons still run after a toolchain failure; a scaffold with no default stops only the toolchain checks.
    try s.fixture.tmp.dir.writeFile("scaffold.zig", "pub const default_mojo = \"\";\n");
    const o = try s.fixture.opts(s.a());
    try expectFailures(try run(s.a(), &s.world, o), &.{try std.fmt.allocPrint(s.a(), "toolchain: src/core/scaffold.zig names mopm's default Mojo: {s} has no `pub const default_mojo = \"<version>\"`", .{o.scaffold})});
}

test "defaultMojo: the quoted version of default_mojo; none when the constant is missing, empty or unterminated" {
    try std.testing.expectEqualStrings("1.3.0", smoke.defaultMojo("const x = 1;\npub const default_mojo = \"1.3.0\";\n").?);
    try std.testing.expectEqual(@as(?[]const u8, null), smoke.defaultMojo("pub const default_mojo_old = 1;\n"));
    try std.testing.expectEqual(@as(?[]const u8, null), smoke.defaultMojo("pub const default_mojo = \"\";"));
    try std.testing.expectEqual(@as(?[]const u8, null), smoke.defaultMojo("pub const default_mojo = \"1.3.0"));
}
