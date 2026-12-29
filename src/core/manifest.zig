//! mopm.toml: read with the TOML subset in toml.zig, then checked against
//! spec/mopm-toml.md. Unknown tables and keys are refused, so a typo is an error
//! rather than a setting that silently does nothing; `[package.metadata]` is the one place a
//! tool other than mopm keeps its settings, and mopm neither checks nor changes it.
//!
//! `writeJson` prints the checked manifest in one fixed shape (`mopm metadata`):
//! every section is present, absent optional values are null, and entries keep
//! the order of the file (`metadata`, under `package`, only when the file has `[package.metadata]`; `build` only when
//! the file has `[build]`; `entry`, under `targets.lib`, only when it is true).

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("toml.zig");
const metadata = @import("metadata.zig");
const native_link = @import("native_link.zig");
const semver = @import("semver.zig");
const names = @import("names.zig");

pub const Diagnostic = toml.Diagnostic;
pub const Error = toml.Error;

pub const Package = struct {
    /// `[package] name` as written: `<namespace>/<name>` (src/core/names.zig).
    full_name: []const u8,
    /// The part of `full_name` before the `/`: a GitHub login in lower case.
    namespace: []const u8,
    /// The part of `full_name` after the `/`: the import name, which Mojo code imports and which names the library
    /// directory and its `.mojoc`. The lock, the index, the channel, the staged set and the unit graph still key a
    /// package by this name alone; their namespaced versions (docs/design/namespaces.md, section 13, ns-C3) key it by
    /// `full_name`.
    name: []const u8,
    version: []const u8,
    description: ?[]const u8 = null,
    license: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    readme: ?[]const u8 = null,
    /// `[package] publish = false`: the package is a member of a workspace but is never staged, packed for a
    /// registry or published (a test-support helper). Every other command treats it like any member.
    publish: bool = true,
    /// `[package.metadata]`: settings of other tools. mopm checks nothing in it and keeps it as written
    /// (spec/mopm-toml.md, "Other tools' settings"); null when absent.
    metadata: ?*const toml.Table = null,
};

/// Where a Mojo dependency comes from: a version requirement or a local path.
pub const Source = union(enum) { version: []const u8, path: []const u8 };

/// `requirement` is the `version` of a dependency that also has a `path`: `source` is then the path (lock, build
/// and sync use it), and the requirement is what `pack` and `publish` write in its place.
pub const Dep = struct {
    /// The key as written: `<namespace>/<name>`.
    full_name: []const u8,
    namespace: []const u8,
    /// The import name, the part after the `/` (see `Package.name`).
    name: []const u8,
    source: Source,
    requirement: ?[]const u8 = null,
};

/// What a native dependency asks for.
pub const NativeDepKind = enum { shared, static };

pub const NativeDep = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    kind: ?NativeDepKind = null,
    /// `link`: mopm computes the linker flags. `load`: the package loads the
    /// library itself at run time.
    mode: metadata.Mode = .link,
};

/// `[native.<id>]`: a native library the package builds and ships.
pub const NativeLib = struct {
    id: []const u8,
    kind: metadata.Kind = .shared,
    mode: metadata.Mode = .link,
    build: ?[]const u8 = null,
    outputs: []const []const u8 = &.{},
    /// Sonames of other packages' native libraries this one needs (the static link order, and the diagnostics of a
    /// closure that lacks one).
    needs: []const []const u8 = &.{},
    /// An exclusivity group: a closure may hold one owner per group. "" for none.
    exclusive: []const u8 = "",
    /// The archive's file name (`lib<name>.a`); "" for `lib<id>.a`. Meant for a native the build system builds (`srcs`).
    /// A static archive's only: a shared library is `lib<id>.so` or `lib<id>.dylib` (`fileName`).
    soname: []const u8 = "",
    /// Globs, relative to the package, of the C sources and headers of a native the build system builds.
    srcs: []const []const u8 = &.{},
    hdrs: []const []const u8 = &.{},
    /// Compiler flags for every platform, then those of one OS appended after them.
    cflags: []const []const u8 = &.{},
    cflags_by_os: OsFlags = .{},
    /// Include directories, relative to the package; empty means the directories holding `hdrs` files.
    includes: []const []const u8 = &.{},
    /// The library is built by something else (a build system's own rule): a static archive, packed as `lib<id>.a`
    /// (or `soname`), or a shared library, `lib<id>.so` on Linux and `lib<id>.dylib` on macOS. mopm compiles nothing
    /// for it, so it has no `srcs`, `hdrs`, `cflags`, `cflags_by_os`, `includes`, `build` or `outputs`.
    provided: bool = false,
    /// System libraries the final link of any consumer adds, as `-l<name>` after all archives (`native_link.allowed`).
    link: []const []const u8 = &.{},

    /// The archive file name: `soname`, else `lib<id>.a`.
    pub fn archiveName(self: NativeLib, arena: Allocator) Allocator.Error![]const u8 {
        if (self.soname.len > 0) return self.soname;
        return std.fmt.allocPrint(arena, "lib{s}.a", .{self.id});
    }

    /// The library's file name on `os`: `lib<id>.so` (Linux) or `lib<id>.dylib` (macOS) for a shared library, else
    /// the archive name. A build system gives the file of this name, and the unit graph names it.
    pub fn fileName(self: NativeLib, arena: Allocator, os: metadata.Os) Allocator.Error![]const u8 {
        if (self.kind != .shared) return self.archiveName(arena);
        return std.fmt.allocPrint(arena, "lib{s}.{s}", .{ self.id, if (os == .macos) "dylib" else "so" });
    }
};

/// `cflags_by_os`: the operating systems a native's flags can be given for.
pub const OsFlags = struct {
    linux: []const []const u8 = &.{},
    macos: []const []const u8 = &.{},
};

pub const Bin = struct { name: []const u8, path: []const u8 };

pub const Targets = struct {
    lib: ?[]const u8 = null,
    /// `[targets] lib = { ..., entry = true }`: the library is an entry library, which turns the build setting into a
    /// concrete runtime and request entry, so its sources may read `MOPM_RUNS_ON` and `MOPM_HOST` inside a function body
    /// (src/core/setting_reads.zig; docs/design/build-settings.md, section 1).
    lib_entry: bool = false,
    bins: []const Bin = &.{},
    tests: []const []const u8 = &.{},
};

/// `[generated.<id>]`: a library source the build system generates (docs/design/generated-sources.md, section 1). mopm
/// never runs or fetches the generator: `plan` hashes `inputs` into a `generate` unit and the library compiles the
/// generator's output, which the build gives to `mopm unit build` with `--generated`.
pub const Generated = struct {
    id: []const u8,
    /// The generator's name and version, as text: it moves the keys of the `generate` unit and of the library.
    generator: []const u8,
    /// Globs, relative to the package, of the package's own files the generator reads (the rules of a native's `srcs`).
    inputs: []const []const u8,
    /// The directory the output becomes, relative to the package: the library directory or below it.
    out: []const u8,
};

