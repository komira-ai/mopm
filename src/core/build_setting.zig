//! The build setting of a compile: where the program runs (`--runs-on`, `[build] runs-on`) and, on a machine, whether
//! it shares or owns its host (`--host`, `[build] host`). One resolver for `mopm build`, `mopm run` and `mopm test`
//! (docs/design/build-settings.md, section 3); spec/build-settings.md is its table, row by row, and the test at the end
//! of this file reads every row.
//!
//! The order, highest first: the flags, then `[build]` of the package whose programs or tests are built, then nothing
//! (no define). `--runs-on` replaces both keys of the manifest, so `host` then comes from `--host` alone; `--host` alone
//! keeps the manifest's `runs-on` and replaces only `host`. The merged setting is checked once.
//!
//! The setting becomes two `-D` defines, `MOPM_RUNS_ON` and, for `machine` only, `MOPM_HOST`, on the `mojo build` (or
//! `mojo run`) of a program or a test, never on the `mojo precompile` of a library. No setting writes no define, so a
//! package without `[build]` compiles with the same command lines as before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const mojo_cmd = @import("mojo_cmd.zig");

pub const Setting = manifest.Build;

/// `--runs-on` and `--host` as given on the command line: null when the flag is absent. The text is checked here, so
/// every command refuses a value with the same words.
pub const Flags = struct {
    runs_on: ?[]const u8 = null,
    host: ?[]const u8 = null,
};

/// What is compiled with the setting. A program's place must be one this OS can build for; a test does not start a
/// place's entry, so it is not refused on macOS.
pub const Use = enum { program, test_file };

pub const Resolved = union(enum) {
    /// The setting, or null: no setting, no define.
    ok: ?Setting,
    /// Why the setting is refused, worded for the user: it names the flag or the file, and the fix.
    refused: []const u8,
};

/// The setting of a compile on `os`, from the manifest's `[build]` (null: none, or a command that reads no manifest)
/// and the flags.
pub fn resolve(arena: Allocator, from_manifest: ?Setting, flags: Flags, os: mojo_cmd.Os, use: Use) Allocator.Error!Resolved {
    var runs_on: ?manifest.RunsOn = null;
    var host: ?manifest.Host = null;
    var from_flag = false;
    if (flags.runs_on) |text| {
        runs_on = manifest.RunsOn.fromSpelling(text) orelse return refuse(arena, "--runs-on {s}: \"{s}\" is not a place mopm knows; use \"aws-lambda\", \"cloud-run\" or \"machine\"", .{ text, text });
        from_flag = true;
    } else if (from_manifest) |b| {
        runs_on = b.runs_on;
        host = b.host;
    }
    if (flags.host) |text| {
        const h = std.meta.stringToEnum(manifest.Host, text) orelse return refuse(arena, "--host {s}: \"{s}\" is not a host mopm knows; use \"shared\" or \"owned\"", .{ text, text });
        const place = runs_on orelse return refuse(arena, "--host {s}: host is only for runs-on = \"machine\"; this build names no place (pass --runs-on machine)", .{text});
        if (place != .machine) return refuse(arena, "--host {s}: host is only for runs-on = \"machine\"; this build runs on \"{s}\"", .{ text, place.spelling() });
        host = h;
    }
    const r = runs_on orelse return .{ .ok = null };
    // Only `--runs-on machine` can get here without a host: the manifest refuses `machine` with none.
    if (r == .machine and host == null) return refuse(arena, "--runs-on machine: runs-on = \"machine\" needs --host shared or --host owned", .{});
    if (use == .program and os == .macos and r != .machine) {
        const where = if (from_flag)
            try std.fmt.allocPrint(arena, "--runs-on {s}", .{r.spelling()})
        else
            try std.fmt.allocPrint(arena, "mopm.toml: [build] runs-on = \"{s}\"", .{r.spelling()});
        return refuse(arena, "{s}: {s} runs Linux programs; build this on Linux (linux-64 or linux-aarch64)", .{ where, placeName(r) });
    }
    return .{ .ok = .{ .runs_on = r, .host = host } };
}

