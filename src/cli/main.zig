//! mopm command line. `--version`, `link-plan`, `metadata`, `new`, `init`, and
//! `build`/`run`/`repl`, which run the stock `mojo` with the environment's native
//! libraries linked or preloaded (or print that command with `--print-cmd`).
//!
//! `new` and `init` are in scaffold_cmd.zig.

const std = @import("std");
const core = @import("mopm_core");
const mojo_cmd = core.mojo_cmd;
const test_cmd = @import("test_cmd.zig");
const registry_cmd = @import("registry_cmd.zig");
const org_cmd = @import("org_cmd.zig");
const api_cmd = @import("api_cmd.zig");
const registry_commands = @import("registry_commands.zig");
const publish_cmd = @import("publish_cmd.zig");
const install_cmd = @import("install_cmd.zig");
const plan_cmd = @import("plan_cmd.zig");
const unit_cmd = @import("unit_cmd.zig");
const stage_cmd = @import("stage_cmd.zig");
const build_cmd = @import("build_cmd.zig");
const generated_tree = @import("generated_tree.zig");
const bin_run = @import("bin_run.zig");
const scaffold_cmd = @import("scaffold_cmd.zig");

/// The release version, from the build (`zig build -Dversion=`; the dev default in build_options.zig).
pub const version = @import("build_options").version;

const planned = [_][]const u8{
    "cov", "check", "export", "launch",
};

pub fn isPlanned(cmd: []const u8) bool {
    for (planned) |p| {
        if (std.mem.eql(u8, p, cmd)) return true;
    }
    return false;
}