/// `[build] runs-on`: where a program runs (docs/design/build-settings.md, section 1).
pub const RunsOn = enum {
    aws_lambda,
    cloud_run,
    machine,

    /// The value as `mopm.toml` writes it.
    pub fn spelling(r: RunsOn) []const u8 {
        return switch (r) {
            .aws_lambda => "aws-lambda",
            .cloud_run => "cloud-run",
            .machine => "machine",
        };
    }

    /// The place `text` spells, or null.
    pub fn fromSpelling(text: []const u8) ?RunsOn {
        for ([_]RunsOn{ .aws_lambda, .cloud_run, .machine }) |r| {
            if (std.mem.eql(u8, r.spelling(), text)) return r;
        }
        return null;
    }
};

/// `[build] host`, with `runs-on = "machine"` only: whether the program shares the machine with other programs or owns it.
pub const Host = enum { shared, owned };

/// `[build]`: where the package's programs run. Checked when the file is read: a known place, `host` exactly when the
/// place is `machine`, and only in a package with programs (`[targets] bins`), since a library never sets it.
pub const Build = struct {
    runs_on: RunsOn,
    host: ?Host = null,
};

pub const Manifest = struct {
    package: Package,
    /// The Mojo versions, from `[package] mojo` (`mojo_all`) or `[toolchain] mojo`.
    mojo: []const []const u8 = &.{},
    /// `[package] mojo`: the package builds for every version listed (one
    /// `.mojoc` each), and a lock covers all of them. `[toolchain] mojo`, the
    /// older form, lists alternatives: a lock is for the first that resolves.
    mojo_all: bool = false,
    dependencies: []const Dep = &.{},
    dev_dependencies: []const Dep = &.{},
    native_dependencies: []const NativeDep = &.{},
    native: []const NativeLib = &.{},
    targets: Targets = .{},
    /// `[build]`; null when the file has none.
    build: ?Build = null,
    /// `[generated.<id>]`, in the order of the file.
    generated: []const Generated = &.{},
    /// What mopm says about the file without refusing it, one line each (the callers print them): a dependency key
    /// whose import name is a module of the Mojo standard library.
    warnings: []const []const u8 = &.{},
};

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// Why `name` cannot be an import name, or null if it can (src/core/names.zig). `overlay.zig` checks the flat member
/// names of a version 1 plan.json with it.
pub const nameProblem = names.nameProblem;

/// Parses and checks a mopm.toml, or fails with `diag` set.
pub fn parse(arena: Allocator, src: []const u8, diag: *Diagnostic) Error!Manifest {
    const root = try toml.parse(arena, src, diag);
    var c = Checker{ .arena = arena, .diag = diag, .warnings = std.ArrayList([]const u8).init(arena) };
    return c.manifest(root);
}

const Table = *const toml.Table;
const Entry = *const toml.Entry;