fn refuse(arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Resolved {
    return .{ .refused = try std.fmt.allocPrint(arena, fmt, args) };
}

/// The place as a person names it, for a message.
fn placeName(r: manifest.RunsOn) []const u8 {
    return switch (r) {
        .aws_lambda => "AWS Lambda",
        .cloud_run => "Cloud Run",
        .machine => "a machine",
    };
}

/// The compiler arguments of the setting: `-D MOPM_RUNS_ON=<place>`, then `-D MOPM_HOST=<host>` for a machine; none
/// for no setting.
pub fn defines(arena: Allocator, setting: ?Setting) Allocator.Error![]const []const u8 {
    const s = setting orelse return &.{};
    var out = std.ArrayList([]const u8).init(arena);
    try out.appendSlice(&.{ "-D", try std.fmt.allocPrint(arena, "MOPM_RUNS_ON={s}", .{s.runs_on.spelling()}) });
    if (s.host) |h| try out.appendSlice(&.{ "-D", try std.fmt.allocPrint(arena, "MOPM_HOST={s}", .{@tagName(h)}) });
    return out.toOwnedSlice();
}

/// The compiler flags of a test's `mojo build`, in the order docs/design/build-settings.md (section 2) fixes:
/// `-D ASSERT=all`, the setting's defines right after it, then `--optimization-level <level>`.
pub fn testFlags(arena: Allocator, setting_defines: []const []const u8, opt_level: u8) Allocator.Error![]const []const u8 {
    var out = std.ArrayList([]const u8).init(arena);
    try out.appendSlice(&.{ "-D", "ASSERT=all" });
    try out.appendSlice(setting_defines);
    try out.appendSlice(&.{ "--optimization-level", try std.fmt.allocPrint(arena, "{d}", .{opt_level}) });
    return out.toOwnedSlice();
}

/// The setting of the tests under the package directory `dir`: its `mopm.toml`'s `[build]` (none when the directory
/// has no `mopm.toml`) under `flags`. A manifest that cannot be read or is refused is refused here, naming the file, when
/// a flag is given; with no flag it counts as no setting, so a run without the flags reads the manifest and never stops on
/// it (`mopm test` did not read it before the setting).
pub fn resolveDir(arena: Allocator, dir: []const u8, flags: Flags, os: mojo_cmd.Os, use: Use) Allocator.Error!Resolved {
    const flagged = flags.runs_on != null or flags.host != null;
    const path = try std.fs.path.join(arena, &.{ dir, "mopm.toml" });
    const src = std.fs.cwd().readFileAlloc(arena, path, 1 << 20) catch |e| switch (e) {
        error.FileNotFound => return resolve(arena, null, flags, os, use),
        error.OutOfMemory => return error.OutOfMemory,
        else => return if (flagged) refuse(arena, "{s}: {s}", .{ path, @errorName(e) }) else .{ .ok = null },
    };
    var diag: manifest.Diagnostic = .{};
    const m = manifest.parse(arena, src, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return if (flagged) refuse(arena, "{s}:{d}:{d}: {s}", .{ path, diag.pos.line, diag.pos.col, diag.message }) else .{ .ok = null },
    };
    return resolve(arena, m.build, flags, os, use);
}

// ---------------------------------------------------------------- tests

fn expectWords(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "defines: none for no setting, MOPM_RUNS_ON alone off a machine, MOPM_HOST after it on a machine" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try expectWords(&.{}, try defines(a, null));
    try expectWords(&.{ "-D", "MOPM_RUNS_ON=aws-lambda" }, try defines(a, .{ .runs_on = .aws_lambda }));
    try expectWords(&.{ "-D", "MOPM_RUNS_ON=cloud-run" }, try defines(a, .{ .runs_on = .cloud_run }));
    try expectWords(&.{ "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=shared" }, try defines(a, .{ .runs_on = .machine, .host = .shared }));
    try expectWords(&.{ "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=owned" }, try defines(a, .{ .runs_on = .machine, .host = .owned }));
}

test "testFlags: the defines go right after -D ASSERT=all and before --optimization-level; none leaves the flags as they were" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    try expectWords(&.{ "-D", "ASSERT=all", "--optimization-level", "1" }, try testFlags(a, &.{}, 1));
    try expectWords(
        &.{ "-D", "ASSERT=all", "-D", "MOPM_RUNS_ON=machine", "-D", "MOPM_HOST=owned", "--optimization-level", "3" },
        try testFlags(a, try defines(a, .{ .runs_on = .machine, .host = .owned }), 3),
    );
}