const hand_usage =
    \\usage: mopm <command> [args]
    \\
    \\working today:
    \\  --version               print the version
    \\  link-plan <file>...     print the link plan for installed packages,
    \\                          given their <name>.mopm.json files
    \\  metadata [mopm.toml]    check a package manifest and print it as JSON
    \\  new [<namespace>/]<name> [--lib|--bin] [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\                          make a package in a new directory <name>; with no
    \\                          <namespace>/ it is the namespace 'mopm login'
    \\                          stored for the registry (default prod), refused
    \\                          when there is none; a full name needs no registry
    \\  init [--lib|--bin] [--name [<namespace>/]<name>] [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\                          make a package in this directory (named by it,
    \\                          without --name), in the same namespaces as new
    \\  build <file.mojo> [-o <out>]
    \\  build [--out-dir <dir>] with no program: the [targets] of mopm.toml, the
    \\                          library as <dir>/<name>.mojoc and each program as
    \\                          <dir>/<name> (default dir: target/build)
    \\  run <file.mojo> [--opt-level <0-3>] [-- <program argument>...]
    \\  run --bin <package>:<program> [--opt-level <0-3>] [-- <program argument>...]
    \\                          a program an installed package ships; what
    \\                          follows -- reaches the program verbatim
    \\  repl [--debugserver <path>]
    \\                          run the stock mojo of the environment, with its
    \\                          native libraries linked or preloaded; the exit
    \\                          status is mojo's. On macOS 14 and older mopm
    \\                          points lldb at Xcode's debugserver, which works
    \\                          where the one packaged with mojo crashes
    \\  test [<path>...]        run the tests of tests/**/test_*.mojo and
    \\                          src/**/tests/test_*.mojo, one process per test
    \\                          (--timeout <s>, --memory <MiB>, --format json,
    \\                          --junit <file>, --retries <n>, --deny-flaky;
    \\                          select with -- <pattern>..., --skip, --exact,
    \\                          --ignored; see docs/mopm-test.md)
    \\  test --list [<path>...] list them; --check also builds each file and
    \\                          compares the list with the binary's `--skip-all`
    \\                          listing (--strict-discovery, --prefix <dir>)
    \\  login | logout [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\                          an account on a registry (device login through
    \\                          GitHub; the token is kept in credentials.json,
    \\                          mode 0600, and never printed)
    \\  org create <org> [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\                          register the namespace of a GitHub organization
    \\                          you are an admin of (a device approval on GitHub
    \\                          that reads your membership once; you become its
    \\                          owner); its members are managed with 'org add',
    \\                          'org remove' and 'org list' (listed below)
    \\  pack --compiler <mojo version> --mojoc [<subdir>=]<file>... [-o <dir>]
    \\                          write the package as a .conda per subdir
    \\                          (noarch, linux-64, linux-aarch64, osx-arm64) and
    \\                          print its sha256; --manifest <file> names another
    \\                          mopm.toml; --native <id>=<subdir>:<file> gives the
    \\                          static archive (lib<name>.a) or shared library
    \\                          (lib<name>.so, or lib<name>.dylib for osx-arm64)
    \\                          of a [native.<id>] for one subdir
    \\  publish [pack options] [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\          [--readme <file>] [--dry-run] [--oidc]
    \\                          pack and publish to a registry; the token is
    \\                          $MOPM_TOKEN, else the one 'mopm login' stored,
    \\                          or with --oidc (inside GitHub Actions, with
    \\                          'id-token: write') one from the job's identity;
    \\                          --dry-run packs and prints what would be sent
    \\  publish --staged <dir> --registry <prod|gamma|beta|url> [--config-dir <dir>]
    \\          [--wait <seconds>] [--dry-run] [--oidc] [--no-commit | --abort]
    \\                          publish a staged set (plan.json and the files it
    \\                          names, spec/staged-set.md) through one group:
    \\                          every member is visible together, or none is.
    \\                          --registry is required; a rerun after a failure
    \\                          resumes the same group (state.json); report.json
    \\                          says what each member came to. --no-commit
    \\                          uploads every file and stops with the group open
    \\                          (exit 0, outcome 'staged', nothing readable); the
    \\                          same command without it resumes that group and
    \\                          commits. With --oidc, --no-commit asks the
    \\                          registry for a stage-only token (it cannot
    \\                          commit); a registry without stage tokens gives a
    \\                          publish token and the run says so. --abort ends
    \\                          the open group state.json names, which frees
    \\                          the actor's place
    \\  stage --workspace-root <dir> [<package>...] --artifacts <dir> --compiler <mojo version>
    \\        --out <dir> --registry <prod|gamma|beta|url>
    \\  stage --workspace-root <dir> [<package>...] --artifacts <mojo version>=<dir>...
    \\        --out <dir> --registry <prod|gamma|beta|url>
    \\                          pack the workspace's members (the named ones and
    \\                          what they depend on, or all) in dependency order
    \\                          from <artifacts>/<subdir>/<namespace>/<name>.mojoc,
    \\                          for one Mojo version (--artifacts <dir> --compiler)
    \\                          or for several (--artifacts <mojo version>=<dir>,
    \\                          once per version, with no --compiler), with path
    \\                          dependencies dropped and versions kept; check each
    \\                          version against the registry (yanked, burned or
    \\                          other bytes: refused; same bytes: skipped; a
    \\                          published version gets an added build for a Mojo
    \\                          version it lacks, one per publish); write the
    \\                          staged set for 'publish --staged'. Reads no
    \\                          token; --registry is required
    \\  lock [--registry <prod|gamma|beta|url>] [--overlay <staged set>]
    \\                          resolve mopm.toml's dependencies against the
    \\                          registry's index and write mopm.lock (keeping
    \\                          locked versions that still fit)
    \\                          --overlay <dir> reads a staged set as a local
    \\                          channel ahead of the registry (also for sync and
    \\                          add); it is never written to a lock or manifest
    \\  update [<package>...] [--registry ...]
    \\                          the same, moving the named packages (all, with
    \\                          none named) to the newest versions that fit
    \\  tree                    draw the dependency graph mopm.lock holds
    \\  sync [--locked] [--registry ...] [--overlay <staged set>] [--cache <dir>] [--toolchain <file>]
    \\                          install mopm.lock and the Mojo toolchain into
    \\                          .mopm/env, with no pixi or conda (locking first
    \\                          when it is missing or out of date with
    \\                          mopm.toml; --locked fails instead). Every
    \\                          download is checked against its pinned sha256
    \\                          and size; the environment is replaced whole or
    \\                          not at all, and a second sync of the same lock
    \\                          downloads nothing. Toolchain files are kept in
    \\                          --cache (default ~/.cache/mopm/pkgs);
    \\                          --toolchain <file> names another closure (a
    \\                          mirror). build, run and repl use .mopm/env
    \\  add <namespace>/<name>[@<req>] [--dev] [--path <dir>] [--registry ...] [--overlay <staged set>]
    \\                          add a dependency to mopm.toml ([dev-dependencies]
    \\                          with --dev): <req>, else ^ the newest version
    \\                          that fits, or { path = "<dir>" }; then lock.
    \\                          Comments and layout are kept; nothing is
    \\                          written if it does not resolve
    \\  remove <namespace>/<name> [--dev] [--registry ...]
    \\                          take a dependency out of mopm.toml and lock
    \\  plan --unit-graph --locked [--mojo <version>] [--workspace-root <dir>] [-o <file>]
    \\                          print the unit graph (spec/unit-graph.md) of
    \\                          mopm.lock for one Mojo version; never resolves;
    \\                          --workspace-root: graph paths are relative to
    \\                          <dir>, which holds this directory and every
    \\                          path dependency
    \\  unit build|test --unit <id> --graph <file> --out <dir> --toolchain <dir>
    \\                          build (or build and run) one unit of a graph,
    \\                          offline, from declared inputs only
    \\
    \\  options for build, run and repl:
    \\    --prefix <dir>        the environment (default: CONDA_PREFIX, then
    \\                          MODULAR_HOME without /share/max, then the
    \\                          .mopm/env that mopm sync made here)
    \\    --print-cmd           print the command instead of running it
    \\    --os <linux|macos>    with --print-cmd: the spelling to print
    \\                          (default: this host)
    \\    --generated <package name>/<id>=<dir>
    \\                          the output of the generator of [generated.<id>]
    \\                          (this package's or a path dependency's): the
    \\                          library is compiled from a copy in
    \\                          .mopm/generated/ with it; also for test
    \\  options for build, run and test, the build setting:
    \\    --runs-on <aws-lambda|cloud-run|machine>
    \\                          where the program runs, over [build] runs-on of
    \\                          mopm.toml (and its host): -D MOPM_RUNS_ON on the
    \\                          compile of each program, never of a library
    \\    --host <shared|owned> with runs-on machine: -D MOPM_HOST; alone, it
    \\                          keeps the manifest's runs-on (spec/build-settings.md)
    \\
    \\planned (not implemented yet):
    \\  cov check export launch
    \\
;

/// The hand-written commands, then the list of the generated registry commands.
const usage = hand_usage ++ "\n" ++ registry_commands.list;

fn linkPlan(arena: std.mem.Allocator, paths: []const []const u8) u8 {
    if (paths.len == 0) {
        std.debug.print("usage: mopm link-plan <file.mopm.json>...\n", .{});
        return 2;
    }
    var inputs = std.ArrayList(core.link_planner.Input).init(arena);
    for (paths) |p| {
        const inp = core.link_planner.loadInput(arena, p) catch |e| {
            std.debug.print("mopm: {s}: {s}\n", .{ p, @errorName(e) });
            return 1;
        };
        inputs.append(inp) catch return 1;
    }
    const plan = core.link_planner.plan(arena, inputs.items) catch return 1;
    var buf = std.ArrayList(u8).init(arena);
    core.link_planner.render(plan, buf.writer()) catch return 1;
    std.io.getStdOut().writeAll(buf.items) catch return 1;
    return if (plan.ok()) 0 else 1;
}

fn metadataCmd(arena: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len > 1) {
        std.debug.print("usage: mopm metadata [path/to/mopm.toml]\n", .{});
        return 2;
    }
    const path = if (args.len == 1) args[0] else "mopm.toml";
    const src = std.fs.cwd().readFileAlloc(arena, path, 1 << 20) catch |e| {
        std.debug.print("mopm: {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    var diag: core.manifest.Diagnostic = .{};
    const m = core.manifest.parse(arena, src, &diag) catch |e| {
        if (e == error.Invalid) {
            std.debug.print("mopm: {s}:{d}:{d}: {s}\n", .{ path, diag.pos.line, diag.pos.col, diag.message });
        } else {
            std.debug.print("mopm: {s}: {s}\n", .{ path, @errorName(e) });
        }
        return 1;
    };
    for (m.warnings) |w| std.debug.print("mopm: warning: {s}:{s}\n", .{ path, w });
    var buf = std.ArrayList(u8).init(arena);
    core.manifest.writeJson(m, buf.writer()) catch return 1;
    std.io.getStdOut().writeAll(buf.items) catch return 1;
    return 0;
}

pub const Opts = struct {
    prefix: ?[]const u8 = null,
    os: mojo_cmd.Os,
    /// Whether `--os` was given; it only applies to `--print-cmd`.
    os_given: bool = false,
    print_cmd: bool = false,
    out: ?[]const u8 = null,
    file: ?[]const u8 = null,
    /// `run --bin <package>:<program>`: a program an installed package ships, in place of a file.
    bin: ?[]const u8 = null,
    /// `run --opt-level <0-3>`: mojo's `--optimization-level`; absent leaves mojo's own default.
    opt_level: ?u8 = null,
    /// `run ... -- <args>`: everything after the first `--`, verbatim, for the program.
    program_args: []const []const u8 = &.{},
    /// `build` with no program: where the library and the programs go.
    out_dir: ?[]const u8 = null,
    /// `repl --debugserver <path>`: the debugserver to hand lldb instead of finding one.
    debugserver: ?[]const u8 = null,
    /// `build|run --runs-on <place>`, `--host <host>`: the build setting, checked by src/core/build_setting.zig.
    setting: core.build_setting.Flags = .{},
    /// `--generated <full name>/<id>=<dir>`, each given: the output of a generator (src/cli/generated_tree.zig).
    generated: []const core.generated.Given = &.{},
};

pub const Parsed = union(enum) {
    ok: Opts,
    /// A usage error, already worded.
    usage: []const u8,
};

/// `--name value` or `--name=value`. Returns the value and advances `i`, or
/// null if `arg` is not this option.
fn optValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        if (i.* + 1 >= args.len) return "";
        i.* += 1;
        return args[i.*];
    }
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') return arg[name.len + 1 ..];
    return null;
}

/// Whether `arg` is the option `name`, spelled `name` or `name=value`.
fn isOpt(arg: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, arg, name) or (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=');
}

pub fn parseOpts(arena: std.mem.Allocator, tool: mojo_cmd.Tool, args: []const []const u8) std.mem.Allocator.Error!Parsed {
    var o = Opts{ .os = mojo_cmd.Os.host() };
    var given = std.ArrayList(core.generated.Given).init(arena);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (tool == .run and std.mem.eql(u8, arg, "--")) {
            o.program_args = args[i + 1 ..];
            break;
        }
        if (std.mem.eql(u8, arg, "--print-cmd")) {
            o.print_cmd = true;
        } else if (optValue(args, &i, "--prefix")) |v| {
            if (v.len == 0) return .{ .usage = "--prefix needs a directory" };
            o.prefix = v;
        } else if (optValue(args, &i, "--os")) |v| {
            o.os = std.meta.stringToEnum(mojo_cmd.Os, v) orelse
                return .{ .usage = try std.fmt.allocPrint(arena, "--os must be linux or macos, not '{s}'", .{v}) };
            o.os_given = true;
        } else if (tool == .build and std.mem.eql(u8, arg, "-o")) {
            if (i + 1 >= args.len) return .{ .usage = "-o needs a file name" };
            i += 1;
            o.out = args[i];
        } else if (tool == .build and isOpt(arg, "--out-dir")) {
            const v = optValue(args, &i, "--out-dir").?;
            if (v.len == 0) return .{ .usage = "--out-dir needs a directory" };
            o.out_dir = v;
        } else if (tool == .repl and isOpt(arg, "--debugserver")) {
            const v = optValue(args, &i, "--debugserver").?;
            if (v.len == 0) return .{ .usage = "--debugserver needs the path of a debugserver" };
            o.debugserver = v;
        } else if (tool == .run and isOpt(arg, "--opt-level")) {
            const v = optValue(args, &i, "--opt-level").?;
            const n = std.fmt.parseInt(u8, v, 10) catch 255;
            if (n > 3) return .{ .usage = try std.fmt.allocPrint(arena, "--opt-level takes 0 to 3, not '{s}'", .{v}) };
            o.opt_level = n;
        } else if (tool != .repl and isOpt(arg, "--runs-on")) {
            const v = optValue(args, &i, "--runs-on").?;
            if (v.len == 0) return .{ .usage = "--runs-on needs a place: aws-lambda, cloud-run or machine" };
            o.setting.runs_on = v;
        } else if (tool != .repl and isOpt(arg, "--host")) {
            const v = optValue(args, &i, "--host").?;
            if (v.len == 0) return .{ .usage = "--host needs shared or owned" };
            o.setting.host = v;
        } else if (isOpt(arg, "--generated")) {
            const v = optValue(args, &i, "--generated").?;
            const one = core.generated.parseGiven(v) orelse return .{ .usage = "--generated needs <package name>/<id>=<dir>: a table of mopm.toml and the directory its generator wrote" };
            try given.append(one);
        } else if (tool == .run and isOpt(arg, "--bin")) {
            const v = optValue(args, &i, "--bin").?;
            if (v.len == 0) return .{ .usage = "--bin needs <package>:<program>" };
            o.bin = v;
        } else if (arg.len > 1 and arg[0] == '-') {
            return .{ .usage = try std.fmt.allocPrint(arena, "unknown option '{s}'", .{arg}) };
        } else if (tool == .repl) {
            return .{ .usage = try std.fmt.allocPrint(arena, "repl takes no program, got '{s}'", .{arg}) };
        } else if (o.file != null) {
            return .{ .usage = try std.fmt.allocPrint(arena, "one program only, got '{s}' and '{s}'", .{ o.file.?, arg }) };
        } else {
            o.file = arg;
        }
    }
    if (o.bin != null and o.file != null) return .{ .usage = try std.fmt.allocPrint(arena, "--bin names the program: do not also give the file '{s}'", .{o.file.?}) };
    if (tool != .repl and tool != .build and o.file == null and o.bin == null) return .{ .usage = "a program is required: <file.mojo>" };
    if (tool == .build and o.file == null and o.out != null) return .{ .usage = "-o names the file of one program: name the program, or use --out-dir to say where the targets of mopm.toml go" };
    if (tool == .build and o.file != null and o.out_dir != null) return .{ .usage = "--out-dir applies to a build with no program: with a program, -o names its file" };
    if (o.os_given and !o.print_cmd) return .{ .usage = "--os applies only with --print-cmd: a command that runs uses this host's spelling" };
    o.generated = given.items;
    return .{ .ok = o };
}

fn getEnv(arena: std.mem.Allocator, key: []const u8) ?[]const u8 {
    return std.process.getEnvVarOwned(arena, key) catch null;
}

/// Whether an environment variable's value is absent or empty (the two are the same to mopm).
fn isUnset(value: ?[]const u8) bool {
    return value == null or value.?.len == 0;
}

/// Whether `mopm repl` looks for Xcode's debugserver: only for repl, when no `--debugserver` was given, `--os` did not
/// spell another machine, and `LLDB_DEBUGSERVER_PATH` is unset or empty (an empty one names nothing).
fn searchesDebugserver(tool: mojo_cmd.Tool, given: ?[]const u8, os_given: bool, env_value: ?[]const u8) bool {
    return tool == .repl and given == null and !os_given and isUnset(env_value);
}

/// Replace this process with mojo: `argv`, and the caller's environment with
/// `cmd.env` applied on top. Exec rather than spawn-and-wait: the terminal,
/// stdin (the REPL reads it), signals such as Ctrl-C, and the exit status all
/// belong to mojo with nothing in between. Returns only if the exec failed:
/// 127 when the program does not exist, 126 otherwise (the shell's codes).
fn execMojo(arena: std.mem.Allocator, name: []const u8, cmd: mojo_cmd.Command) u8 {
    const err = std.io.getStdErr().writer();
    var env_map = core.child_env.forChild(arena) catch |e| {
        err.print("mopm {s}: reading the environment: {s}\n", .{ name, @errorName(e) }) catch {};
        return 1;
    };
    mojo_cmd.applyEnv(&env_map, cmd.env) catch return 1;
    const e = std.process.execve(arena, cmd.argv, &env_map);
    err.print("mopm {s}: cannot run {s}: {s}\n", .{ name, cmd.argv[0], @errorName(e) }) catch {};
    return if (e == error.FileNotFound) 127 else 126;
}

/// The compiler flags `--opt-level` asks for: none when it was not given.
fn optFlags(arena: std.mem.Allocator, level: ?u8) std.mem.Allocator.Error![]const []const u8 {
    const n = level orelse return &.{};
    const out = try arena.alloc([]const u8, 2);
    out[0] = "--optimization-level";
    out[1] = try std.fmt.allocPrint(arena, "{d}", .{n});
    return out;
}

/// The compiler flags of `mopm build <file.mojo>` and `mopm run`, right after the subcommand: the build setting's
/// defines first (spec/build-settings.md), then, for run, the `--opt-level` flags.
fn compileFlags(arena: std.mem.Allocator, tool: mojo_cmd.Tool, setting_defines: []const []const u8, level: ?u8) std.mem.Allocator.Error![]const []const u8 {
    var out = std.ArrayList([]const u8).init(arena);
    try out.appendSlice(setting_defines);
    if (tool == .run) try out.appendSlice(try optFlags(arena, level));
    return out.toOwnedSlice();
}

/// `mopm build|run|repl`: discover the environment, plan, refuse, then run
/// mojo or print its command. Diagnostics go to stderr; a printed command
/// line to stdout.
fn autolink(arena: std.mem.Allocator, tool: mojo_cmd.Tool, args: []const []const u8) u8 {
    const name = @tagName(tool);
    const err = std.io.getStdErr().writer();
    const parsed = parseOpts(arena, tool, args) catch return 1;
    const o = switch (parsed) {
        .ok => |v| v,
        .usage => |msg| {
            err.print("mopm {s}: {s}\n\n{s}", .{ name, msg, usage }) catch {};
            return 2;
        },
    };

    const bin_ref: ?bin_run.Ref = if (o.bin) |text| switch (bin_run.parseRef(arena, text) catch return 1) {
        .ok => |r| r,
        .bad => |msg| {
            err.print("mopm run: {s}\n\n{s}", .{ msg, usage }) catch {};
            return 2;
        },
    } else null;

    if (tool == .build and o.file == null) {
        return build_cmd.run(arena, .{
            .prefix = o.prefix,
            .os = o.os,
            .print_cmd = o.print_cmd,
            .out_dir = o.out_dir orelse build_cmd.default_out_dir,
            .setting = o.setting,
            .generated = o.generated,
        });
    }
    // A program named on the command line (`build <file.mojo>`, `run`) takes the build setting from the flags only.
    const setting_defines: []const []const u8 = if (tool == .repl) &.{} else switch (core.build_setting.resolve(arena, null, o.setting, o.os, .program) catch return 1) {
        .ok => |s| core.build_setting.defines(arena, s) catch return 1,
        .refused => |why| {
            err.print("mopm {s}: {s}\n", .{ name, why }) catch {};
            return 1;
        },
    };
    // A program is built with the path dependencies of the package in this directory importable (mopm.toml, if any).
    const path_dirs: []const []const u8 = if (tool == .build)
        (build_cmd.importDirsHere(arena) catch return 1) orelse return 1
    else
        &.{};
    // The libraries with generated sources, copied with them (not with --print-cmd), come first, for run and repl too.
    const staged = switch (generated_tree.here(arena, o.generated, !o.print_cmd) catch |e| {
        err.print("mopm {s}: {s}\n", .{ name, @errorName(e) }) catch {};
        return 1;
    }) {
        .ok => |s| s,
        .refused => |why| {
            err.print("mopm {s}: {s}\n", .{ name, why }) catch {};
            return 1;
        },
    };
    const dep_dirs = std.mem.concat(arena, []const u8, &.{ staged.include_dirs, path_dirs }) catch return 1;

    const chosen = core.env.choosePrefixOrProject(std.fs.cwd(), o.prefix, getEnv(arena, "CONDA_PREFIX"), getEnv(arena, "MODULAR_HOME")) catch |e| {
        switch (e) {
            error.NoPrefix => err.print("mopm {s}: no environment: pass --prefix <dir>, run in an activated environment (CONDA_PREFIX or MODULAR_HOME), or run 'mopm sync' in the project first\n", .{name}) catch {},
            error.BadModularHome => err.print("mopm {s}: MODULAR_HOME does not end in /share/max, so the environment prefix cannot be derived from it; pass --prefix <dir>\n", .{name}) catch {},
        }
        return 1;
    };
    const prefix = std.fs.cwd().realpathAlloc(arena, chosen.path) catch {
        err.print("mopm {s}: environment {s} (from {s}) does not exist\n", .{ name, chosen.path, chosen.source.describe() }) catch {};
        return 1;
    };

    const paths = core.env.listMetadata(arena, prefix) catch |e| {
        switch (e) {
            error.NotAMojoEnv => err.print("mopm {s}: {s} (from {s}) has no lib/mojo: not a Mojo environment\n", .{ name, prefix, chosen.source.describe() }) catch {},
            else => err.print("mopm {s}: reading {s}/lib/mojo: {s}\n", .{ name, prefix, @errorName(e) }) catch {},
        }
        return 1;
    };
    const loaded = core.env.loadAll(arena, paths) catch return 1;
    const inputs = switch (loaded) {
        .ok => |v| v,
        .failed => |f| {
            err.print("mopm {s}: {s}: {s}\n", .{ name, f.path, @errorName(f.err) }) catch {};
            return 1;
        },
    };

    // `run --bin`: the program is the source file the installed package ships, built and run by this environment's mojo.
    var file = o.file;
    if (bin_ref) |ref| {
        var names = std.ArrayList([]const u8).init(arena);
        for (inputs) |inp| names.append(inp.meta.name) catch return 1;
        switch (bin_run.resolve(arena, prefix, names.items, ref) catch return 1) {
            .ok => |path| file = path,
            .bad => |msg| {
                err.print("mopm run: {s}\n", .{msg}) catch {};
                return 1;
            },
        }
    }

    const plan = core.link_planner.plan(arena, inputs) catch return 1;
    const refused = mojo_cmd.refusals(arena, tool, plan) catch return 1;
    if (refused.len > 0) {
        for (refused) |d| err.print("mopm {s}: refused ({s}): {s}\n", .{ name, @tagName(d.code), d.message }) catch {};
        return 1;
    }
    const missing = core.env.missingFiles(arena, plan) catch return 1;
    if (missing.len > 0) {
        for (missing) |m| err.print("mopm {s}: refused (missing_file): {s} is named by the installed metadata but is not on disk\n", .{ name, m }) catch {};
        return 1;
    }

    // macOS 14 and older: mojo's packaged debugserver crashes, so the REPL is pointed at Xcode's, unless the caller
    // named one (--debugserver, or LLDB_DEBUGSERVER_PATH already in the environment). `--os` spells another
    // machine's command line, which says nothing about this one: no search then.
    var debugserver = o.debugserver;
    if (searchesDebugserver(tool, debugserver, o.os_given, getEnv(arena, mojo_cmd.debugserver_var))) {
        switch (core.debugserver.discover(arena) catch return 1) {
            .not_needed => {},
            .path => |p| debugserver = p,
            .missing => |m| err.print("mopm repl: warning: {s}\n", .{m}) catch {},
        }
    }

    // A program beside a library directory with generated sources is compiled from a copy beside the library's copy.
    const from: generated_tree.Program = if (file) |f| (generated_tree.program(arena, staged, f, !o.print_cmd) catch |e| {
        err.print("mopm {s}: copying the program {s}: {s}\n", .{ name, f, @errorName(e) }) catch {};
        return 1;
    }) else .{ .file = "" };

    const cmd = mojo_cmd.construct(arena, .{
        .tool = tool,
        .prefix = prefix,
        .os = o.os,
        .file = from.file,
        .out = o.out,
        .include_dirs = generated_tree.withDir(arena, dep_dirs, from.own_dir) catch return 1,
        .flags = compileFlags(arena, tool, setting_defines, o.opt_level) catch return 1,
        .args = o.program_args,
        .debugserver = debugserver,
    }, plan) catch return 1;
    if (!o.print_cmd) return execMojo(arena, name, cmd);
    var buf = std.ArrayList(u8).init(arena);
    mojo_cmd.render(cmd, buf.writer()) catch return 1;
    std.io.getStdOut().writeAll(buf.items) catch return 1;
    return 0;
}

fn run(arena: std.mem.Allocator) u8 {
    const args = std.process.argsAlloc(arena) catch return 1;
    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const cmd = args[1];
    if (api_cmd.run(arena, args[1..], version)) |code| return code;
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        std.io.getStdOut().writeAll("mopm " ++ version ++ "\n") catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        std.io.getStdOut().writeAll(usage) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, cmd, "link-plan")) return linkPlan(arena, args[2..]);
    if (std.mem.eql(u8, cmd, "metadata")) return metadataCmd(arena, args[2..]);
    if (std.mem.eql(u8, cmd, "new") or std.mem.eql(u8, cmd, "init")) return scaffold_cmd.scaffoldCmd(arena, cmd, args[2..], version);
    if (std.mem.eql(u8, cmd, "test")) return test_cmd.main(arena, args[2..]);
    if (std.mem.eql(u8, cmd, "login") or std.mem.eql(u8, cmd, "logout")) {
        return registry_cmd.main(arena, cmd, args[2..], version);
    }
    if (std.mem.eql(u8, cmd, "org")) return org_cmd.main(arena, args[2..], version);
    if (std.mem.eql(u8, cmd, "pack") or std.mem.eql(u8, cmd, "publish")) {
        return publish_cmd.main(arena, cmd, args[2..], version);
    }
    if (std.mem.eql(u8, cmd, "stage")) return stage_cmd.main(arena, args[2..], version);
    if (std.mem.eql(u8, cmd, "lock")) return install_cmd.main(arena, .lock, args[2..], version);
    if (std.mem.eql(u8, cmd, "update")) return install_cmd.main(arena, .update, args[2..], version);
    if (std.mem.eql(u8, cmd, "tree")) return install_cmd.main(arena, .tree, args[2..], version);
    if (std.mem.eql(u8, cmd, "sync")) return install_cmd.main(arena, .sync, args[2..], version);
    if (std.mem.eql(u8, cmd, "add")) return install_cmd.main(arena, .add, args[2..], version);
    if (std.mem.eql(u8, cmd, "remove")) return install_cmd.main(arena, .remove, args[2..], version);
    if (std.mem.eql(u8, cmd, "plan")) return plan_cmd.main(arena, args[2..]);
    if (std.mem.eql(u8, cmd, "unit")) return unit_cmd.main(arena, args[2..]);
    if (std.meta.stringToEnum(mojo_cmd.Tool, cmd)) |tool| return autolink(arena, tool, args[2..]);
    if (isPlanned(cmd)) {
        std.debug.print("mopm {s}: not implemented yet\n", .{cmd});
        return 1;
    }
    if (api_cmd.groupUsage(arena, cmd)) |text| {
        std.debug.print("{s}", .{text});
        return 2;
    }
    std.debug.print("mopm: unknown command '{s}'\n\n{s}", .{ cmd, usage });
    return 2;
}

