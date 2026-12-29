//! Only an entry reads the build setting (docs/design/build-settings.md, section 1, "A library stays runtime-neutral").
//! A library's `.mojoc` is the same for every setting only if no library source reads `MOPM_RUNS_ON` or `MOPM_HOST`, so
//! `mopm plan`, `mopm build`, `mopm pack`, `mopm publish` and `mopm stage` refuse a library source that names either,
//! unless the package declares an entry library: `[targets] lib = { ..., entry = true }`. In an entry library a line at the
//! left margin that names one (a module-level `comptime`) is refused too: the setting is read inside a function body.
//!
//! The check is a text search, line by line, of the library's sources: the `.mojo` files below the library directory that
//! are not tests and not under a name starting with `.`, which are the `srcs` of the library unit of a unit graph. A define is
//! named when its name stands alone, not inside a longer identifier (`MOPM_HOSTNAME` is not `MOPM_HOST`). A line whose first
//! character other than a space or a tab is `#` is a comment and reads nothing. The check compiles nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const test_harness = @import("test_harness.zig");

/// The names of the two defines that carry the build setting.
pub const defines = [_][]const u8{ "MOPM_RUNS_ON", "MOPM_HOST" };

/// A refused line of a source.
pub const Read = struct {
    /// The line's number, from 1.
    line: usize,
    /// The define the line names (the first on the line).
    define: []const u8,
    /// The line is in an entry library and at the left margin: outside any function body.
    module_level: bool,
};

/// The first line of the source `text` that is refused, or null. `entry`: the source is in an entry library, where only a
/// line at the left margin is refused.
pub fn firstRefused(text: []const u8, entry: bool) ?Read {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        const body = std.mem.trimLeft(u8, line, " \t");
        if (body.len == 0 or body[0] == '#') continue;
        const define = firstDefine(line) orelse continue;
        if (!entry) return .{ .line = n, .define = define, .module_level = false };
        if (body.len == line.len) return .{ .line = n, .define = define, .module_level = true };
    }
    return null;
}

/// The define named first on `line`, or null.
fn firstDefine(line: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_at: usize = line.len;
    for (defines) |d| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, d)) |at| : (from = at + 1) {
            const end = at + d.len;
            const alone = (at == 0 or !isIdentByte(line[at - 1])) and (end == line.len or !isIdentByte(line[end]));
            if (!alone) continue;
            if (at < best_at) {
                best = d;
                best_at = at;
            }
            break;
        }
    }
    return best;
}

fn isIdentByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

/// The refusal of `r` in the source `path`, as `<path>:<line>: ...`.
pub fn message(arena: Allocator, path: []const u8, r: Read) Allocator.Error![]const u8 {
    if (r.module_level) {
        return std.fmt.allocPrint(arena, "{s}:{d}: an entry library reads {s} outside a function body; read the build setting inside the function that uses it", .{ path, r.line, r.define });
    }
    return std.fmt.allocPrint(arena, "{s}:{d}: a library reads {s}; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = {{ ..., entry = true }}", .{ path, r.line, r.define });
}

/// The refusal for the library directory `lib` (relative to the package directory `pkg_dir`) of a package, or null when no
/// source of it is refused or it does not exist (there is nothing to check; the command that needs it says so). Each source is
/// named by its path relative to the package directory, and the sources are read in the order of their paths' bytes, so the
/// refusal names the first one.
pub fn checkLibrary(arena: Allocator, pkg_dir: []const u8, lib: []const u8, entry: bool) !?[]const u8 {
    const lib_rel = try relative(arena, lib);
    var root = try std.fs.cwd().openDir(pkg_dir, .{});
    defer root.close();
    var dir = root.openDir(if (lib_rel.len == 0) "." else lib_rel, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer dir.close();
    var paths = std.ArrayList([]const u8).init(arena);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next()) |item| {
        if (item.kind != .file or !std.mem.endsWith(u8, item.path, ".mojo")) continue;
        if (std.mem.startsWith(u8, item.path, ".") or std.mem.indexOf(u8, item.path, "/.") != null) continue;
        const rel = if (lib_rel.len == 0) try arena.dupe(u8, item.path) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ lib_rel, item.path });
        if (test_harness.isTestPath(rel)) continue;
        try paths.append(rel);
    }
    std.mem.sort([]const u8, paths.items, {}, lessPath);
    for (paths.items) |rel| {
        const text = try root.readFileAlloc(arena, rel, 64 << 20);
        if (firstRefused(text, entry)) |r| return try message(arena, rel, r);
    }
    return null;
}

/// `path`, relative to the package, with `/` separators and no empty or `.` segment ("" for the package directory itself).
fn relative(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var parts = std.ArrayList([]const u8).init(arena);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (!std.mem.eql(u8, seg, ".")) try parts.append(seg);
    }
    return std.mem.join(arena, "/", parts.items);
}

fn lessPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------- tests

const library_read =
    \\from std.sys.defines import get_defined_string
    \\
    \\def pool_size() -> Int:
    \\    comptime runs_on = get_defined_string["MOPM_RUNS_ON", ""]()
    \\    return 1 if runs_on == "aws-lambda" else 8
    \\
;

const entry_module_read =
    \\from std.sys.defines import get_defined_string
    \\
    \\comptime HOST = get_defined_string["MOPM_HOST", ""]()
    \\
;

test "a library source that reads MOPM_RUNS_ON in a function body is refused at that line; in an entry library it is accepted" {
    const r = firstRefused(library_read, false).?;
    try std.testing.expectEqual(@as(usize, 4), r.line);
    try std.testing.expectEqualStrings("MOPM_RUNS_ON", r.define);
    try std.testing.expect(!r.module_level);
    try std.testing.expectEqual(@as(?Read, null), firstRefused(library_read, true));
}

