//! `--generated <full name>/<id>=<dir>` of `mopm build`, `mopm build <file>`, `mopm run`, `mopm repl` and `mopm test`
//! (docs/design/generated-sources.md, section 1, "The other mopm commands"). These commands compile from the tree, which
//! holds no generated source: they take the output of each generator of the package in this directory and of its path
//! dependencies, check it as `mopm unit build` does (src/core/generated.zig), and compile a copy of each library that has
//! one, its hand-written files with the output below its `out`, made in the scratch tree
//! `.mopm/generated/<namespace>/<name>/<name>`. A program beside a library directory that has a copy is compiled from a copy
//! of it beside the library's copy (`program`), since Mojo searches a program's own directory before every `-I`. mopm runs
//! no generator. A project with no `[generated]` table, given no option, is not touched: every command line is what it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const manifest = core.manifest;
const generated = core.generated;

/// Where the copies are made, relative to the project directory.
pub const scratch_dir = ".mopm/generated";

/// A package with generated sources.
pub const Package = struct {
    full_name: []const u8,
    namespace: []const u8,
    name: []const u8,
    /// Its directory relative to the project directory, `/`-separated ("" for the project's own package).
    dir: []const u8,
    /// Its library directory relative to its own directory (`manifest.libraryDir`).
    lib: []const u8,
    tables: []const manifest.Generated,
};

/// What `find` read.
pub const Found = struct {
    /// The packages with generated sources, the project's own first, then its path dependencies as they are found (up to
    /// the manifest that cannot be read, when there is one).
    packages: []const Package,
    /// Why a manifest cannot be read; null when every one was read.
    unreadable: ?[]const u8 = null,
};

/// `rel` below the project directory `root`; `rel` itself when `root` is ".".
fn under(arena: Allocator, root: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, root, ".")) return rel;
    return std.fs.path.join(arena, &.{ root, rel });
}

/// The packages of the project in `root` (`.` for this directory) that have generated sources: its own, and those of its
/// path dependencies at any depth (the dependencies and dev-dependencies of the project, the dependencies of each path
/// dependency, as `mopm build` reads them). None when `root` has no mopm.toml.
pub fn find(arena: Allocator, root: []const u8) !Found {
    var out = std.ArrayList(Package).init(arena);
    var dirs = std.ArrayList([]const u8).init(arena);
    try dirs.append("");
    var i: usize = 0;
    while (i < dirs.items.len) : (i += 1) {
        const dir = dirs.items[i];
        const file = try under(arena, root, if (dir.len == 0) "mopm.toml" else try std.fmt.allocPrint(arena, "{s}/mopm.toml", .{dir}));
        const text = std.fs.cwd().readFileAlloc(arena, file, 1 << 20) catch |e| {
            if (dir.len == 0 and e == error.FileNotFound) return .{ .packages = &.{} };
            return .{ .packages = out.items, .unreadable = try std.fmt.allocPrint(arena, "cannot read {s}: {s}", .{ file, @errorName(e) }) };
        };
        var diag: manifest.Diagnostic = .{};
        const m = manifest.parse(arena, text, &diag) catch |e| {
            if (e != error.Invalid) return e;
            return .{ .packages = out.items, .unreadable = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ file, diag.pos.line, diag.pos.col, diag.message }) };
        };
        if (m.generated.len > 0) {
            try out.append(.{
                .full_name = m.package.full_name,
                .namespace = m.package.namespace,
                .name = m.package.name,
                .dir = dir,
                .lib = try manifest.libraryDir(arena, m),
                .tables = m.generated,
            });
        }
        const groups = [_][]const manifest.Dep{ m.dependencies, if (dir.len == 0) m.dev_dependencies else &.{} };
        for (groups) |group| {
            for (group) |d| {
                const p = switch (d.source) {
                    .path => |p| p,
                    .version => continue,
                };
                const at = try std.fs.path.resolvePosix(arena, if (dir.len == 0) &.{p} else &.{ dir, p });
                var seen = false;
                for (dirs.items) |known| seen = seen or std.mem.eql(u8, known, at);
                if (!seen) try dirs.append(at);
            }
        }
    }
    return .{ .packages = out.items };
}

/// `find` and `prepare` for the project in this directory.
pub fn here(arena: Allocator, given: []const generated.Given, write: bool) !Prepared {
    return prepareIn(arena, ".", given, write);
}