pub fn main() void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const code = run(arena_state.allocator());
    std.process.exit(code);
}

test {
    _ = registry_cmd;
    _ = org_cmd;
    _ = publish_cmd;
    _ = install_cmd;
    _ = plan_cmd;
    _ = unit_cmd;
    _ = api_cmd;
    _ = @import("api_cmd_test.zig");
    _ = @import("registry_commands_test.zig");
    _ = @import("api_render.zig");
    _ = @import("api_spec.zig");
    _ = @import("group_plan.zig");
    _ = @import("group_publish.zig");
    _ = @import("group_publish_test.zig");
    _ = @import("group_commit_request_test.zig");
    _ = @import("group_readmes_test.zig");
    _ = @import("group_readmes_resume_test.zig");
    _ = @import("stage_readmes_test.zig");
    _ = @import("group_stage_token.zig");
    _ = stage_cmd;
    _ = @import("stage_test.zig");
    _ = @import("stage_builds_test.zig");
    _ = @import("publish_digest_test.zig");
    _ = @import("publish_prepare_test.zig");
    _ = @import("plan_v2_test.zig");
    _ = @import("publish_false_test.zig");
    _ = @import("bin_run.zig");
    _ = @import("scaffold_cmd.zig");
    _ = @import("bare_name.zig");
    _ = @import("bare_name_test.zig");
    _ = @import("install_cmd_project_test.zig");
    _ = build_cmd;
    _ = @import("generated_tree_test.zig");
}