test "an entry library that reads the setting at module level is refused at that line, as any library is" {
    const r = firstRefused(entry_module_read, true).?;
    try std.testing.expectEqual(@as(usize, 3), r.line);
    try std.testing.expectEqualStrings("MOPM_HOST", r.define);
    try std.testing.expect(r.module_level);
    const lib = firstRefused(entry_module_read, false).?;
    try std.testing.expectEqual(@as(usize, 3), lib.line);
    try std.testing.expect(!lib.module_level);
}

test "comments, longer identifiers and sources that never name a define are not reads" {
    const text =
        \\# MOPM_RUNS_ON is read by app_entry, not here
        \\    # nor MOPM_HOST, in an indented comment
        \\comptime MOPM_HOSTNAME = "x"
        \\comptime X_MOPM_RUNS_ON = "y"
        \\def f():
        \\    pass
        \\
    ;
    try std.testing.expectEqual(@as(?Read, null), firstRefused(text, false));
    try std.testing.expectEqual(@as(?Read, null), firstRefused(text, true));
    try std.testing.expectEqual(@as(?Read, null), firstRefused("", false));
    // A tab indents a function body as a space does.
    try std.testing.expectEqual(@as(?Read, null), firstRefused("def f():\n\tvar h = get_defined_string[\"MOPM_HOST\", \"\"]()\n", true));
}

test "the define named first on a line is the one reported; a name inside a longer one does not hide a later one" {
    try std.testing.expectEqualStrings("MOPM_HOST", firstRefused("x = (\"MOPM_HOST\", \"MOPM_RUNS_ON\")\n", false).?.define);
    try std.testing.expectEqualStrings("MOPM_RUNS_ON", firstRefused("x = (\"MOPM_RUNS_ON\", \"MOPM_HOST\")\n", false).?.define);
    try std.testing.expectEqualStrings("MOPM_HOST", firstRefused("MOPM_HOSTS MOPM_HOST\n", false).?.define);
    // At the very start and the very end of a line.
    try std.testing.expectEqual(@as(usize, 1), firstRefused("MOPM_HOST", false).?.line);
    try std.testing.expect(firstRefused("MOPM_RUNS_ON", true).?.module_level);
}

test "the messages name the file, the line and the define, and say the fix" {
    const a = std.testing.allocator;
    const lib = try message(a, "src/app_cache/pool.mojo", .{ .line = 12, .define = "MOPM_RUNS_ON", .module_level = false });
    defer a.free(lib);
    try std.testing.expectEqualStrings("src/app_cache/pool.mojo:12: a library reads MOPM_RUNS_ON; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }", lib);
    const entry = try message(a, "src/app_entry/serve.mojo", .{ .line = 3, .define = "MOPM_HOST", .module_level = true });
    defer a.free(entry);
    try std.testing.expectEqualStrings("src/app_entry/serve.mojo:3: an entry library reads MOPM_HOST outside a function body; read the build setting inside the function that uses it", entry);
}

fn put(dir: std.fs.Dir, rel: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(rel)) |d| try dir.makePath(d);
    try dir.writeFile(rel, bytes);
}

test "checkLibrary reads the library's sources in path order, leaves out tests, dot paths and other files, and names the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pkg = try tmp.dir.realpathAlloc(a, ".");

    try put(tmp.dir, "src/app/clean.mojo", "def f():\n    pass\n");
    // Not library sources: a test, a dot directory, a file that is not Mojo, and a program outside the library.
    try put(tmp.dir, "src/app/tests/test_setting.mojo", library_read);
    try put(tmp.dir, "src/app/.cache/x.mojo", library_read);
    try put(tmp.dir, "src/app/NOTES.md", "MOPM_RUNS_ON\n");
    try put(tmp.dir, "src/main.mojo", library_read);
    try std.testing.expectEqual(@as(?[]const u8, null), try checkLibrary(a, pkg, "src/app", false));
    // A library directory that does not exist has nothing to check.
    try std.testing.expectEqual(@as(?[]const u8, null), try checkLibrary(a, pkg, "src/gone", false));

    // Two sources that read it: the refusal names the one whose path sorts first, relative to the package, however written.
    try put(tmp.dir, "src/app/z/late.mojo", library_read);
    try put(tmp.dir, "src/app/pool.mojo", entry_module_read);
    try std.testing.expectEqualStrings(
        "src/app/pool.mojo:3: a library reads MOPM_HOST; only an entry reads the build setting. Make this code generic over [RT: Runtime], or, if this package is an entry library, write [targets] lib = { ..., entry = true }",
        (try checkLibrary(a, pkg, "./src/app/", false)).?,
    );
    // An entry library: the module-level read is still refused, the function-body read is not.
    try std.testing.expectEqualStrings(
        "src/app/pool.mojo:3: an entry library reads MOPM_HOST outside a function body; read the build setting inside the function that uses it",
        (try checkLibrary(a, pkg, "src/app", true)).?,
    );
    try tmp.dir.deleteFile("src/app/pool.mojo");
    try std.testing.expectEqual(@as(?[]const u8, null), try checkLibrary(a, pkg, "src/app", true));
    try std.testing.expectEqualStrings("src/app/z/late.mojo:4", (try checkLibrary(a, pkg, "src/app", false)).?[0.."src/app/z/late.mojo:4".len]);
}

test "checkLibrary passes on an error other than a missing library directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pkg = try tmp.dir.realpathAlloc(a, ".");
    try put(tmp.dir, "src/app", "a file, not a directory");
    try std.testing.expectError(error.NotDir, checkLibrary(a, pkg, "src/app", false));
}