const Checker = struct {
    arena: Allocator,
    diag: *Diagnostic,
    warnings: std.ArrayList([]const u8),

    fn fail(c: *Checker, at: toml.Pos, comptime fmt: []const u8, args: anytype) Error {
        return toml.fail(c.arena, c.diag, at, fmt, args);
    }

    /// Refuses any key of `t` not in `allowed`. `where` names `t` in messages.
    fn onlyKeys(c: *Checker, t: Table, where: []const u8, allowed: []const []const u8) Error!void {
        for (t.entries.items) |*e| {
            if (!isOneOf(e.key, allowed)) return c.fail(e.pos, "unknown key '{s}' in {s}", .{ e.key, where });
        }
    }

    fn table(c: *Checker, e: Entry, where: []const u8) Error!Table {
        switch (e.value) {
            .table => |t| return t,
            else => return c.fail(e.pos, "'{s}' in {s} must be a table, not {s}", .{ e.key, where, e.value.typeName() }),
        }
    }

    fn str(c: *Checker, e: Entry, where: []const u8) Error![]const u8 {
        switch (e.value) {
            .string => |s| return s,
            else => return c.fail(e.pos, "'{s}' in {s} must be a string, not {s}", .{ e.key, where, e.value.typeName() }),
        }
    }

    fn optStr(c: *Checker, t: Table, key: []const u8, where: []const u8) Error!?[]const u8 {
        const e = t.get(key) orelse return null;
        return try c.str(e, where);
    }

    fn optBool(c: *Checker, t: Table, key: []const u8, where: []const u8, default: bool) Error!bool {
        const e = t.get(key) orelse return default;
        return switch (e.value) {
            .boolean => |b| b,
            else => c.fail(e.pos, "'{s}' in {s} must be true or false, not {s}", .{ e.key, where, e.value.typeName() }),
        };
    }

    fn strings(c: *Checker, e: Entry, where: []const u8) Error![]const []const u8 {
        const items = switch (e.value) {
            .array => |a| a,
            else => return c.fail(e.pos, "'{s}' in {s} must be an array of strings, not {s}", .{ e.key, where, e.value.typeName() }),
        };
        var out = std.ArrayList([]const u8).init(c.arena);
        for (items, 0..) |v, n| {
            switch (v) {
                .string => |s| try out.append(s),
                else => return c.fail(e.pos, "'{s}' in {s} must be an array of strings; element {d} is {s}", .{ e.key, where, n + 1, v.typeName() }),
            }
        }
        return try out.toOwnedSlice();
    }

    /// `full` checked as a full name and split; `bare` is the message for a name without a namespace.
    fn fullName(c: *Checker, full: []const u8, at: toml.Pos, what: []const u8, bare: []const u8, std_modules: names.StdModules) Error!names.FullName {
        const parts = names.split(full) orelse return c.fail(at, "{s}", .{bare});
        if (try names.fullNameProblem(c.arena, what, full, std_modules)) |message| return c.fail(at, "{s}", .{message});
        return parts;
    }

    fn manifest(c: *Checker, root: Table) Error!Manifest {
        try c.onlyKeys(root, "mopm.toml", &.{
            "package", "toolchain", "build", "dependencies", "dev-dependencies", "native-dependencies", "native", "targets", "generated",
        });
        const pkg = root.get("package") orelse return c.fail(.{ .line = 1, .col = 1 }, "missing the [package] table", .{});
        const pkg_table = try c.table(pkg, "mopm.toml");
        var m = Manifest{ .package = try c.package(pkg_table) };
        if (pkg_table.get("mojo")) |e| {
            if (root.get("toolchain") != null) return c.fail(e.pos, "mojo is set in [package] and in [toolchain]; keep [package] mojo", .{});
            m.mojo = try c.mojoVersions(e, "[package]");
            m.mojo_all = true;
        }
        if (root.get("toolchain")) |e| m.mojo = try c.toolchain(try c.table(e, "mopm.toml"));
        if (root.get("dependencies")) |e| m.dependencies = try c.deps(try c.table(e, "mopm.toml"), "[dependencies]");
        if (root.get("dev-dependencies")) |e| m.dev_dependencies = try c.deps(try c.table(e, "mopm.toml"), "[dev-dependencies]");
        try c.oneImportName(m, root);
        if (root.get("native-dependencies")) |e| m.native_dependencies = try c.nativeDeps(try c.table(e, "mopm.toml"));
        if (root.get("native")) |e| m.native = try c.nativeLibs(try c.table(e, "mopm.toml"));
        if (root.get("targets")) |e| m.targets = try c.targets(try c.table(e, "mopm.toml"), m.package.name);
        // After [targets]: whether the package has programs decides whether it may say where they run.
        if (root.get("build")) |e| m.build = try c.build(try c.table(e, "mopm.toml"), m.targets.bins.len > 0);
        // After [targets] too: each out must be the library directory or below it.
        if (root.get("generated")) |e| m.generated = try c.generatedTables(try c.table(e, "mopm.toml"), try libraryDir(c.arena, m));
        m.warnings = c.warnings.items;
        return m;
    }

    fn package(c: *Checker, t: Table) Error!Package {
        const where = "[package]";
        try c.onlyKeys(t, where, &.{ "name", "version", "description", "license", "repository", "readme", "publish", "mojo", "metadata" });
        const name_e = t.get("name") orelse return c.fail(t.pos, "[package] is missing 'name'", .{});
        const name = try c.str(name_e, where);
        const bare = try std.fmt.allocPrint(c.arena, "package name '{s}' has no namespace: write name = \"<namespace>/{s}\"", .{ name, name });
        const parts = try c.fullName(name, name_e.pos, "package name", bare, .refuse);
        const version_e = t.get("version") orelse return c.fail(t.pos, "[package] is missing 'version'", .{});
        const version = try c.str(version_e, where);
        if (!semver.isPackageVersion(version)) {
            return c.fail(version_e.pos, "version '{s}' must be exactly MAJOR.MINOR.PATCH (digits, no leading zeros, no pre-release or build part, such as 0.1.0)", .{version});
        }
        return .{
            .full_name = name,
            .namespace = parts.namespace,
            .name = parts.name,
            .version = version,
            .description = try c.optStr(t, "description", where),
            .license = try c.optStr(t, "license", where),
            .repository = try c.optStr(t, "repository", where),
            .readme = try c.optStr(t, "readme", where),
            .publish = try c.optBool(t, "publish", where, true),
            .metadata = if (t.get("metadata")) |e| try c.table(e, where) else null,
        };
    }

    /// Mojo imports a package by its import name, so the package and its dependencies, both tables together, have
    /// one full name per import name (the key of the later entry is the position). The lock, which still keys a package
    /// by its import name alone, could not tell two of them apart.
    fn oneImportName(c: *Checker, m: Manifest, root: Table) Error!void {
        const tables = [_][]const u8{ "dependencies", "dev-dependencies" };
        const lists = [_][]const Dep{ m.dependencies, m.dev_dependencies };
        for (lists, 0..) |list, li| {
            for (list, 0..) |d, di| {
                const at = root.get(tables[li]).?.value.table.get(d.full_name).?.pos;
                if (std.mem.eql(u8, d.name, m.package.name) and !std.mem.eql(u8, d.full_name, m.package.full_name)) {
                    return c.fail(at, "dependency '{s}' has the import name '{s}' of the package {s} itself; Mojo imports a package by the part after '/', so one name holds one package", .{ d.full_name, d.name, m.package.full_name });
                }
                const earlier = [_][]const Dep{ if (li == 0) list[0..di] else m.dependencies, if (li == 1) list[0..di] else &.{} };
                for (earlier) |prev| {
                    for (prev) |o| {
                        if (std.mem.eql(u8, o.name, d.name) and !std.mem.eql(u8, o.full_name, d.full_name)) {
                            return c.fail(at, "dependencies '{s}' and '{s}' have the same import name '{s}'; Mojo imports a package by the part after '/', so one name holds one package", .{ o.full_name, d.full_name, d.name });
                        }
                    }
                }
            }
        }
    }

    fn toolchain(c: *Checker, t: Table) Error![]const []const u8 {
        try c.onlyKeys(t, "[toolchain]", &.{"mojo"});
        const e = t.get("mojo") orelse return c.fail(t.pos, "[toolchain] is missing 'mojo'", .{});
        return c.mojoVersions(e, "[toolchain]");
    }

    /// A version string or an array of them, each exact, none repeated.
    fn mojoVersions(c: *Checker, e: Entry, where: []const u8) Error![]const []const u8 {
        const versions = switch (e.value) {
            .string => |s| try c.arena.dupe([]const u8, &.{s}),
            .array => try c.strings(e, where),
            else => return c.fail(e.pos, "'mojo' in {s} must be a version string or an array of them, not {s}", .{ where, e.value.typeName() }),
        };
        if (versions.len == 0) return c.fail(e.pos, "'mojo' in {s} names no version", .{where});
        for (versions, 0..) |v, i| {
            if (v.len == 0) return c.fail(e.pos, "'mojo' in {s} has an empty version", .{where});
            for (versions[0..i]) |u| {
                if (std.mem.eql(u8, u, v)) return c.fail(e.pos, "'mojo' in {s} lists {s} twice", .{ where, v });
            }
        }
        return versions;
    }

    fn deps(c: *Checker, t: Table, where: []const u8) Error![]const Dep {
        var out = std.ArrayList(Dep).init(c.arena);
        for (t.entries.items) |*e| {
            const parts = try c.fullName(e.key, e.pos, "dependency", try bareDep(c.arena, e), .allow);
            if (names.isStdModule(parts.name)) {
                try c.warnings.append(try std.fmt.allocPrint(c.arena, "{d}:{d}: dependency '{s}' has the import name '{s}', a module of the Mojo standard library (std.{s}); code that imports it shadows the standard module", .{ e.pos.line, e.pos.col, e.key, parts.name, parts.name }));
            }
            var requirement: ?[]const u8 = null;
            const source: Source = switch (e.value) {
                .string => |s| .{ .version = s },
                .table => |sub| blk: {
                    const in = try std.fmt.allocPrint(c.arena, "dependency '{s}'", .{e.key});
                    try c.onlyKeys(sub, in, &.{ "version", "path" });
                    const version = try c.optStr(sub, "version", in);
                    const path = try c.optStr(sub, "path", in);
                    if (version != null and path != null) {
                        requirement = version;
                        break :blk .{ .path = path.? };
                    }
                    if (version) |v| break :blk .{ .version = v };
                    if (path) |p| break :blk .{ .path = p };
                    return c.fail(e.pos, "dependency '{s}' needs 'version' or 'path'", .{e.key});
                },
                else => return c.fail(e.pos, "dependency '{s}' in {s} must be a version string or a table with 'version' or 'path', not {s}", .{ e.key, where, e.value.typeName() }),
            };
            if (source == .path and source.path.len == 0) return c.fail(e.pos, "dependency '{s}' has an empty path", .{e.key});
            // The requirement of a path dependency is checked like any other: pack writes it into the published package.
            const req_text: ?[]const u8 = if (requirement) |r| r else if (source == .version) source.version else null;
            if (req_text) |v| {
                var why: []const u8 = "";
                _ = semver.parseReq(c.arena, v, &why) catch |err| switch (err) {
                    error.Invalid => return c.fail(e.pos, "dependency '{s}' has an invalid version requirement '{s}': {s}", .{ e.key, v, why }),
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            try out.append(.{ .full_name = e.key, .namespace = parts.namespace, .name = parts.name, .source = source, .requirement = requirement });
        }
        return try out.toOwnedSlice();
    }

    fn nativeDeps(c: *Checker, t: Table) Error![]const NativeDep {
        var out = std.ArrayList(NativeDep).init(c.arena);
        for (t.entries.items) |*e| {
            if (!isNativeName(e.key)) {
                return c.fail(e.pos, "native dependency name '{s}' may contain only letters, digits and '_', '-', '.', '+'", .{e.key});
            }
            var dep = NativeDep{ .name = e.key };
            switch (e.value) {
                .string => |s| dep.version = s,
                .table => |sub| {
                    const in = try std.fmt.allocPrint(c.arena, "native dependency '{s}'", .{e.key});
                    try c.onlyKeys(sub, in, &.{ "version", "kind", "mode" });
                    dep.version = try c.optStr(sub, "version", in);
                    if (sub.get("kind")) |k| {
                        const kind = try c.str(k, in);
                        dep.kind = std.meta.stringToEnum(NativeDepKind, kind) orelse
                            return c.fail(k.pos, "'kind' of native dependency '{s}' must be \"shared\" or \"static\", not \"{s}\"", .{ e.key, kind });
                    }
                    if (sub.get("mode")) |k| {
                        const mode = try c.str(k, in);
                        dep.mode = std.meta.stringToEnum(metadata.Mode, mode) orelse
                            return c.fail(k.pos, "'mode' of native dependency '{s}' must be \"link\" or \"load\", not \"{s}\"", .{ e.key, mode });
                    }
                },
                else => return c.fail(e.pos, "native dependency '{s}' must be a version string or a table, not {s}", .{ e.key, e.value.typeName() }),
            }
            try out.append(dep);
        }
        return try out.toOwnedSlice();
    }

    fn nativeLibs(c: *Checker, t: Table) Error![]const NativeLib {
        var out = std.ArrayList(NativeLib).init(c.arena);
        for (t.entries.items) |*e| {
            const in = try std.fmt.allocPrint(c.arena, "[native.{s}]", .{e.key});
            if (!isIdentifier(e.key)) {
                return c.fail(e.pos, "native library id '{s}' must be a lowercase identifier (letters, digits, '_')", .{e.key});
            }
            const sub = try c.table(e, "[native]");
            try c.onlyKeys(sub, in, &.{ "kind", "mode", "build", "outputs", "needs", "exclusive", "soname", "srcs", "hdrs", "cflags", "cflags_by_os", "includes", "provided", "link" });
            var lib = NativeLib{ .id = e.key };
            if (sub.get("kind")) |k| {
                const kind = try c.str(k, in);
                lib.kind = std.meta.stringToEnum(metadata.Kind, kind) orelse
                    return c.fail(k.pos, "'kind' in {s} must be \"shared\", \"static\" or \"both\", not \"{s}\"", .{ in, kind });
            }
            if (sub.get("mode")) |k| {
                const mode = try c.str(k, in);
                lib.mode = std.meta.stringToEnum(metadata.Mode, mode) orelse
                    return c.fail(k.pos, "'mode' in {s} must be \"link\" or \"load\", not \"{s}\"", .{ in, mode });
            }
            lib.build = try c.optStr(sub, "build", in);
            if (sub.get("outputs")) |o| lib.outputs = try c.strings(o, in);
            if (sub.get("needs")) |o| lib.needs = try c.strings(o, in);
            if (try c.optStr(sub, "exclusive", in)) |x| {
                if (x.len == 0) return c.fail(sub.get("exclusive").?.pos, "'exclusive' in {s} must not be empty", .{in});
                if (std.ascii.isWhitespace(x[0]) or std.ascii.isWhitespace(x[x.len - 1])) {
                    return c.fail(sub.get("exclusive").?.pos, "'exclusive' in {s} must not start or end with whitespace (groups are compared exactly)", .{in});
                }
                for (x) |ch| {
                    if (ch < 0x20 or ch == 0x7f) return c.fail(sub.get("exclusive").?.pos, "'exclusive' in {s} must not contain a control character", .{in});
                }
                lib.exclusive = x;
            }
            if (try c.optStr(sub, "soname", in)) |s| {
                if (!isArchiveName(s)) {
                    return c.fail(sub.get("soname").?.pos, "'soname' in {s} must be an archive name lib<name>.a with no other dot, not \"{s}\"", .{ in, s });
                }
                lib.soname = s;
            }
            lib.srcs = try c.memberPaths(sub, "srcs", in, false);
            lib.hdrs = try c.memberPaths(sub, "hdrs", in, false);
            lib.includes = try c.memberPaths(sub, "includes", in, true);
            if (sub.get("cflags")) |o| lib.cflags = try c.strings(o, in);
            if (sub.get("cflags_by_os")) |o| {
                const by_os = try c.table(o, in);
                const where = try std.fmt.allocPrint(c.arena, "cflags_by_os of {s}", .{in});
                for (by_os.entries.items) |*oe| {
                    if (std.mem.eql(u8, oe.key, "linux")) {
                        lib.cflags_by_os.linux = try c.strings(oe, where);
                    } else if (std.mem.eql(u8, oe.key, "macos")) {
                        lib.cflags_by_os.macos = try c.strings(oe, where);
                    } else {
                        return c.fail(oe.pos, "unknown operating system '{s}' in {s}; the known ones are linux and macos", .{ oe.key, where });
                    }
                }
            }
            if (sub.get("link")) |o| {
                lib.link = try c.strings(o, in);
                if (lib.kind != .static or lib.mode != .link) {
                    return c.fail(o.pos, "'link' in {s} needs kind = \"static\" and mode = \"link\": only a linked archive leaves symbols to the system", .{in});
                }
                if (try native_link.problem(c.arena, lib.link)) |why| return c.fail(o.pos, "'link' in {s}: {s}", .{ in, why });
            }
            lib.provided = try c.optBool(sub, "provided", in, false);
            if (lib.provided) try c.providedProblem(sub, in, lib);
            try out.append(lib);
        }
        return try out.toOwnedSlice();
    }

    /// `provided = true` says the library is built elsewhere: a static archive that is linked, or a shared library
    /// (linked or loaded) named `lib<id>.so` and `lib<id>.dylib`, and it may not name anything mopm would compile with.
    fn providedProblem(c: *Checker, sub: Table, in: []const u8, lib: NativeLib) Error!void {
        const at = sub.get("provided").?.pos;
        if (sub.get("kind") == null) return c.fail(at, "'provided' in {s} needs kind = \"static\" or kind = \"shared\"", .{in});
        switch (lib.kind) {
            .static => if (lib.mode != .link) return c.fail(at, "'provided' in {s} needs mode = \"link\", not \"{s}\"", .{ in, @tagName(lib.mode) }),
            .shared => if (sub.get("soname")) |e| {
                return c.fail(e.pos, "'soname' in {s} names a static archive; a provided shared library is lib{s}.so on Linux and lib{s}.dylib on macOS", .{ in, lib.id, lib.id });
            },
            .both => return c.fail(at, "'provided' in {s} needs kind = \"static\" or kind = \"shared\", not \"both\"", .{in}),
        }
        for ([_][]const u8{ "srcs", "hdrs", "cflags", "cflags_by_os", "includes", "build", "outputs" }) |key| {
            if (sub.get(key)) |e| {
                return c.fail(e.pos, "'{s}' in {s} contradicts provided = true: the library is built elsewhere, and mopm compiles nothing for it", .{ key, in });
            }
        }
    }

    /// `[generated]` (`t`): one table per generated source, with the refusals of docs/design/generated-sources.md, section 1.
    /// `lib_dir` is the library directory, relative to the package: every `out` is it or below it.
    fn generatedTables(c: *Checker, t: Table, lib_dir: []const u8) Error![]const Generated {
        var out = std.ArrayList(Generated).init(c.arena);
        // Where each table's `inputs` is, for the refusal of an input below an out.
        var inputs_at = std.ArrayList(toml.Pos).init(c.arena);
        for (t.entries.items) |*e| {
            const in = try std.fmt.allocPrint(c.arena, "[generated.{s}]", .{e.key});
            if (!isIdentifier(e.key)) {
                return c.fail(e.pos, "generated source id '{s}' must be a lowercase identifier (letters, digits, '_')", .{e.key});
            }
            const sub = try c.table(e, "[generated]");
            try c.onlyKeys(sub, in, &.{ "generator", "inputs", "out" });
            const gen_e = sub.get("generator") orelse return c.fail(sub.pos, "{s} needs a 'generator': the generator's name and version", .{in});
            const generator = try c.str(gen_e, in);
            if (std.mem.trim(u8, generator, " \t").len == 0) return c.fail(gen_e.pos, "'generator' in {s} must not be empty", .{in});
            const inputs_e = sub.get("inputs") orelse return c.fail(sub.pos, "{s} needs 'inputs': the package's files the generator reads", .{in});
            const inputs = try c.memberPaths(sub, "inputs", in, false);
            if (inputs.len == 0) return c.fail(inputs_e.pos, "'inputs' in {s} must name at least one file", .{in});
            const out_e = sub.get("out") orelse return c.fail(sub.pos, "{s} needs an 'out': the directory the generator's output becomes", .{in});
            const out_path = try c.str(out_e, in);
            if (memberPathProblem(out_path, false)) |why| return c.fail(out_e.pos, "'out' in {s}: \"{s}\" {s}", .{ in, out_path, why });
            if (!atOrBelow(out_path, lib_dir)) {
                return c.fail(out_e.pos, "'out' in {s}: \"{s}\" is not the library directory {s} or below it; mopm unit build stages a library from below its root", .{ in, out_path, lib_dir });
            }
            for (out.items) |o| {
                if (atOrBelow(out_path, o.out) or atOrBelow(o.out, out_path)) {
                    return c.fail(out_e.pos, "'out' in {s}: \"{s}\" overlaps \"{s}\", the out of [generated.{s}]; two generated sources may not write one directory", .{ in, out_path, o.out, o.id });
                }
            }
            try out.append(.{ .id = e.key, .generator = generator, .inputs = inputs, .out = out_path });
            try inputs_at.append(inputs_e.pos);
        }
        // Once every out is known: a generator's output is never an input, of its own table or of another.
        for (out.items, 0..) |g, i| {
            for (g.inputs) |pattern| {
                for (out.items) |o| {
                    if (!atOrBelow(literalPath(pattern), o.out)) continue;
                    return c.fail(inputs_at.items[i], "'inputs' in [generated.{s}]: \"{s}\" lies under \"{s}\", the out of [generated.{s}]; a generator's output is never an input", .{ g.id, pattern, o.out, o.id });
                }
            }
        }
        return try out.toOwnedSlice();
    }

    /// The array of package-relative paths or globs at `key` of `sub` (empty when absent); a path that is empty,
    /// absolute or leaves the package is refused. `dot_ok`: a lone "." (the package directory) is allowed.
    fn memberPaths(c: *Checker, sub: Table, key: []const u8, in: []const u8, dot_ok: bool) Error![]const []const u8 {
        const e = sub.get(key) orelse return &.{};
        const items = try c.strings(e, in);
        for (items) |p| {
            if (memberPathProblem(p, dot_ok)) |why| return c.fail(e.pos, "'{s}' in {s}: \"{s}\" {s}", .{ key, in, p, why });
        }
        return items;
    }

    /// `import_name` is the package's: the library directory must have that name.
    fn targets(c: *Checker, t: Table, import_name: []const u8) Error!Targets {
        const where = "[targets]";
        try c.onlyKeys(t, where, &.{ "lib", "bins", "tests" });
        var out = Targets{};
        if (t.get("lib")) |e| {
            const lib = try c.table(e, where);
            try c.onlyKeys(lib, "[targets] lib", &.{ "path", "entry" });
            const path = lib.get("path") orelse return c.fail(e.pos, "'lib' in [targets] needs a 'path'", .{});
            const lib_path = try c.str(path, "[targets] lib");
            // Mojo imports a package by its directory's name, so that is the import name the closure check uses.
            const last = std.fs.path.basenamePosix(lib_path);
            if (!std.mem.eql(u8, last, import_name)) {
                return c.fail(path.pos, "'lib' in [targets]: the path '{s}' ends in '{s}', not in the import name '{s}'; Mojo imports a package by its directory's name, so name the directory {s}", .{ lib_path, last, import_name, import_name });
            }
            out.lib = lib_path;
            out.lib_entry = try c.optBool(lib, "entry", "[targets] lib", false);
        }
        if (t.get("bins")) |e| {
            const items = switch (e.value) {
                .array => |a| a,
                else => return c.fail(e.pos, "'bins' in [targets] must be an array of tables, not {s}", .{e.value.typeName()}),
            };
            var bins = std.ArrayList(Bin).init(c.arena);
            for (items, 0..) |v, n| {
                const bin = switch (v) {
                    .table => |b| b,
                    else => return c.fail(e.pos, "'bins' in [targets]: element {d} must be a table with 'name' and 'path', not {s}", .{ n + 1, v.typeName() }),
                };
                try c.onlyKeys(bin, "a [targets] bin", &.{ "name", "path" });
                const name = bin.get("name") orelse return c.fail(bin.pos, "a [targets] bin needs a 'name'", .{});
                const path = bin.get("path") orelse return c.fail(bin.pos, "a [targets] bin needs a 'path'", .{});
                try bins.append(.{ .name = try c.str(name, "a [targets] bin"), .path = try c.str(path, "a [targets] bin") });
            }
            out.bins = try bins.toOwnedSlice();
        }
        if (t.get("tests")) |e| out.tests = try c.strings(e, where);
        return out;
    }

    /// `[build]` (`t`), with the refusals of docs/design/build-settings.md, section 1. `has_programs`: `[targets] bins`
    /// names at least one program.
    fn build(c: *Checker, t: Table, has_programs: bool) Error!Build {
        const where = "[build]";
        try c.onlyKeys(t, where, &.{ "runs-on", "host" });
        if (!has_programs) return c.fail(t.pos, "[build] is for a package with programs; a library reads the setting and never sets it", .{});
        const runs_on_e = t.get("runs-on") orelse return c.fail(t.pos, "[build] is missing 'runs-on'", .{});
        const runs_on_text = try c.str(runs_on_e, where);
        const runs_on = RunsOn.fromSpelling(runs_on_text) orelse {
            return c.fail(runs_on_e.pos, "[build] runs-on = {s} is not a place mopm knows; use \"aws-lambda\", \"cloud-run\" or \"machine\"", .{try quoted(c.arena, runs_on_text)});
        };
        const host_e = t.get("host") orelse {
            if (runs_on == .machine) return c.fail(runs_on_e.pos, "[build] runs-on = \"machine\" needs host = \"shared\" or host = \"owned\"", .{});
            return .{ .runs_on = runs_on };
        };
        const host_text = try c.str(host_e, where);
        switch (runs_on) {
            .aws_lambda => return c.fail(host_e.pos, "[build] host is only for runs-on = \"machine\"; a Lambda function does not own its host (remove host)", .{}),
            .cloud_run => return c.fail(host_e.pos, "[build] host is only for runs-on = \"machine\"; a Cloud Run service does not own its host (remove host)", .{}),
            .machine => {},
        }
        const host = std.meta.stringToEnum(Host, host_text) orelse {
            return c.fail(host_e.pos, "[build] host = {s} is not a host mopm knows; use \"shared\" or \"owned\"", .{try quoted(c.arena, host_text)});
        };
        return .{ .runs_on = runs_on, .host = host };
    }
};

/// `s` as a TOML basic string, for a message that shows a value as it is written.
fn quoted(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out = std.ArrayList(u8).init(arena);
    try tomlStr(out.writer(), s);
    return out.items;
}

/// The message for the dependency `e` whose key has no namespace: the entry as it would be written with one.
fn bareDep(arena: Allocator, e: Entry) Allocator.Error![]const u8 {
    var value = std.ArrayList(u8).init(arena);
    const w = value.writer();
    switch (e.value) {
        .string => |s| try tomlStr(w, s),
        .table => |sub| {
            try w.writeAll("{ ");
            var first = true;
            for ([_][]const u8{ "version", "path" }) |k| {
                const v = sub.get(k) orelse continue;
                if (v.value != .string) continue;
                if (!first) try w.writeAll(", ");
                first = false;
                try w.print("{s} = ", .{k});
                try tomlStr(w, v.value.string);
            }
            try w.writeAll(" }");
        },
        else => try w.writeAll("..."),
    }
    return std.fmt.allocPrint(arena, "dependency '{s}' has no namespace: write it \"<namespace>/{s}\" = {s}", .{ e.key, e.key, value.items });
}

fn tomlStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |b| switch (b) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(b),
    };
    try w.writeByte('"');
}

fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return false;
    for (s) |b| {
        if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '_') return false;
    }
    return true;
}

/// Why `p` is not a path inside the package, or null.
fn memberPathProblem(p: []const u8, dot_ok: bool) ?[]const u8 {
    if (p.len == 0) return "is empty";
    if (p[0] == '/') return "is absolute; write it relative to the package";
    if (dot_ok and std.mem.eql(u8, p, ".")) return null;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return "has an empty path segment";
        if (std.mem.eql(u8, seg, "..")) return "leaves the package with '..'";
        if (std.mem.eql(u8, seg, ".")) return "has a '.' segment; leave it out";
    }
    return null;
}

/// The library directory of `m`, relative to the package and without `.` or empty segments: `[targets] lib`, else
/// `src/<import name>`.
pub fn libraryDir(arena: Allocator, m: Manifest) Allocator.Error![]const u8 {
    const written = m.targets.lib orelse return std.fmt.allocPrint(arena, "src/{s}", .{m.package.name});
    var parts = std.ArrayList([]const u8).init(arena);
    var it = std.mem.splitScalar(u8, written, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        try parts.append(seg);
    }
    return std.mem.join(arena, "/", parts.items);
}

/// Whether the relative path `path` is `dir` or below it, by whole segments (`src/ab` is not below `src/a`); every path
/// is below "".
pub fn atOrBelow(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

/// The directories of the glob `pattern` before its first segment with a wildcard (`*`, `?` or `[`), or the whole
/// pattern when it has none: the one path every file it matches lies at or below.
pub fn literalPath(pattern: []const u8) []const u8 {
    var end: usize = 0;
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |seg| {
        if (std.mem.indexOfAny(u8, seg, "*?[") != null) return if (end == 0) "" else pattern[0 .. end - 1];
        end += seg.len + 1;
    }
    return pattern;
}

/// `lib<name>.a`, the name of a static archive: no other dot, no slash.
fn isArchiveName(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "lib") or !std.mem.endsWith(u8, s, ".a")) return false;
    const stem = s[3 .. s.len - 2];
    if (stem.len == 0) return false;
    for (stem) |ch| {
        if (ch == '.' or ch == '/') return false;
    }
    return true;
}