test "planned commands are recognised, working ones are not planned" {
    try std.testing.expect(isPlanned("cov"));
    try std.testing.expect(isPlanned("check"));
    try std.testing.expect(!isPlanned("publish"));
    try std.testing.expect(!isPlanned("pack"));
    try std.testing.expect(!isPlanned("build"));
    try std.testing.expect(!isPlanned("run"));
    try std.testing.expect(!isPlanned("repl"));
    try std.testing.expect(!isPlanned("link-plan"));
    try std.testing.expect(!isPlanned("metadata"));
    try std.testing.expect(!isPlanned("new"));
    try std.testing.expect(!isPlanned("init"));
    try std.testing.expect(!isPlanned("lock"));
    try std.testing.expect(!isPlanned("tree"));
    try std.testing.expect(!isPlanned("sync"));
    try std.testing.expect(!isPlanned("add"));
    try std.testing.expect(!isPlanned("remove"));
    try std.testing.expect(!isPlanned("--version"));
    try std.testing.expect(!isPlanned("frobnicate"));
}

fn parseOk(a: std.mem.Allocator, tool: mojo_cmd.Tool, args: []const []const u8) !Opts {
    const parsed = try parseOpts(a, tool, args);
    try std.testing.expectEqualStrings("", if (parsed == .usage) parsed.usage else "");
    try std.testing.expect(parsed == .ok);
    return parsed.ok;
}