test "resolveDir: the directory's mopm.toml under the flags; no file is no manifest; a refused or unreadable file is named with a flag and is no setting without one" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");

    // No mopm.toml: the flags alone.
    try std.testing.expect((try resolveDir(a, dir, .{}, .linux, .test_file)).ok == null);
    const flag_only = (try resolveDir(a, dir, .{ .runs_on = "cloud-run" }, .linux, .test_file)).ok.?;
    try std.testing.expectEqual(manifest.RunsOn.cloud_run, flag_only.runs_on);

    // A package with [build]: its setting, and the flag over it.
    try tmp.dir.writeFile("mopm.toml",
        \\[package]
        \\name = "example/app"
        \\version = "0.1.0"
        \\
        \\[targets]
        \\bins = [{ name = "app", path = "src/main.mojo" }]
        \\
        \\[build]
        \\runs-on = "machine"
        \\host = "owned"
        \\
    );
    const from_file = (try resolveDir(a, dir, .{}, .linux, .test_file)).ok.?;
    try std.testing.expectEqual(manifest.RunsOn.machine, from_file.runs_on);
    try std.testing.expectEqual(@as(?manifest.Host, .owned), from_file.host);
    const over = (try resolveDir(a, dir, .{ .runs_on = "aws-lambda" }, .linux, .test_file)).ok.?;
    try std.testing.expectEqual(manifest.RunsOn.aws_lambda, over.runs_on);
    try std.testing.expectEqual(@as(?manifest.Host, null), over.host);

    // A refused manifest: the file, the line and column, and the manifest's own message.
    try tmp.dir.writeFile("mopm.toml", "[package]\nname = \"example/app\"\nversion = \"0.1.0\"\n\n[build]\nruns-on = \"machine\"\nhost = \"owned\"\n");
    const want = try std.fmt.allocPrint(a, "{s}/mopm.toml:5:1: [build] is for a package with programs; a library reads the setting and never sets it", .{dir});
    try std.testing.expectEqualStrings(want, (try resolveDir(a, dir, .{ .host = "owned" }, .linux, .test_file)).refused);
    try std.testing.expect((try resolveDir(a, dir, .{}, .linux, .test_file)).ok == null);

    // A mopm.toml that cannot be read as a file.
    try tmp.dir.deleteFile("mopm.toml");
    try tmp.dir.makeDir("mopm.toml");
    const unreadable = try std.fmt.allocPrint(a, "{s}/mopm.toml: IsDir", .{dir});
    try std.testing.expectEqualStrings(unreadable, (try resolveDir(a, dir, .{ .runs_on = "machine", .host = "shared" }, .linux, .test_file)).refused);
    try std.testing.expect((try resolveDir(a, dir, .{}, .linux, .test_file)).ok == null);
}

// The table: spec/build-settings.md. Run from the repository root.

const Row = struct {
    line: usize,
    command: []const u8,
    os: mojo_cmd.Os,
    m_runs_on: []const u8,
    m_host: []const u8,
    f_runs_on: []const u8,
    f_host: []const u8,
    result: []const u8,
};

/// A cell without its spaces and its one pair of backticks; "" for an empty cell.
fn cell(text: []const u8) []const u8 {
    const s = std.mem.trim(u8, text, " ");
    if (s.len >= 2 and s[0] == '`' and s[s.len - 1] == '`') return s[1 .. s.len - 1];
    return s;
}

/// The rows of the table whose header starts `| command |`.
fn readRows(arena: Allocator, text: []const u8) ![]const Row {
    var rows = std.ArrayList(Row).init(arena);
    var in_table = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (std.mem.startsWith(u8, line, "| command |")) {
            in_table = true;
            continue;
        }
        if (!in_table) continue;
        if (!std.mem.startsWith(u8, line, "|")) {
            in_table = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "|---")) continue;
        var cells = std.ArrayList([]const u8).init(arena);
        var it = std.mem.splitScalar(u8, line, '|');
        _ = it.next(); // before the first |
        while (it.next()) |c| try cells.append(c);
        _ = cells.pop(); // after the last |
        if (cells.items.len != 7) {
            std.debug.print("spec/build-settings.md:{d}: {d} cells, not 7\n", .{ n, cells.items.len });
            return error.TestUnexpectedResult;
        }
        try rows.append(.{
            .line = n,
            .command = cell(cells.items[0]),
            .os = std.meta.stringToEnum(mojo_cmd.Os, cell(cells.items[1])) orelse return error.TestUnexpectedResult,
            .m_runs_on = cell(cells.items[2]),
            .m_host = cell(cells.items[3]),
            .f_runs_on = cell(cells.items[4]),
            .f_host = cell(cells.items[5]),
            .result = std.mem.trim(u8, cells.items[6], " "),
        });
    }
    return rows.toOwnedSlice();
}

