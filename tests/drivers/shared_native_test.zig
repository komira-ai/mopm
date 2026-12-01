//! End-to-end test of a package that ships its own shared library, built by another rule (`[native.<id>]` with
//! `kind = "shared"`, `mode = "load"`, `provided = true`): the package opens the library itself by its bare name
//! (`dlopen("libanswer.so")` on Linux, `dlopen("libanswer.dylib")` on a Mac), and the only thing that lets it find the library
//! is the run path mopm gives every program it links.
//!
//! What it does, with the built `mopm`, the fake registry and a real library and real programs (tests/shared_native):
//!   0. plans the package as a workspace (`mopm lock`, then `mopm plan --unit-graph --locked` for each of the three subdirs): the
//!      graph has a provided `native` unit named for each platform, and the package's library unit lists it as built and loaded;
//!   1. packs a package `example/answer` with `mopm pack --native answer=<subdir>:<library>`, the library being a real shared
//!      library for the host (libanswer.so, or libanswer.dylib on a Mac) that exports `mopm_answer`, which returns 4242, given
//!      under the name the host's graph gave it;
//!   2. serves the packed file from the fake registry, with its sparse index line and repodata.json entry;
//!   3. in a project that needs "example/answer", runs `mopm lock`, then `mopm sync` (the stand-in toolchain closure of
//!      conda_pkg.zig `fakeToolchain`: the farm cannot download the real one), which installs the package into .mopm/env;
//!   4. copies a program into .mopm/env/bin that dlopens the library by its bare name, and one linked against it, and runs
//!      each with an empty environment.
//!
//! What can go red, and why:
//! - `mopm plan --unit-graph --locked --subdir <s>` exits 0 and its graph has `native:example/answer/answer` with
//!   `"provided": true`, `soname` and `outputs` `libanswer.so` (linux-64, linux-aarch64) or `libanswer.dylib` (osx-arm64), and the library unit
//!   lists it with `built`, `"mode": "load"` and no `kind` (a mopm that plans only static member natives refuses the package);
//! - `mopm pack` prints `  native libanswer.<ext> sha256 <hex> size <n>` for the library, with the digest and length of the bytes
//!   it was given, and exits 0 (a packer that refuses `kind = "shared"`, or packs other bytes, fails);
//! - the lock's native entry for the package names the host's file (`libanswer.so`, `libanswer.dylib` on a Mac, though the
//!   registry's index names the Linux file only) and pins the sha256 of the library bytes;
//! - `.mopm/env/lib/libanswer.<ext>` holds exactly the library's bytes;
//! - the program, started with an empty environment (no LD_LIBRARY_PATH, no DYLD_*, nothing), prints `answer 4242`, which only
//!   the installed library computes: the loader found it through the program's run path, `<program dir>/../lib`;
//! - a program linked against the library (what a consumer of a `mode = "link"` native is) prints `answer 4242` from
//!   .mopm/env/bin, and does not start from a directory with no `../lib` beside it;
//! - the same program asked for a library nobody installed exits non-zero, and the same program copied to a directory with no
//!   `../lib` beside it cannot open `libanswer.<ext>`: the library is not found through some path of the machine, only through the
//!   run path;
//! - `mopm build --print-cmd` of a program in the project names the installed `lib` directory as a run path
//!   (`-Xlinker -rpath -Xlinker <absolute .mopm/env>/lib`), the same run path the test program has;
//! - a library changed in the installed environment (one byte) is found by `mopm sync --locked`: it says on stderr which file has
//!   which digest against the lock's pin, installs again, and the library is the packed one afterwards.
//!
//! The same file runs on a Mac (BUCK `shared_native_macos`): the library is a .dylib, the program's run path is
//! `@executable_path/../lib`, and the lock names libanswer.dylib.

const std = @import("std");
const builtin = @import("builtin");
const h = @import("harness.zig");
const cp = @import("conda_pkg.zig");
const Allocator = std.mem.Allocator;
const fs = std.fs;