fn parseUsage(a: std.mem.Allocator, tool: mojo_cmd.Tool, args: []const []const u8) !void {
    try std.testing.expect((try parseOpts(a, tool, args)) == .usage);
}

test "options: both spellings, any order" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const o = try parseOk(a, .build, &.{ "--print-cmd", "m.mojo", "--prefix=/e", "-o", "out", "--os", "macos" });
    try std.testing.expect(o.print_cmd);
    try std.testing.expectEqualStrings("m.mojo", o.file.?);
    try std.testing.expectEqualStrings("/e", o.prefix.?);
    try std.testing.expectEqualStrings("out", o.out.?);
    try std.testing.expectEqual(mojo_cmd.Os.macos, o.os);
    const r = try parseOk(a, .repl, &.{ "--prefix", "/e", "--os=linux", "--print-cmd" });
    try std.testing.expectEqualStrings("/e", r.prefix.?);
    try std.testing.expectEqual(mojo_cmd.Os.linux, r.os);
    const x = try parseOk(a, .run, &.{ "m.mojo", "--prefix", "/e" });
    try std.testing.expect(!x.print_cmd);
    try std.testing.expect(!x.os_given);
    try std.testing.expectEqual(mojo_cmd.Os.host(), x.os);
}

test "options: build, run and repl take --generated <full name>/<id>=<dir>, repeated, in both spellings; a malformed value is a usage error" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parseOk(a, .build, &.{})).generated.len);
    for ([_]mojo_cmd.Tool{ .build, .run, .repl }) |tool| {
        // `run` needs a program; build and repl take none here.
        const file: []const []const u8 = if (tool == .run) &.{"m.mojo"} else &.{};
        const o = try parseOk(a, tool, try std.mem.concat(a, []const u8, &.{ file, &.{ "--generated", "example/app/protos=gen/a", "--generated=example/proto/messages=gen/b" } }));
        try std.testing.expectEqual(@as(usize, 2), o.generated.len);
        try std.testing.expectEqualStrings("example/app/protos", o.generated[0].id);
        try std.testing.expectEqualStrings("gen/a", o.generated[0].dir);
        try std.testing.expectEqualStrings("example/proto/messages", o.generated[1].id);
        try std.testing.expectEqualStrings("gen/b", o.generated[1].dir);
        try parseUsage(a, tool, try std.mem.concat(a, []const u8, &.{ file, &.{ "--generated", "example/app/protos" } }));
        try parseUsage(a, tool, try std.mem.concat(a, []const u8, &.{ file, &.{"--generated"} }));
        try parseUsage(a, tool, try std.mem.concat(a, []const u8, &.{ file, &.{"--generated=example/app/protos="} }));
    }
    const with_file = try parseOk(a, .build, &.{ "m.mojo", "--generated", "example/app/protos=gen" });
    try std.testing.expectEqualStrings("m.mojo", with_file.file.?);
    try std.testing.expectEqual(@as(usize, 1), with_file.generated.len);
}