/// `find` and `prepare` for the project in `root`. A manifest that cannot be read is not this file's to report when no
/// `--generated` is given and no table was found before it: the command goes on as it did before generated sources, and
/// reports it itself if it reads the project (`mopm build`) or never reads it (`mopm run`). Otherwise it is refused, so a
/// table is never compiled without its output.
pub fn prepareIn(arena: Allocator, root: []const u8, given: []const generated.Given, write: bool) !Prepared {
    const found = try find(arena, root);
    if (found.unreadable) |why| {
        if (given.len == 0 and found.packages.len == 0) return .{ .ok = .{} };
        return .{ .refused = why };
    }
    return prepare(arena, root, found.packages, given, write);
}

/// What the compile uses, once every output is checked: import directories to put first (each holds a copy of a library,
/// named for its import name, so it is found before the one in the tree), and the copy of the project's own library when
/// it has generated sources.
pub const Staged = struct {
    include_dirs: []const []const u8 = &.{},
    root_lib: ?[]const u8 = null,
    /// Each copy with the directory of the tree it stands in for, in the order of `include_dirs` (`program` reads it).
    copies: []const Copy = &.{},
};

/// A copy of a library, and where the library directory it copies sits in the tree.
pub const Copy = struct {
    /// The directory of the tree that holds the library directory (`.` for the project directory itself).
    tree_parent: []const u8,
    /// The directory that holds the copy: the import directory of `Staged.include_dirs`.
    parent: []const u8,
};

pub const Prepared = union(enum) {
    ok: Staged,
    /// Why the command refuses, before anything is compiled.
    refused: []const u8,
};

fn keyOf(arena: Allocator, p: Package, t: manifest.Generated) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ p.full_name, t.id });
}

/// Checks `given` against `packages` (`find`): each table has one `--generated`, each `--generated` names a table, and each
/// directory is one `mopm unit build` would take. Then, when `write`, makes the copies under `root` (`.` for this
/// directory); without it (`--print-cmd`) nothing is written, and the copies' paths are what a run would use.
pub fn prepare(arena: Allocator, root: []const u8, packages: []const Package, given: []const generated.Given, write: bool) !Prepared {
    for (given, 0..) |one, i| {
        for (given[0..i]) |before| {
            if (std.mem.eql(u8, before.id, one.id)) return .{ .refused = try std.fmt.allocPrint(arena, "--generated {s} is given twice", .{one.id}) };
        }
        if (!try namesTable(arena, packages, one.id)) {
            if (packages.len == 0) return .{ .refused = try std.fmt.allocPrint(arena, "--generated {s}: this package and its path dependencies have no [generated] table", .{one.id}) };
            return .{ .refused = try std.fmt.allocPrint(arena, "--generated {s}: no [generated] table of this package or its path dependencies is {s}", .{ one.id, one.id }) };
        }
    }
    for (packages) |p| {
        for (p.tables) |t| {
            const key = try keyOf(arena, p, t);
            const one = for (given) |x| {
                if (std.mem.eql(u8, x.id, key)) break x;
            } else return .{ .refused = try std.fmt.allocPrint(arena, "{s}: [generated.{s}] is the output of a generator, which mopm does not run; run it and pass --generated {s}=<dir>", .{ p.full_name, t.id, key }) };
            if (try generated.outputProblem(arena, one, &.{t.out})) |why| return .{ .refused = why };
        }
    }
    var includes = std.ArrayList([]const u8).init(arena);
    var copies = std.ArrayList(Copy).init(arena);
    var root_lib: ?[]const u8 = null;
    for (packages) |p| {
        const parent = try under(arena, root, try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ scratch_dir, p.namespace, p.name }));
        const copy = try std.fs.path.join(arena, &.{ parent, p.name });
        const lib = try under(arena, root, if (p.dir.len == 0) p.lib else try std.fmt.allocPrint(arena, "{s}/{s}", .{ p.dir, p.lib }));
        try includes.append(parent);
        try copies.append(.{ .tree_parent = std.fs.path.dirname(lib) orelse ".", .parent = parent });
        if (p.dir.len == 0) root_lib = copy;
        if (!write) continue;
        try std.fs.cwd().deleteTree(parent);
        try std.fs.cwd().makePath(copy);
        try copyLibrary(arena, lib, copy, p);
        for (p.tables) |t| {
            const key = try keyOf(arena, p, t);
            for (given) |one| {
                if (std.mem.eql(u8, one.id, key)) try generated.copyOutput(arena, one.dir, try std.fs.path.join(arena, &.{ copy, generated.belowRoot(t.out, p.lib) }));
            }
        }
    }
    return .{ .ok = .{ .include_dirs = includes.items, .root_lib = root_lib, .copies = copies.items } };
}