const ext = if (builtin.os.tag == .macos) "dylib" else "so";
const lib_name = "libanswer." ++ ext;
/// The soname the registry's index lists: the base (Linux) name, whatever the host.
const index_soname = "libanswer.so";
const build_tag = "mojo1.0.0_0";
const conda_name = "mojo-example.answer-1.0.0-" ++ build_tag ++ ".conda";

const Out = struct { code: u8, stdout: []u8, stderr: []u8 };

/// `mopm <args>` in `cwd`, with `env`.
fn mopm(a: Allocator, exe: []const u8, env: *const std.process.EnvMap, cwd: []const u8, args: []const []const u8) !Out {
    const argv = try a.alloc([]const u8, args.len + 1);
    argv[0] = exe;
    @memcpy(argv[1..], args);
    const r = try std.process.Child.run(.{ .allocator = a, .argv = argv, .cwd = cwd, .env_map = env, .max_output_bytes = 1 << 22 });
    return .{ .code = switch (r.term) {
        .Exited => |c| c,
        else => 255,
    }, .stdout = r.stdout, .stderr = r.stderr };
}

fn detail(a: Allocator, r: Out) []const u8 {
    return h.fmt(a, "exit {d}\n{s}\n{s}", .{ r.code, r.stdout, r.stderr }) catch "";
}

/// The text after `key ` on the line `  <key> <value>` of `mopm pack`'s output.
fn valueOf(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " ");
        if (std.mem.startsWith(u8, t, key) and t.len > key.len and t[key.len] == ' ') return t[key.len + 1 ..];
    }
    return null;
}

/// `bytes` at `path` as an executable file, its directories made.
fn writeExecutable(path: []const u8, bytes: []const u8) !void {
    if (fs.path.dirname(path)) |d| try fs.cwd().makePath(d);
    const f = try fs.cwd().createFile(path, .{ .mode = 0o755 });
    defer f.close();
    try f.writeAll(bytes);
}

/// The unit of `graph` (a unit graph's JSON) whose id is `id`, or null.
fn unitOf(graph: std.json.Value, id: []const u8) ?std.json.Value {
    if (graph != .object) return null;
    const units = graph.object.get("units") orelse return null;
    if (units != .array) return null;
    for (units.array.items) |u| {
        if (std.mem.eql(u8, h.jsonString(u, "id") orelse "", id)) return u;
    }
    return null;
}

/// Why the graph of example/answer for a subdir does not carry the provided shared native named `soname`, or null.
fn graphProblem(a: Allocator, text: []const u8, soname: []const u8) !?[]const u8 {
    const g = h.parseJson(a, text) catch return "the graph is not JSON";
    const nu = unitOf(g, native_unit) orelse return "no unit " ++ native_unit;
    if (!std.mem.eql(u8, h.jsonString(nu, "kind") orelse "", "native")) return "the native unit is not kind native";
    if (!std.mem.eql(u8, h.jsonString(nu, "soname") orelse "", soname)) return try h.fmt(a, "the native unit's soname is not {s}", .{soname});
    const provided = nu.object.get("provided") orelse return "the native unit does not say provided";
    if (provided != .bool or !provided.bool) return "the native unit is not provided = true";
    const outputs = nu.object.get("outputs") orelse return "the native unit has no outputs";
    if (outputs != .array or outputs.array.items.len != 1 or outputs.array.items[0] != .string or !std.mem.eql(u8, outputs.array.items[0].string, soname)) {
        return try h.fmt(a, "the native unit's outputs are not [{s}]", .{soname});
    }
    const lib = unitOf(g, "example/answer@1.0.0#mojo1.0.0/lib") orelse return "no library unit";
    const natives = lib.object.get("natives") orelse return "the library unit lists no natives";
    if (natives != .array or natives.array.items.len != 1) return "the library unit does not list one native";
    const n = natives.array.items[0];
    if (!std.mem.eql(u8, h.jsonString(n, "soname") orelse "", soname)) return "the library unit's native has another soname";
    if (!std.mem.eql(u8, h.jsonString(n, "built") orelse "", native_unit)) return "the library unit's native is not built by " ++ native_unit;
    if (!std.mem.eql(u8, h.jsonString(n, "mode") orelse "", "load")) return "the library unit's native is not mode load";
    if (n.object.get("kind") != null) return "the library unit's native names a kind (a shared one names none)";
    return null;
}