test "options: build with no program takes --out-dir in both spellings; repl takes --debugserver" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const none = try parseOk(a, .build, &.{"--print-cmd"});
    try std.testing.expect(none.file == null);
    try std.testing.expect(none.out_dir == null);
    const spaced = try parseOk(a, .build, &.{ "--out-dir", "out", "--prefix", "/e" });
    try std.testing.expect(spaced.file == null);
    try std.testing.expectEqualStrings("out", spaced.out_dir.?);
    const joined = try parseOk(a, .build, &.{"--out-dir=dist/x"});
    try std.testing.expectEqualStrings("dist/x", joined.out_dir.?);
    const with_file = try parseOk(a, .build, &.{ "m.mojo", "-o", "m" });
    try std.testing.expectEqualStrings("m.mojo", with_file.file.?);
    const repl = try parseOk(a, .repl, &.{ "--debugserver", "/x/debugserver" });
    try std.testing.expectEqualStrings("/x/debugserver", repl.debugserver.?);
    const repl2 = try parseOk(a, .repl, &.{"--debugserver=/y"});
    try std.testing.expectEqualStrings("/y", repl2.debugserver.?);
}

test "repl searches for a debugserver unless one is named; an empty LLDB_DEBUGSERVER_PATH names none" {
    try std.testing.expect(searchesDebugserver(.repl, null, false, null));
    try std.testing.expect(searchesDebugserver(.repl, null, false, ""));
    try std.testing.expect(!searchesDebugserver(.repl, null, false, "/x/debugserver"));
    try std.testing.expect(!searchesDebugserver(.repl, "/y/debugserver", false, null));
    try std.testing.expect(!searchesDebugserver(.repl, null, true, null));
    try std.testing.expect(!searchesDebugserver(.build, null, false, null));
    try std.testing.expect(!searchesDebugserver(.run, null, false, ""));
}