/// What a row gives: `none`, the defines joined by spaces, or `refused: <message>`.
fn outcome(arena: Allocator, row: Row) ![]const u8 {
    const use: Use = if (std.mem.eql(u8, row.command, "test")) .test_file else .program;
    const reads_manifest = std.mem.eql(u8, row.command, "build") or std.mem.eql(u8, row.command, "test");
    if (!reads_manifest and (row.m_runs_on.len > 0 or row.m_host.len > 0)) return error.TestUnexpectedResult;
    var from_manifest: ?Setting = null;
    if (row.m_runs_on.len > 0 or row.m_host.len > 0) {
        var src = std.ArrayList(u8).init(arena);
        try src.appendSlice("[package]\nname = \"example/app\"\nversion = \"0.1.0\"\n\n[targets]\nbins = [{ name = \"app\", path = \"src/main.mojo\" }]\n\n[build]\n");
        if (row.m_runs_on.len > 0) try src.writer().print("runs-on = {s}\n", .{row.m_runs_on});
        if (row.m_host.len > 0) try src.writer().print("host = {s}\n", .{row.m_host});
        var diag: manifest.Diagnostic = .{};
        const m = manifest.parse(arena, src.items, &diag) catch return std.fmt.allocPrint(arena, "refused: `mopm.toml:{d}:{d}: {s}`", .{ diag.pos.line, diag.pos.col, diag.message });
        from_manifest = m.build;
    }
    const flags = Flags{
        .runs_on = if (row.f_runs_on.len > 0) row.f_runs_on else null,
        .host = if (row.f_host.len > 0) row.f_host else null,
    };
    return switch (try resolve(arena, from_manifest, flags, row.os, use)) {
        .refused => |msg| std.fmt.allocPrint(arena, "refused: `{s}`", .{msg}),
        .ok => |s| if (s == null) "none" else std.fmt.allocPrint(arena, "`{s}`", .{try std.mem.join(arena, " ", try defines(arena, s))}),
    };
}

test "spec/build-settings.md: every row's inputs give its defines or its message" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const text = try std.fs.cwd().readFileAlloc(a, "spec/build-settings.md", 1 << 20);
    const rows = try readRows(a, text);
    // Every command, both systems, and each kind of result have a row: a table cut short fails here.
    var seen = std.StringHashMap(void).init(a);
    for (rows) |row| {
        const got = try outcome(a, row);
        if (!std.mem.eql(u8, row.result, got)) {
            std.debug.print("spec/build-settings.md:{d}: the table says {s}\n  mopm gives {s}\n", .{ row.line, row.result, got });
            return error.TestUnexpectedResult;
        }
        try seen.put(row.command, {});
        try seen.put(@tagName(row.os), {});
        try seen.put(if (std.mem.eql(u8, got, "none")) "none" else if (std.mem.startsWith(u8, got, "refused:")) "refused" else "defines", {});
    }
    for ([_][]const u8{ "build", "build <file.mojo>", "run", "test", "linux", "macos", "none", "defines", "refused" }) |k| {
        if (!seen.contains(k)) {
            std.debug.print("spec/build-settings.md: no row with {s}\n", .{k});
            return error.TestUnexpectedResult;
        }
    }
}

test "the table reader: a row with a cell too few is an error, and a table ends at the first line that is not a row" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = t.allocator();
    const ok = try readRows(a, "text\n| command | os | a | b | c | d | result |\n|---|---|---|---|---|---|---|\n| build | linux | | | `machine` | `owned` | none |\n\n| build | linux | | | | | none |\n");
    try std.testing.expectEqual(@as(usize, 1), ok.len);
    try std.testing.expectEqual(@as(usize, 4), ok[0].line);
    try std.testing.expectEqualStrings("machine", ok[0].f_runs_on);
    try std.testing.expectEqualStrings("", ok[0].m_runs_on);
    try std.testing.expectError(error.TestUnexpectedResult, readRows(a, "| command | os | a | b | c | d | result |\n| build | linux | | | | none |\n"));
    try std.testing.expectError(error.TestUnexpectedResult, readRows(a, "| command | os | a | b | c | d | result |\n| build | windows | | | | | none |\n"));
    // A row of `run` that names a manifest is a mistake of the table: run reads no manifest.
    try std.testing.expectError(error.TestUnexpectedResult, outcome(a, .{ .line = 1, .command = "run", .os = .linux, .m_runs_on = "\"cloud-run\"", .m_host = "", .f_runs_on = "", .f_host = "", .result = "none" }));
}