fn isNativeName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-' and b != '.' and b != '+') return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// JSON (`mopm metadata`)
// ---------------------------------------------------------------------------

/// Writes `m` as JSON, ending with a newline.
pub fn writeJson(m: Manifest, w: anytype) !void {
    const p = m.package;
    try w.writeAll("{\n  \"package\": {\n    \"name\": ");
    try jsonStr(w, p.full_name);
    try w.writeAll(",\n    \"version\": ");
    try jsonStr(w, p.version);
    try w.writeAll(",\n    \"description\": ");
    try jsonOpt(w, p.description);
    try w.writeAll(",\n    \"license\": ");
    try jsonOpt(w, p.license);
    try w.writeAll(",\n    \"repository\": ");
    try jsonOpt(w, p.repository);
    try w.writeAll(",\n    \"readme\": ");
    try jsonOpt(w, p.readme);
    if (p.metadata) |t| {
        try w.writeAll(",\n    \"metadata\": ");
        try jsonTable(w, t);
    }
    try w.writeAll("\n  },\n  \"toolchain\": {\n    \"mojo\": ");
    try jsonStrList(w, m.mojo);
    try w.writeAll("\n  },\n  \"dependencies\": ");
    try jsonObjects(w, m.dependencies, writeDep);
    try w.writeAll(",\n  \"dev-dependencies\": ");
    try jsonObjects(w, m.dev_dependencies, writeDep);
    try w.writeAll(",\n  \"native-dependencies\": ");
    try jsonObjects(w, m.native_dependencies, writeNativeDep);
    try w.writeAll(",\n  \"native\": ");
    try jsonObjects(w, m.native, writeNativeLib);
    try w.writeAll(",\n  \"targets\": {\n    \"lib\": ");
    if (m.targets.lib) |path| {
        try w.writeAll("{\"path\": ");
        try jsonStr(w, path);
        // Left out when false, so that the output for a manifest that never used it is what it was.
        if (m.targets.lib_entry) try w.writeAll(", \"entry\": true");
        try w.writeAll("}");
    } else try w.writeAll("null");
    try w.writeAll(",\n    \"bins\": [");
    for (m.targets.bins, 0..) |b, n| {
        if (n > 0) try w.writeAll(", ");
        try w.writeAll("{\"name\": ");
        try jsonStr(w, b.name);
        try w.writeAll(", \"path\": ");
        try jsonStr(w, b.path);
        try w.writeAll("}");
    }
    try w.writeAll("],\n    \"tests\": ");
    try jsonStrList(w, m.targets.tests);
    try w.writeAll("\n  }");
    // Only when the file has [build], so that the output for a manifest without it is what it was.
    if (m.build) |b| {
        try w.writeAll(",\n  \"build\": {\"runs-on\": ");
        try jsonStr(w, b.runs_on.spelling());
        try w.writeAll(", \"host\": ");
        try jsonOpt(w, if (b.host) |h| @tagName(h) else null);
        try w.writeAll("}");
    }
    try w.writeAll("\n}\n");
}