const native_unit = "native:example/answer/answer";

/// Runs the program at `path` with an empty environment, asking it for the library `name`.
fn probe(a: Allocator, path: []const u8, name: []const u8) !h.Ran {
    var empty = std.process.EnvMap.init(a);
    return h.run(a, &.{ path, name }, &empty, .{});
}

/// The lock's native entry of example/answer: its soname and sha256.
const LockedNative = struct { soname: []const u8, sha256: []const u8 };

fn lockedNative(a: Allocator, lock_text: []const u8) ?LockedNative {
    const v = h.parseJson(a, lock_text) catch return null;
    if (v != .object) return null;
    const packages = v.object.get("packages") orelse return null;
    if (packages != .array) return null;
    for (packages.array.items) |p| {
        if (!std.mem.eql(u8, h.jsonString(p, "name") orelse "", "example/answer")) continue;
        if (p != .object) return null;
        const natives = p.object.get("native") orelse return null;
        if (natives != .array or natives.array.items.len != 1) return null;
        const n = natives.array.items[0];
        return .{ .soname = h.jsonString(n, "soname") orelse return null, .sha256 = h.jsonString(n, "sha256") orelse return null };
    }
    return null;
}

test "a package's own shared library is packed, locked, installed, and found by a program through its run path alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rep = h.Report{};
    run(a, &rep, try h.tmpPath(a, &tmp)) catch |e| switch (e) {
        error.Fatal => {},
        else => return e,
    };
    try rep.finish();
}