/// The file a program is compiled from (`program`).
pub const Program = struct {
    file: []const u8,
    /// The program's own directory when `file` is a copy of it: an import directory after the copies, so that the program
    /// still imports the other modules beside it. Null when the program is compiled where it is.
    own_dir: ?[]const u8 = null,
};

/// The file to compile for the program `file` (relative to the current directory, or absolute). Mojo searches a
/// program's own directory before every `-I`, so a program in the directory of the tree that holds a library directory
/// with generated sources (`src/main.mojo` beside `src/<name>`) would import the tree's library, which lacks them, and
/// not its copy. Such a program is compiled from a copy of it in the copy's parent, beside the copy (written when
/// `write`; with `--print-cmd` only its path is given), with its own directory as an import directory after the copies.
/// Any other program, and a program that cannot be read (the compiler reports it), is compiled where it is.
pub fn program(arena: Allocator, staged: Staged, file: []const u8, write: bool) !Program {
    if (staged.copies.len == 0) return .{ .file = file };
    const cwd = std.fs.cwd();
    cwd.access(file, .{}) catch return .{ .file = file };
    const own = std.fs.path.dirname(file) orelse ".";
    const real = try realOrNull(arena, own) orelse return .{ .file = file };
    for (staged.copies) |c| {
        const tree = try realOrNull(arena, c.tree_parent) orelse continue;
        if (!std.mem.eql(u8, real, tree)) continue;
        const dest = try std.fs.path.join(arena, &.{ c.parent, std.fs.path.basename(file) });
        // `prepare` made the copy's parent when it wrote the copy.
        if (write) try cwd.copyFile(file, cwd, dest, .{});
        return .{ .file = dest, .own_dir = own };
    }
    return .{ .file = file };
}

/// The real path of `path`, or null when it cannot be resolved (it does not exist).
fn realOrNull(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    return std.fs.cwd().realpathAlloc(arena, path) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// `dirs` with `extra` after them, unless it is one of them already or null.
pub fn withDir(arena: Allocator, dirs: []const []const u8, extra: ?[]const u8) Allocator.Error![]const []const u8 {
    const d = extra orelse return dirs;
    for (dirs) |x| {
        if (std.mem.eql(u8, x, d)) return dirs;
    }
    return std.mem.concat(arena, []const u8, &.{ dirs, &.{d} });
}

/// Whether `key` (`<full name>/<id>`) names a table of `packages`.
fn namesTable(arena: Allocator, packages: []const Package, key: []const u8) Allocator.Error!bool {
    for (packages) |p| {
        for (p.tables) |t| {
            if (std.mem.eql(u8, try keyOf(arena, p, t), key)) return true;
        }
    }
    return false;
}

/// Copies the hand-written files of the library directory `from` of `p` to `to`: every regular file whose path has no
/// segment starting with `.` and is not below an `out` (a link is not copied; the compiler, not this copy, says what it
/// makes of a file that is not a source). A library that is all output has no directory in the tree, and nothing is copied.
fn copyLibrary(arena: Allocator, from: []const u8, to: []const u8, p: Package) !void {
    var dir = std.fs.cwd().openDir(from, .{ .iterate = true }) catch |e| {
        if (e == error.FileNotFound) return;
        return e;
    };
    defer dir.close();
    var walker = try dir.walk(arena);
    defer walker.deinit();
    entries: while (try walker.next()) |e| {
        if (e.kind != .file) continue;
        if (std.mem.startsWith(u8, e.path, ".") or std.mem.indexOf(u8, e.path, "/.") != null) continue;
        for (p.tables) |t| {
            if (manifest.atOrBelow(e.path, generated.belowRoot(t.out, p.lib))) continue :entries;
        }
        const dest = try std.fs.path.join(arena, &.{ to, e.path });
        if (std.fs.path.dirname(dest)) |d| try std.fs.cwd().makePath(d);
        try dir.copyFile(e.path, std.fs.cwd(), dest, .{});
    }
}

// A comment for the pull request check: a change here reaches //:build_targets_mojo (removed by the next commit).