fn writeDep(w: anytype, d: Dep) !void {
    try w.writeAll("{\"name\": ");
    try jsonStr(w, d.full_name);
    switch (d.source) {
        .version => |v| {
            try w.writeAll(", \"version\": ");
            try jsonStr(w, v);
        },
        .path => |v| {
            try w.writeAll(", \"path\": ");
            try jsonStr(w, v);
            if (d.requirement) |r| {
                try w.writeAll(", \"version\": ");
                try jsonStr(w, r);
            }
        },
    }
    try w.writeAll("}");
}

fn writeNativeDep(w: anytype, d: NativeDep) !void {
    try w.writeAll("{\"name\": ");
    try jsonStr(w, d.name);
    try w.writeAll(", \"version\": ");
    try jsonOpt(w, d.version);
    try w.writeAll(", \"kind\": ");
    try jsonOpt(w, if (d.kind) |k| @tagName(k) else null);
    try w.writeAll(", \"mode\": ");
    try jsonStr(w, @tagName(d.mode));
    try w.writeAll("}");
}

fn writeNativeLib(w: anytype, l: NativeLib) !void {
    try w.writeAll("{\"id\": ");
    try jsonStr(w, l.id);
    try w.writeAll(", \"kind\": ");
    try jsonStr(w, @tagName(l.kind));
    try w.writeAll(", \"mode\": ");
    try jsonStr(w, @tagName(l.mode));
    try w.writeAll(", \"build\": ");
    try jsonOpt(w, l.build);
    try w.writeAll(", \"outputs\": ");
    try jsonStrList(w, l.outputs);
    if (l.provided) try w.writeAll(", \"provided\": true");
    // Left out when absent, so that the output for a manifest that never used them is what it was.
    if (l.needs.len > 0) {
        try w.writeAll(", \"needs\": ");
        try jsonStrList(w, l.needs);
    }
    if (l.exclusive.len > 0) {
        try w.writeAll(", \"exclusive\": ");
        try jsonStr(w, l.exclusive);
    }
    if (l.link.len > 0) {
        try w.writeAll(", \"link\": ");
        try jsonStrList(w, l.link);
    }
    if (l.soname.len > 0) {
        try w.writeAll(", \"soname\": ");
        try jsonStr(w, l.soname);
    }
    const lists = [_]struct { key: []const u8, items: []const []const u8 }{
        .{ .key = "srcs", .items = l.srcs },
        .{ .key = "hdrs", .items = l.hdrs },
        .{ .key = "cflags", .items = l.cflags },
        .{ .key = "includes", .items = l.includes },
    };
    for (lists) |x| {
        if (x.items.len == 0) continue;
        try w.print(", \"{s}\": ", .{x.key});
        try jsonStrList(w, x.items);
    }
    if (l.cflags_by_os.linux.len > 0 or l.cflags_by_os.macos.len > 0) {
        try w.writeAll(", \"cflags_by_os\": {");
        var first = true;
        if (l.cflags_by_os.linux.len > 0) {
            try w.writeAll("\"linux\": ");
            try jsonStrList(w, l.cflags_by_os.linux);
            first = false;
        }
        if (l.cflags_by_os.macos.len > 0) {
            if (!first) try w.writeAll(", ");
            try w.writeAll("\"macos\": ");
            try jsonStrList(w, l.cflags_by_os.macos);
        }
        try w.writeAll("}");
    }
    try w.writeAll("}");
}