fn run(a: Allocator, rep: *h.Report, work: []const u8) !void {
    const subdir = cp.hostSubdir();
    const mopm_exe = try h.toolPath(a, "MOPM");
    const fake_exe = try h.toolPath(a, "MOPM_FAKE_REGISTRY");
    const probe_exe_bytes = try h.readFile(a, try h.toolPath(a, "SHARED_NATIVE_PROBE"));
    const lib_bytes = try h.readFile(a, try h.toolPath(a, "SHARED_NATIVE_LIB"));
    const lib_sha = try cp.sha256Hex(a, lib_bytes);

    // mopm runs with this process's environment, minus anything that names another environment, and a HOME of its own.
    var env = try h.environ(a);
    env.remove("CONDA_PREFIX");
    env.remove("MODULAR_HOME");
    try env.put("HOME", try h.join(a, &.{ work, "home" }));

    // The fake registry, and the stand-in toolchain closure its channel serves.
    const fake_dir = try h.join(a, &.{ work, "fake" });
    try fs.cwd().makePath(fake_dir);
    var fake = try h.Fake.start(a, fake_exe, fake_dir);
    defer fake.close();
    const toolchain = try cp.fakeToolchain(a, fake_dir, fake.base, "channel/toolchain", subdir, "1.0.0", try h.join(a, &.{ work, "toolchain.json" }), "T");
    const cache = try h.join(a, &.{ work, "cache" });

    // 0. plan the package: its shared library is a provided native unit, named for each platform's graph
    const pkg_dir = try h.join(a, &.{ work, "pkg" });
    const manifest = try h.join(a, &.{ pkg_dir, "mopm.toml" });
    try h.writeFile(manifest, "[package]\nname = \"example/answer\"\nversion = \"1.0.0\"\n\n[toolchain]\nmojo = \"1.0.0\"\n\n[native.answer]\nkind = \"shared\"\nmode = \"load\"\nprovided = true\n");
    try h.writeFile(try h.join(a, &.{ pkg_dir, "src/answer/__init__.mojo" }), "def answer() -> Int:\n    return 4242\n");
    var r = try mopm(a, mopm_exe, &env, pkg_dir, &.{ "lock", "--registry", fake.base });
    rep.check("lock of the package with a provided shared library exits 0", r.code == 0, detail(a, r));
    if (r.code != 0) return error.Fatal;
    var host_name: []const u8 = "";
    for ([_][2][]const u8{ .{ "linux-64", "libanswer.so" }, .{ "linux-aarch64", "libanswer.so" }, .{ "osx-arm64", "libanswer.dylib" } }) |p| {
        const graph_path = try h.join(a, &.{ work, try h.fmt(a, "graph-{s}.json", .{p[0]}) });
        r = try mopm(a, mopm_exe, &env, pkg_dir, &.{ "plan", "--unit-graph", "--locked", "--mojo", "1.0.0", "--subdir", p[0], "-o", graph_path });
        rep.check(try h.fmt(a, "plan --unit-graph for {s} exits 0", .{p[0]}), r.code == 0, detail(a, r));
        if (r.code != 0) return error.Fatal;
        const problem = try graphProblem(a, try h.readFile(a, graph_path), p[1]);
        rep.check(try h.fmt(a, "the {s} graph has the provided native unit {s}, and the library unit lists it as built and loaded", .{ p[0], p[1] }), problem == null, problem orelse "");
        if (std.mem.eql(u8, p[0], subdir)) host_name = p[1];
    }
    rep.same("the host's graph names the host's file", lib_name, host_name);
    if (!std.mem.eql(u8, host_name, lib_name)) return error.Fatal;

    // 1. pack the file under the name the graph gave it
    const built = try h.join(a, &.{ work, "built", host_name });
    try h.writeFile(built, lib_bytes);
    const mojoc = try h.join(a, &.{ pkg_dir, "answer.mojoc" });
    try h.writeFile(mojoc, "a stand-in for the compiled package\n");
    const dist = try h.join(a, &.{ work, "dist" });
    const mojoc_arg = try h.fmt(a, "{s}={s}", .{ subdir, mojoc });
    const native_arg = try h.fmt(a, "answer={s}:{s}", .{ subdir, built });
    r = try mopm(a, mopm_exe, &env, work, &.{ "pack", "--compiler", "1.0.0", "--mojoc", mojoc_arg, "--native", native_arg, "--manifest", manifest, "-o", dist });
    rep.check("pack of a package with a shared library exits 0", r.code == 0, detail(a, r));
    if (r.code != 0) return error.Fatal;
    const want_native = try h.fmt(a, "{s} sha256 {s} size {d}", .{ lib_name, lib_sha, lib_bytes.len });
    rep.same("pack prints the library's name, sha256 and size", want_native, valueOf(r.stdout, "native") orelse "(no native line)");
    const manifest_sha = valueOf(r.stdout, "manifest_sha256") orelse "";
    rep.check("pack prints the manifest_sha256", manifest_sha.len == 64, r.stdout);
    if (manifest_sha.len != 64) return error.Fatal;
    const conda = try h.readFile(a, try h.join(a, &.{ dist, subdir, conda_name }));
    rep.check("the packed file holds the library at lib/" ++ lib_name, h.contains(conda, "lib/" ++ lib_name), "no lib/" ++ lib_name ++ " member");

    // 2. serve it: the sparse index line (version 2) and the channel of the namespace `example`
    const conda_sha = try cp.sha256Hex(a, conda);
    const rec = try h.fmt(a,
        \\{{"build":"{s}","deps":[],"files":[{{"filename":"{s}","sha256":"{s}","size":{d},"subdir":"{s}","url":"{s}/channel/example/{s}/{s}"}}],"manifest_sha256":"{s}","name":"example/answer","native":[{{"id":"answer","soname":"{s}"}}],"published_at":"2026-11-13T12:00:00Z","requires_mojo":"==1.0.0","state":"published","v":2,"version":"1.0.0"}}
        \\
    , .{ build_tag, conda_name, conda_sha, conda.len, subdir, fake.base, subdir, conda_name, manifest_sha, index_soname });
    try h.writeFile(try h.join(a, &.{ fake_dir, "index/v2/ex/am/example/answer" }), rec);
    const repodata = try h.fmt(a,
        \\{{"info":{{"subdir":"{s}"}},"packages":{{}},"packages.conda":{{"{s}":{{"build":"{s}","build_number":0,"depends":["mojo-compiler ==1.0.0"],"name":"mojo-example.answer","sha256":"{s}","size":{d},"subdir":"{s}","version":"1.0.0"}}}},"removed":[]}}
        \\
    , .{ subdir, conda_name, build_tag, conda_sha, conda.len, subdir });
    try h.writeFile(try h.join(a, &.{ fake_dir, "channel/example", subdir, "repodata.json" }), repodata);
    try h.writeFile(try h.join(a, &.{ fake_dir, "channel/example", subdir, conda_name }), conda);

    // 3. lock and sync a project that needs the package
    const proj = try h.join(a, &.{ work, "proj" });
    try h.writeFile(try h.join(a, &.{ proj, "mopm.toml" }), "[package]\nname = \"example/app\"\nversion = \"0.1.0\"\n\n[toolchain]\nmojo = \"1.0.0\"\n\n[dependencies]\n\"example/answer\" = \"1\"\n");
    try h.writeFile(try h.join(a, &.{ proj, "prog.mojo" }), "def main():\n    pass\n");
    r = try mopm(a, mopm_exe, &env, proj, &.{ "lock", "--registry", fake.base });
    rep.check("lock of the project exits 0", r.code == 0, detail(a, r));
    if (r.code != 0) return error.Fatal;
    const lock_path = try h.join(a, &.{ proj, "mopm.lock" });
    _ = try cp.unpinToolchain(a, lock_path);
    const sync_args = [_][]const u8{ "--toolchain", toolchain.closure, "--cache", cache };
    const installed_msg = try h.fmt(a, "installed 1 packages for {s}", .{subdir});
    r = try mopm(a, mopm_exe, &env, proj, try std.mem.concat(a, []const u8, &.{ &.{"sync"}, &sync_args }));
    rep.check("sync installs the package", r.code == 0 and h.contains(r.stdout, installed_msg), detail(a, r));
    if (r.code != 0) return error.Fatal;

    const lock_text = try h.readFile(a, lock_path);
    if (lockedNative(a, lock_text)) |n| {
        rep.same("the lock names the host's file for the library", lib_name, n.soname);
        rep.same("the lock pins the sha256 of the library bytes", lib_sha, n.sha256);
    } else {
        rep.check("the lock has one native entry for example/answer", false, lock_text);
    }

    const env_dir = try h.join(a, &.{ proj, ".mopm/env" });
    const installed = try h.join(a, &.{ env_dir, "lib", lib_name });
    const installed_bytes = h.readFile(a, installed) catch "";
    rep.check("the installed library is exactly the packed bytes", lib_bytes.len != 0 and std.mem.eql(u8, installed_bytes, lib_bytes), "missing or other bytes");

    // 4. the program finds the library by its bare name, with an empty environment
    const env_probe = try h.join(a, &.{ env_dir, "bin/answer_probe" });
    try writeExecutable(env_probe, probe_exe_bytes);
    var ran = try probe(a, env_probe, lib_name);
    rep.same("a program in .mopm/env/bin, run with an empty environment, opens " ++ lib_name ++ " and prints the answer", "answer 4242\n", ran.text);
    rep.check("... and exits 0", ran.code == 0 and !ran.signaled, ran.text);
    ran = try probe(a, env_probe, "libabsent." ++ ext);
    rep.check("the same program asked for a library nobody installed exits non-zero", ran.code != 0 or ran.signaled, ran.text);
    const lonely = try h.join(a, &.{ work, "lonely/bin/answer_probe" });
    try writeExecutable(lonely, probe_exe_bytes);
    ran = try probe(a, lonely, lib_name);
    rep.check("the same program with no ../lib beside it cannot open " ++ lib_name ++ ": only its run path found it", (ran.code != 0 or ran.signaled) and !h.contains(ran.text, "answer 4242"), ran.text);

    // ... and a program linked against it starts, from the same place, with the library the loader found by the same run path
    const link_probe_bytes = try h.readFile(a, try h.toolPath(a, "SHARED_NATIVE_LINK_PROBE"));
    const env_link_probe = try h.join(a, &.{ env_dir, "bin/answer_link_probe" });
    try writeExecutable(env_link_probe, link_probe_bytes);
    var empty = std.process.EnvMap.init(a);
    ran = try h.run(a, &.{env_link_probe}, &empty, .{});
    rep.same("a program linked against " ++ lib_name ++ ", in .mopm/env/bin with an empty environment, prints the answer", "answer 4242\n", ran.text);
    rep.check("... and exits 0", ran.code == 0 and !ran.signaled, ran.text);
    const lonely_link = try h.join(a, &.{ work, "lonely/bin/answer_link_probe" });
    try writeExecutable(lonely_link, link_probe_bytes);
    ran = try h.run(a, &.{lonely_link}, &empty, .{});
    rep.check("the linked program with no ../lib beside it does not start: only its run path found the library", (ran.code != 0 or ran.signaled) and !h.contains(ran.text, "answer 4242"), ran.text);

    // mopm build links with the same run path
    r = try mopm(a, mopm_exe, &env, proj, &.{ "build", "prog.mojo", "-o", "prog", "--prefix", ".mopm/env", "--print-cmd" });
    const want_rpath = try h.fmt(a, "-Xlinker -rpath -Xlinker {s}/lib", .{try fs.cwd().realpathAlloc(a, env_dir)});
    rep.check("mopm build --print-cmd names the environment's lib as a run path", r.code == 0 and h.contains(r.stdout, want_rpath), detail(a, r));

    // a changed library is found by sync --locked and put back
    r = try mopm(a, mopm_exe, &env, proj, try std.mem.concat(a, []const u8, &.{ &.{ "sync", "--locked" }, &sync_args }));
    rep.check("sync --locked finds the installed environment current", r.code == 0 and h.contains(r.stdout, ".mopm/env is current: 1 packages for "), detail(a, r));
    const flipped = try a.dupe(u8, lib_bytes);
    flipped[flipped.len / 2] ^= 0x01;
    try h.writeFile(installed, flipped);
    r = try mopm(a, mopm_exe, &env, proj, try std.mem.concat(a, []const u8, &.{ &.{ "sync", "--locked" }, &sync_args }));
    const want_err = try h.fmt(a, "mopm sync: .mopm/env does not match its stamp (lib/{s} of mojo-example.answer 1.0.0 has sha256 {s}; mopm.lock pins {s}; refused); installing it again\n", .{ lib_name, try cp.sha256Hex(a, flipped), lib_sha });
    rep.same("sync --locked reports the changed library, its digest and the pinned one", want_err, r.stderr);
    rep.check("... installs again and the library is the packed bytes", r.code == 0 and h.contains(r.stdout, installed_msg) and
        std.mem.eql(u8, h.readFile(a, installed) catch "", lib_bytes), detail(a, r));
    // The environment was made again, so the program is put back beside it.
    try writeExecutable(env_probe, probe_exe_bytes);
    ran = try probe(a, env_probe, lib_name);
    rep.same("the program prints the answer again after the repair", "answer 4242\n", ran.text);
}