test "options: usage errors" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try parseUsage(a, .run, &.{"--print-cmd"}); // no program
    try parseUsage(a, .run, &.{ "a.mojo", "b.mojo" }); // two programs
    try parseUsage(a, .build, &.{ "a.mojo", "b.mojo" });
    try parseUsage(a, .build, &.{ "-o", "x" }); // -o names one program's file
    try parseUsage(a, .build, &.{"--out-dir"}); // flag without value
    try parseUsage(a, .build, &.{ "--out-dir=", "--print-cmd" });
    try parseUsage(a, .build, &.{ "a.mojo", "--out-dir", "d" }); // --out-dir is for a build with no program
    try parseUsage(a, .run, &.{ "a.mojo", "--out-dir", "d" }); // build only
    try parseUsage(a, .repl, &.{"--debugserver"});
    try parseUsage(a, .build, &.{ "a.mojo", "--debugserver", "/d" }); // repl only
    try parseUsage(a, .run, &.{ "a.mojo", "--debugserver", "/d" });
    try parseUsage(a, .run, &.{ "a.mojo", "-o", "x" }); // -o is build only
    try parseUsage(a, .repl, &.{"a.mojo"}); // repl takes no program
    try parseUsage(a, .build, &.{ "a.mojo", "--prefix" }); // flag without value
    try parseUsage(a, .build, &.{ "a.mojo", "--os", "windows" });
    try parseUsage(a, .build, &.{ "a.mojo", "--frobnicate" });
    try parseUsage(a, .run, &.{ "a.mojo", "--os", "linux" }); // --os without --print-cmd
    try parseUsage(a, .repl, &.{"--os=macos"});
}

// Defect caught: `--bin` accepted by a command that has no use for it, taken together with a file, or with no value.
test "run --bin: a program of an installed package in place of a file, for run only" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const spaced = try parseOk(a, .run, &.{ "--bin", "benchy:agg_state_bench" });
    try std.testing.expectEqualStrings("benchy:agg_state_bench", spaced.bin.?);
    try std.testing.expect(spaced.file == null);
    const joined = try parseOk(a, .run, &.{ "--prefix", "/env", "--bin=benchy:spsc_ring_bench" });
    try std.testing.expectEqualStrings("benchy:spsc_ring_bench", joined.bin.?);
    try parseUsage(a, .run, &.{"--bin"});
    try parseUsage(a, .run, &.{"--bin="});
    try parseUsage(a, .run, &.{ "--bin", "benchy:x", "m.mojo" });
    try parseUsage(a, .run, &.{ "m.mojo", "--bin", "benchy:x" });
    try parseUsage(a, .build, &.{ "--bin", "benchy:x" });
    try parseUsage(a, .repl, &.{ "--bin", "benchy:x" });
    // A run with a file is what it was.
    try std.testing.expectEqualStrings("m.mojo", (try parseOk(a, .run, &.{"m.mojo"})).file.?);
    try parseUsage(a, .run, &.{});
}

// Defect caught: arguments after `--` dropped, reordered, or parsed as mopm's own options (even when they look like
// flags); arguments taken from a run with no `--`.
test "run: what follows -- is the program's, verbatim; with no -- there are none" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const o = try parseOk(a, .run, &.{ "--bin", "benchy:x", "--", "--prefix", "/no", "--bin=z", "-o", "--", "--opt-level", "9", "" });
    try std.testing.expectEqualStrings("benchy:x", o.bin.?);
    try std.testing.expect(o.prefix == null);
    try std.testing.expectEqual(@as(?u8, null), o.opt_level);
    try std.testing.expectEqual(@as(usize, 8), o.program_args.len);
    try std.testing.expectEqualStrings("--prefix", o.program_args[0]);
    try std.testing.expectEqualStrings("--", o.program_args[4]);
    try std.testing.expectEqualStrings("", o.program_args[7]);
    try std.testing.expectEqual(@as(usize, 0), (try parseOk(a, .run, &.{"m.mojo"})).program_args.len);
    try std.testing.expectEqual(@as(usize, 0), (try parseOk(a, .run, &.{ "m.mojo", "--" })).program_args.len);
    // `--` is still not an option of the other commands.
    try parseUsage(a, .build, &.{ "m.mojo", "--", "x" });
}