/// `[]`, or one object per line.
fn jsonObjects(w: anytype, items: anytype, comptime each: anytype) !void {
    if (items.len == 0) return w.writeAll("[]");
    try w.writeAll("[\n");
    for (items, 0..) |item, n| {
        try w.writeAll("    ");
        try each(w, item);
        try w.writeAll(if (n + 1 < items.len) ",\n" else "\n");
    }
    try w.writeAll("  ]");
}

fn jsonStrList(w: anytype, items: []const []const u8) !void {
    try w.writeAll("[");
    for (items, 0..) |s, n| {
        if (n > 0) try w.writeAll(", ");
        try jsonStr(w, s);
    }
    try w.writeAll("]");
}

fn jsonOpt(w: anytype, s: ?[]const u8) !void {
    if (s) |v| return jsonStr(w, v);
    try w.writeAll("null");
}

/// A TOML value as JSON (tables in file order). Only `[package.metadata]` is written this way.
fn jsonValue(w: anytype, v: toml.Value) anyerror!void {
    switch (v) {
        .string => |s| try jsonStr(w, s),
        .integer => |i| try w.print("{d}", .{i}),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .array => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, n| {
                if (n > 0) try w.writeAll(", ");
                try jsonValue(w, item);
            }
            try w.writeAll("]");
        },
        .table => |t| try jsonTable(w, t),
    }
}

fn jsonTable(w: anytype, t: *const toml.Table) anyerror!void {
    try w.writeAll("{");
    for (t.entries.items, 0..) |e, n| {
        if (n > 0) try w.writeAll(", ");
        try jsonStr(w, e.key);
        try w.writeAll(": ");
        try jsonValue(w, e.value);
    }
    try w.writeAll("}");
}

