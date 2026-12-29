//! Generated sources (docs/design/generated-sources.md; spec/unit-graph.md, "Generated sources"): a library source that the
//! build system's generator writes and that is not in the tree. mopm never runs a generator. `plan` names it in a
//! `generate` unit (src/core/unit_graph.zig); the commands that compile take the generator's output as a directory,
//! `--generated <id>=<dir>`, which this file checks and stages; the tree must not hold a copy of it (`committedFile`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const test_harness = @import("test_harness.zig");
const unit_graph = @import("unit_graph.zig");

pub const Refused = error{Refused};

/// One `--generated <id>=<dir>`: the id of a generated source and the directory its generator wrote.
pub const Given = struct { id: []const u8, dir: []const u8 };

/// `text` (`<id>=<dir>`) split at its first `=`; null when it has none, or either side is empty.
pub fn parseGiven(text: []const u8) ?Given {
    const at = std.mem.indexOfScalar(u8, text, '=') orelse return null;
    if (at == 0 or at + 1 == text.len) return null;
    return .{ .id = text[0..at], .dir = text[at + 1 ..] };
}

/// The option as the user wrote it, for messages.
pub fn flagText(arena: Allocator, g: Given) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "--generated {s}={s}", .{ g.id, g.dir });
}

const Named = struct { name: []const u8, kind: std.fs.File.Kind };

fn lessNamed(_: void, a: Named, b: Named) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The entries of `dir`, sorted by name.
fn sortedEntries(arena: Allocator, dir: std.fs.Dir) ![]const Named {
    var out = std.ArrayList(Named).init(arena);
    var it = dir.iterate();
    while (try it.next()) |e| try out.append(.{ .name = try arena.dupe(u8, e.name), .kind = e.kind });
    std.mem.sort(Named, out.items, {}, lessNamed);
    return out.items;
}

/// `kind` in words: "named pipe", "character device", "unix domain socket".
fn kindName(arena: Allocator, kind: std.fs.File.Kind) Allocator.Error![]const u8 {
    return std.mem.replaceOwned(u8, arena, @tagName(kind), "_", " ");
}

/// Why the output `g.dir` cannot be staged, or null when it can: it is a directory holding at least one file, every entry
/// below it is a regular file or a directory (no symbolic link, nothing else), no name starts with `.`, every file is a
/// `.mojo` file, no directory is empty, and no file would be a test file of its package (`test_harness.isTestPath`), which
/// `plan` would leave out of a library. `out_paths` are the paths of the output directory from each directory that may be
/// the package directory: a file is refused when it is a test file from any of them. No hash of the output is checked.
pub fn outputProblem(arena: Allocator, g: Given, out_paths: []const []const u8) !?[]const u8 {
    const flag = try flagText(arena, g);
    var dir = std.fs.cwd().openDir(g.dir, .{ .iterate = true }) catch |e| {
        return try std.fmt.allocPrint(arena, "{s}: {s} is not a directory ({s}); give the directory the generator wrote", .{ flag, g.dir, @errorName(e) });
    };
    defer dir.close();
    var files: usize = 0;
    if (try walkProblem(arena, dir, "", flag, out_paths, &files)) |why| return why;
    if (files == 0) return try std.fmt.allocPrint(arena, "{s}: {s} is empty; the generator wrote no file", .{ flag, g.dir });
    return null;
}

fn walkProblem(arena: Allocator, dir: std.fs.Dir, prefix: []const u8, flag: []const u8, out_paths: []const []const u8, files: *usize) !?[]const u8 {
    const entries = try sortedEntries(arena, dir);
    for (entries) |e| {
        const rel = if (prefix.len == 0) e.name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, e.name });
        switch (e.kind) {
            .sym_link => return try std.fmt.allocPrint(arena, "{s}: {s} is a symbolic link; the output is the generator's files themselves", .{ flag, rel }),
            .file, .directory => {},
            else => return try std.fmt.allocPrint(arena, "{s}: {s} is a {s}, neither a file nor a directory", .{ flag, rel, try kindName(arena, e.kind) }),
        }
        if (e.name[0] == '.') return try std.fmt.allocPrint(arena, "{s}: {s} starts with '.'; plan never takes such a name as a library source", .{ flag, rel });
        if (e.kind == .directory) {
            var sub = try dir.openDir(e.name, .{ .iterate = true });
            defer sub.close();
            const before = files.*;
            if (try walkProblem(arena, sub, rel, flag, out_paths, files)) |why| return why;
            if (files.* == before and (try sortedEntries(arena, sub)).len == 0) {
                return try std.fmt.allocPrint(arena, "{s}: {s} is an empty directory", .{ flag, rel });
            }
            continue;
        }
        if (!std.mem.endsWith(u8, e.name, ".mojo")) return try std.fmt.allocPrint(arena, "{s}: {s} is not a .mojo file; a library source is Mojo", .{ flag, rel });
        for (out_paths) |out| {
            const from_package = try std.fmt.allocPrint(arena, "{s}/{s}", .{ out, rel });
            if (test_harness.isTestPath(from_package)) {
                return try std.fmt.allocPrint(arena, "{s}: {s} would be {s}, a test file of its package, which plan leaves out of a library", .{ flag, rel, from_package });
            }
        }
        files.* += 1;
    }
    return null;
}