// Defect caught: an optimisation level that never reaches the compile command, or one outside mojo's 0 to 3.
test "run --opt-level: 0 to 3, in both spellings, for run only" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try std.testing.expectEqual(@as(?u8, 3), (try parseOk(a, .run, &.{ "m.mojo", "--opt-level", "3" })).opt_level);
    try std.testing.expectEqual(@as(?u8, 0), (try parseOk(a, .run, &.{ "--opt-level=0", "m.mojo" })).opt_level);
    try parseUsage(a, .run, &.{ "m.mojo", "--opt-level", "4" });
    try parseUsage(a, .run, &.{ "m.mojo", "--opt-level=x" });
    try parseUsage(a, .run, &.{ "m.mojo", "--opt-level" });
    try parseUsage(a, .build, &.{ "m.mojo", "--opt-level", "3" });
    // The level reaches the command, between `run` and the program; no level leaves the command as it was.
    const flags = try optFlags(a, 2);
    try std.testing.expectEqual(@as(usize, 2), flags.len);
    try std.testing.expectEqualStrings("--optimization-level", flags[0]);
    try std.testing.expectEqualStrings("2", flags[1]);
    try std.testing.expectEqual(@as(usize, 0), (try optFlags(a, null)).len);
}

// The build setting's flags: --runs-on and --host on build and run, in both spellings, kept as given for
// src/core/build_setting.zig to check.
test "options: --runs-on on build and run, in both spellings; an empty value is a usage error; repl has none" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try std.testing.expectEqualStrings("aws-lambda", (try parseOk(a, .build, &.{ "m.mojo", "--runs-on", "aws-lambda" })).setting.runs_on.?);
    try std.testing.expectEqualStrings("cloud-run", (try parseOk(a, .run, &.{ "--runs-on=cloud-run", "m.mojo" })).setting.runs_on.?);
    // With no program, for the targets of mopm.toml.
    try std.testing.expectEqualStrings("machine", (try parseOk(a, .build, &.{ "--runs-on", "machine", "--print-cmd" })).setting.runs_on.?);
    // The value is checked by the resolver, which words the message the same for every command.
    try std.testing.expectEqualStrings("lambda", (try parseOk(a, .build, &.{ "m.mojo", "--runs-on", "lambda" })).setting.runs_on.?);
    try std.testing.expectEqual(@as(?[]const u8, null), (try parseOk(a, .build, &.{"m.mojo"})).setting.runs_on);
    try parseUsage(a, .build, &.{ "m.mojo", "--runs-on" });
    try parseUsage(a, .run, &.{ "m.mojo", "--runs-on=" });
    try parseUsage(a, .repl, &.{ "--runs-on", "machine" });
    // After `--` it is the program's.
    const after = try parseOk(a, .run, &.{ "m.mojo", "--", "--runs-on", "machine" });
    try std.testing.expectEqual(@as(?[]const u8, null), after.setting.runs_on);
    try std.testing.expectEqualStrings("--runs-on", after.program_args[0]);
}

test "options: --host on build and run, in both spellings; an empty value is a usage error; repl has none" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const both = try parseOk(a, .build, &.{ "m.mojo", "--runs-on", "machine", "--host", "owned" });
    try std.testing.expectEqualStrings("machine", both.setting.runs_on.?);
    try std.testing.expectEqualStrings("owned", both.setting.host.?);
    const alone = try parseOk(a, .run, &.{ "--host=shared", "m.mojo" });
    try std.testing.expectEqualStrings("shared", alone.setting.host.?);
    try std.testing.expectEqual(@as(?[]const u8, null), alone.setting.runs_on);
    try std.testing.expectEqualStrings("owned", (try parseOk(a, .build, &.{ "--host", "owned" })).setting.host.?);
    try std.testing.expectEqual(@as(?[]const u8, null), (try parseOk(a, .run, &.{"m.mojo"})).setting.host);
    try parseUsage(a, .build, &.{ "m.mojo", "--host" });
    try parseUsage(a, .run, &.{ "m.mojo", "--host=" });
    try parseUsage(a, .repl, &.{"--host=owned"});
}

test "build and run: the setting's defines are the first compiler flags, before run's --optimization-level; none leaves the flags as they were" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const lambda = try core.build_setting.defines(a, .{ .runs_on = .aws_lambda });
    const owned = try core.build_setting.defines(a, .{ .runs_on = .machine, .host = .owned });
    const words = struct {
        fn expect(want: []const []const u8, got: []const []const u8) !void {
            try std.testing.expectEqual(want.len, got.len);
            for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
        }
    };
    try words.expect(&.{ "-D", "MOPM_RUNS_ON=aws-lambda" }, try compileFlags(a, .build, lambda, null));
    try words.expect(&.{ "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=owned", "--optimization-level", "3" }, try compileFlags(a, .run, owned, 3));
    try words.expect(&.{ "-D", "MOPM_RUNS_ON=aws-lambda" }, try compileFlags(a, .run, lambda, null));
    // No setting: build has no flags, run has only its level.
    try words.expect(&.{}, try compileFlags(a, .build, &.{}, null));
    try words.expect(&.{ "--optimization-level", "2" }, try compileFlags(a, .run, &.{}, 2));
    try words.expect(&.{}, try compileFlags(a, .repl, &.{}, null));

    // The command as mopm prints it: the defines between `build` and the first -I.
    const cmd = try mojo_cmd.construct(a, .{ .tool = .build, .prefix = "/e", .os = .linux, .file = "m.mojo", .out = "m", .include_dirs = &.{"src"}, .flags = try compileFlags(a, .build, owned, null) }, try core.link_planner.plan(a, &.{}));
    try words.expect(&.{ "/e/bin/mojo", "build", "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=owned", "-I", "src", "-Xlinker", "-rpath", "-Xlinker", "/e/lib", "-o", "m", "m.mojo" }, cmd.argv);
}