fn jsonStr(w: anytype, s: []const u8) !void {
    try w.writeAll("\"");
    for (s) |b| {
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{b}),
            else => try w.writeByte(b),
        }
    }
    try w.writeAll("\"");
}

// ---------------------------------------------------------------------------
// Golden tests: tests/manifest/{valid,invalid}. Run from the repository root.
// ---------------------------------------------------------------------------

/// Calls `check(arena, name, toml_source, expected)` for each `<name>.toml` in
/// `dir_path` and its `<name>.<want_ext>`; fails if the directory has none.
fn eachGolden(dir_path: []const u8, want_ext: []const u8, comptime check: anytype) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var seen: usize = 0;
    while (try it.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".toml")) continue;
        seen += 1;
        const name = try arena.dupe(u8, entry.name);
        const src = try dir.readFileAlloc(arena, name, 1 << 20);
        const want_name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ name[0 .. name.len - ".toml".len], want_ext });
        const want = try dir.readFileAlloc(arena, want_name, 1 << 20);
        check(arena, src, want) catch |e| {
            std.debug.print("golden case {s}/{s} failed\n", .{ dir_path, name });
            return e;
        };
    }
    try std.testing.expect(seen > 0);
}

fn checkValid(arena: Allocator, src: []const u8, want: []const u8) !void {
    var diag: Diagnostic = .{};
    const m = parse(arena, src, &diag) catch |e| {
        std.debug.print("refused at {d}:{d}: {s}\n", .{ diag.pos.line, diag.pos.col, diag.message });
        return e;
    };
    var out = std.ArrayList(u8).init(arena);
    try writeJson(m, out.writer());
    try std.testing.expectEqualStrings(want, out.items);
}

fn checkInvalid(arena: Allocator, src: []const u8, want: []const u8) !void {
    var diag: Diagnostic = .{};
    if (parse(arena, src, &diag)) |_| {
        std.debug.print("accepted a manifest that must be refused\n", .{});
        return error.TestUnexpectedResult;
    } else |e| {
        if (e != error.Invalid) return e;
    }
    const got = try std.fmt.allocPrint(arena, "{d}:{d}: {s}\n", .{ diag.pos.line, diag.pos.col, diag.message });
    try std.testing.expectEqualStrings(want, got);
}

test "golden: each tests/manifest/valid/<name>.toml prints <name>.json" {
    try eachGolden("tests/manifest/valid", "json", checkValid);
}

test "golden: each tests/manifest/invalid/<name>.toml is refused with <name>.err" {
    try eachGolden("tests/manifest/invalid", "err", checkInvalid);
}

test "a dependency with a path and a version keeps both; the path is its source" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const head = "[package]\nname = \"example/demo\"\nversion = \"0.1.0\"\n\n[dependencies]\n";
    const m = try parse(arena, head ++ "\"example/both\" = { version = \"^0.3\", path = \"../both\" }\n\"example/only_path\" = { path = \"../p\" }\n\"example/only_version\" = \"1\"\n", &diag);
    try std.testing.expectEqual(@as(usize, 3), m.dependencies.len);
    try std.testing.expectEqualStrings("../both", m.dependencies[0].source.path);
    try std.testing.expectEqualStrings("^0.3", m.dependencies[0].requirement.?);
    try std.testing.expectEqualStrings("../p", m.dependencies[1].source.path);
    try std.testing.expect(m.dependencies[1].requirement == null);
    try std.testing.expectEqualStrings("1", m.dependencies[2].source.version);
    try std.testing.expect(m.dependencies[2].requirement == null);

    // Each half is still checked: the requirement is a requirement, the path is not empty, a third key is unknown.
    try std.testing.expectError(error.Invalid, parse(arena, head ++ "\"example/bb\" = { version = \"=>1\", path = \"../b\" }\n", &diag));
    try std.testing.expectError(error.Invalid, parse(arena, head ++ "\"example/bb\" = { version = \"1\", path = \"\" }\n", &diag));
    try std.testing.expectError(error.Invalid, parse(arena, head ++ "\"example/bb\" = { version = \"1\", path = \"../b\", git = \"x\" }\n", &diag));
}

test "a package's own version is exactly MAJOR.MINOR.PATCH; the registry takes nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};

    for ([_][]const u8{ "0.1.123", "10.20.30", "0.0.0" }) |v| {
        const src = try std.fmt.allocPrint(arena, "[package]\nname = \"example/demo\"\nversion = \"{s}\"\n", .{v});
        const m = parse(arena, src, &diag) catch |e| {
            std.debug.print("refused {s}: {s}\n", .{ v, diag.message });
            return e;
        };
        try std.testing.expectEqualStrings(v, m.package.version);
    }

    for ([_][]const u8{ "1.0.0+b1", "1.0.0-rc.1", "1.0.0.1", "01.0.0", "1.0", "1.0.0+", "1.0.00", "1.0.0 ", "v1.0.0", "1.0.1234567890123456789" }) |v| {
        const src = try std.fmt.allocPrint(arena, "[package]\nname = \"example/demo\"\nversion = \"{s}\"\n", .{v});
        if (parse(arena, src, &diag)) |_| {
            std.debug.print("accepted package version '{s}'\n", .{v});
            return error.TestUnexpectedResult;
        } else |e| {
            try std.testing.expectEqual(error.Invalid, e);
        }
        try std.testing.expectEqual(@as(usize, 3), diag.pos.line);
        const want = try std.fmt.allocPrint(arena, "version '{s}' must be exactly MAJOR.MINOR.PATCH", .{v});
        try std.testing.expect(std.mem.startsWith(u8, diag.message, want));
    }
}

test "dependency requirements keep the full requirement grammar" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const head = "[package]\nname = \"example/demo\"\nversion = \"0.1.0\"\n\n[dependencies]\n";
    const m = parse(arena, head ++ "\"example/bb\" = \">=0.1,<0.2\"\n\"example/cc\" = \"^1.2.3-rc.1\"\n\"example/dd\" = \"~1.2\"\n", &diag) catch |e| {
        std.debug.print("refused: {s}\n", .{diag.message});
        return e;
    };
    try std.testing.expectEqual(@as(usize, 3), m.dependencies.len);
}

test "[package] publish is a boolean that defaults to true; anything else names the key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "[package]\nname = \"example/demo\"\nversion = \"0.1.0\"\n";
    var diag: Diagnostic = .{};
    try std.testing.expect((try parse(a, head, &diag)).package.publish);
    try std.testing.expect((try parse(a, head ++ "publish = true\n", &diag)).package.publish);
    try std.testing.expect(!(try parse(a, head ++ "publish = false\n", &diag)).package.publish);
    for ([_][]const u8{ "\"false\"", "0", "[false]" }) |bad| {
        const text = try std.fmt.allocPrint(a, "{s}publish = {s}\n", .{ head, bad });
        try std.testing.expectError(error.Invalid, parse(a, text, &diag));
        try std.testing.expect(std.mem.indexOf(u8, diag.message, "'publish' in [package] must be true or false") != null);
    }
}