/// Copies every file below `from` (a directory `outputProblem` has accepted) to the same path below `to`, making
/// directories as needed.
pub fn copyOutput(arena: Allocator, from: []const u8, to: []const u8) !void {
    var src = try std.fs.cwd().openDir(from, .{ .iterate = true });
    defer src.close();
    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next()) |e| {
        if (e.kind != .file) continue;
        const dest = try std.fs.path.join(arena, &.{ to, e.path });
        if (std.fs.path.dirname(dest)) |d| try std.fs.cwd().makePath(d);
        try src.copyFile(e.path, std.fs.cwd(), dest, .{});
    }
}

/// The first entry that is not a directory below `root`/`out`, in sorted order, as a path relative to `root`; null when
/// there is none or `root`/`out` does not exist. A generated source is not committed: such an entry is refused.
pub fn committedFile(arena: Allocator, root: []const u8, out: []const u8) !?[]const u8 {
    const full = try std.fs.path.join(arena, &.{ root, out });
    var dir = std.fs.cwd().openDir(full, .{ .iterate = true }) catch return null;
    defer dir.close();
    return firstFile(arena, dir, out);
}

fn firstFile(arena: Allocator, dir: std.fs.Dir, prefix: []const u8) !?[]const u8 {
    for (try sortedEntries(arena, dir)) |e| {
        const rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, e.name });
        if (e.kind != .directory) return rel;
        var sub = try dir.openDir(e.name, .{ .iterate = true });
        defer sub.close();
        if (try firstFile(arena, sub, rel)) |found| return found;
    }
    return null;
}

/// The refusal of a file `file` in the tree below `out`, the output of `[generated.<id>]` (both paths as the reader names
/// them).
pub fn committedMessage(arena: Allocator, file: []const u8, out: []const u8, id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is in the tree, but {s} is the output of [generated.{s}]; generated sources are not committed: delete it", .{ file, out, id });
}

// ------------------------------------------------------------------------------------------------- mopm unit build

fn refuse(arena: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) (Refused || Allocator.Error) {
    why.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.Refused;
}

/// `out` (a path of the graph) relative to the library root `root`: "" when it is the root.
pub fn belowRoot(out: []const u8, root: []const u8) []const u8 {
    if (out.len == root.len) return "";
    return if (root.len == 0) out else out[root.len + 1 ..];
}

/// The paths of `out` (relative to the workspace) from each directory above the library root `root`: the package
/// directory is one of them, which the graph does not name.
fn candidatePaths(arena: Allocator, out: []const u8, root: []const u8) ![]const []const u8 {
    var paths = std.ArrayList([]const u8).init(arena);
    try paths.append(out);
    var i: usize = 0;
    while (i < root.len) : (i += 1) {
        if (root[i] == '/') try paths.append(out[i + 1 ..]);
    }
    return paths.items;
}

/// Refuses (`why` set) unless `given` are exactly the outputs unit `idx` compiles, each once, and each is a directory that
/// `outputProblem` accepts: a `lib` unit takes one `--generated` for each `generate` unit its `generated` names, and any
/// other unit takes none. Reads the given directories; runs no program.
pub fn verify(arena: Allocator, g: unit_graph.Graph, idx: usize, given: []const Given, why: *[]const u8) !void {
    const u = g.units[idx];
    for (given, 0..) |one, i| {
        for (given[0..i]) |before| {
            if (std.mem.eql(u8, before.id, one.id)) return refuse(arena, why, "--generated {s} is given twice", .{one.id});
        }
        var named = false;
        for (u.generated) |id| named = named or std.mem.eql(u8, id, one.id);
        if (named) continue;
        if (!std.mem.eql(u8, u.kind, "lib")) {
            return refuse(arena, why, "--generated {s}: {s} is a {s} unit, which compiles its own file and imports the library's .mojoc; only a lib unit takes --generated", .{ one.id, u.id, u.kind });
        }
        return refuse(arena, why, "--generated {s}: {s} compiles no output of {s}", .{ one.id, u.id, one.id });
    }
    for (u.generated) |id| {
        const gi = g.find(id) orelse return refuse(arena, why, "{s} compiles the output of {s}, which is no unit of the graph", .{ u.id, id });
        const gu = g.units[gi];
        if (!std.mem.eql(u8, gu.kind, "generate")) return refuse(arena, why, "{s} compiles the output of {s}, which is a {s} unit, not a generate unit", .{ u.id, id, gu.kind });
        if (!manifest.atOrBelow(gu.out, u.root)) return refuse(arena, why, "the out {s} of {s} is not below {s}, the library directory of {s}", .{ gu.out, id, u.root, u.id });
        const one = for (given) |x| {
            if (std.mem.eql(u8, x.id, id)) break x;
        } else return refuse(arena, why, "missing input: --generated {s}=<dir>, the output of the generator of {s}, which {s} compiles", .{ id, id, u.id });
        if (try outputProblem(arena, one, try candidatePaths(arena, gu.out, u.root))) |problem| return refuse(arena, why, "{s}", .{problem});
    }
}

/// Stages each output `verify` accepted for unit `idx`: its files below `<stage_src>/<import>/` at the path of its `out`
/// below the library root.
pub fn stage(arena: Allocator, g: unit_graph.Graph, idx: usize, given: []const Given, stage_src: []const u8) !void {
    const u = g.units[idx];
    for (u.generated) |id| {
        const gu = g.units[g.find(id) orelse return error.BadUnit];
        for (given) |one| {
            if (!std.mem.eql(u8, one.id, id)) continue;
            try copyOutput(arena, one.dir, try std.fs.path.join(arena, &.{ stage_src, u.import, belowRoot(gu.out, u.root) }));
        }
    }
}
