//! Parser for the `<import name>.mopm.json` file embedded in every installed package
//! (schema 2; see spec/package-metadata.schema.json). `name` and each dependency's `name` are full names
//! (`komira-ai/json`).
//!
//! Unknown keys are ignored; any `schema` but 2 is refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const native_link = @import("native_link.zig");
const names = @import("names.zig");

pub const supported_schema: u32 = 2;

/// Which flavours of a native library the package ships.
pub const Kind = enum { shared, static, both };

/// `link`: mopm computes the linker flags. `load`: the package loads the
/// library itself at run time, so mopm adds nothing.
pub const Mode = enum { link, load };

pub const Dep = struct {
    name: []const u8,
    range: []const u8 = "",
};

/// The operating systems whose files a native library's metadata can name apart.
pub const Os = enum {
    linux,
    macos,

    /// The OS of a conda subdir: `osx-*` is macOS, every other subdir (`linux-64`, `linux-aarch64`) Linux.
    pub fn ofSubdir(subdir: []const u8) Os {
        return if (std.mem.startsWith(u8, subdir, "osx-")) .macos else .linux;
    }

    /// The OS this program runs on, as far as native libraries go.
    pub fn host() Os {
        return if (@import("builtin").os.tag == .macos) .macos else .linux;
    }
};

/// A shared library's name and file on macOS (`macos` in the metadata), where they differ from Linux's.
pub const Platform = struct {
    soname: []const u8,
    /// Relative to the metadata file, as `Native.file`.
    file: []const u8,
};

pub const Native = struct {
    id: []const u8,
    soname: []const u8,
    kind: Kind = .shared,
    mode: Mode = .link,
    /// Shared object, relative to the metadata file (kind shared or both).
    file: []const u8 = "",
    /// Static archive, relative to the metadata file (kind static or both).
    static_file: []const u8 = "",
    /// Sonames of other native libraries (from other packages) this one needs.
    needs: []const []const u8 = &.{},
    /// An exclusivity group (a native library several packages could provide, of which a closure may link one), or "".
    exclusive: []const u8 = "",
    /// System libraries the final link of a consumer adds as `-l<name>` (a static archive only; `native_link.allowed`).
    link: []const []const u8 = &.{},
    /// The soname and file of the library in the files of the `osx-*` subdirs (kind shared only); null: the same as
    /// `soname` and `file`. One metadata file is the same bytes in every subdir's package, so a shared library whose
    /// name differs by OS (`libx.so`, `libx.dylib`) names both.
    macos: ?Platform = null,

    /// This library as it is on `os`: on macOS, `soname` and `file` are those of `macos` when it is given.
    pub fn forOs(self: Native, os: Os) Native {
        var out = self;
        if (os == .macos) {
            if (self.macos) |m| {
                out.soname = m.soname;
                out.file = m.file;
            }
        }
        out.macos = null;
        return out;
    }
};

pub const Metadata = struct {
    schema: u32,
    name: []const u8,
    version: []const u8 = "",
    deps: []const Dep = &.{},
    native: []const Native = &.{},
};

pub const ParseError = error{
    InvalidMetadata,
    UnsupportedSchema,
    EmptyName,
    /// `name`, or the name of a dependency, is not a full name.
    BadName,
    MissingFile,
    BadSoname,
    BadLink,
    /// `macos` on a library that is not kind shared, or naming no file or no library.
    BadMacos,
    OutOfMemory,
};

/// The `-l` name of a library: `libfoo_native.so.1` -> `foo_native`,
/// `libfoo.1.dylib` -> `foo`, `libfoo.a` -> `foo`. Null if `soname` is not of
/// the form `lib<name>.<something>`.
pub fn linkName(soname: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, soname, "lib")) return null;
    const rest = soname[3..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    if (dot == 0 or dot + 1 >= rest.len) return null;
    return rest[0..dot];
}

/// Parse and validate. All returned slices live in `arena` (or in `text`,
/// which must outlive the result).
pub fn parse(arena: Allocator, text: []const u8) ParseError!Metadata {
    const m = std.json.parseFromSliceLeaky(Metadata, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidMetadata,
    };
    if (m.schema == 0) return error.InvalidMetadata;
    if (m.schema != supported_schema) return error.UnsupportedSchema;
    if (m.name.len == 0) return error.EmptyName;
    if (!names.isFullName(m.name)) return error.BadName;
    for (m.deps) |d| {
        if (!names.isFullName(d.name)) return error.BadName;
    }
    for (m.native) |n| {
        if (linkName(n.soname) == null) return error.BadSoname;
        if (n.kind != .static and n.file.len == 0) return error.MissingFile;
        if (n.kind != .shared and n.static_file.len == 0) return error.MissingFile;
        if (n.link.len > 0) {
            if (n.kind != .static or n.mode != .link) return error.BadLink;
            if (!native_link.allAllowed(n.link)) return error.BadLink;
        }
        if (n.macos) |mac| {
            if (n.kind != .shared or linkName(mac.soname) == null or mac.file.len == 0) return error.BadMacos;
        }
    }
    return m;
}

/// `m` with every native library as it is on `os` (`Native.forOs`).
pub fn forOs(arena: Allocator, m: Metadata, os: Os) Allocator.Error!Metadata {
    const natives = try arena.alloc(Native, m.native.len);
    for (m.native, natives) |n, *out| out.* = n.forOs(os);
    var out = m;
    out.native = natives;
    return out;
}

fn arenaFor(t: *std.heap.ArenaAllocator) Allocator {
    return t.allocator();
}

test "linkName strips lib prefix and version suffix" {
    try std.testing.expectEqualStrings("foo", linkName("libfoo.so.1").?);
    try std.testing.expectEqualStrings("foo_native", linkName("libfoo_native.so").?);
    try std.testing.expectEqualStrings("foo", linkName("libfoo.1.dylib").?);
    try std.testing.expectEqualStrings("foo", linkName("libfoo.a").?);
    try std.testing.expect(linkName("foo.so") == null);
    try std.testing.expect(linkName("lib.so") == null);
    try std.testing.expect(linkName("libfoo") == null);
    try std.testing.expect(linkName("libfoo.") == null);
}

test "parse a full document with defaults and unknown keys" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const m = try parse(arenaFor(&t),
        \\{ "schema": 2, "name": "komira-ai/http_client", "version": "0.4.0", "extra": [1, 2],
        \\  "deps": [{"name": "komira-ai/http_core", "range": ">=1.2"}],
        \\  "native": [
        \\    {"id": "a", "soname": "liba.so.1", "file": "lib/liba.so.1", "needs": ["libb.so.1"]},
        \\    {"id": "b", "soname": "libb.so.1", "kind": "both", "mode": "load",
        \\     "file": "lib/libb.so.1", "static_file": "lib/libb.a"}
        \\  ] }
    );
    try std.testing.expectEqualStrings("komira-ai/http_client", m.name);
    try std.testing.expectEqual(@as(usize, 1), m.deps.len);
    try std.testing.expectEqualStrings("komira-ai/http_core", m.deps[0].name);
    try std.testing.expectEqual(@as(usize, 2), m.native.len);
    try std.testing.expectEqual(Kind.shared, m.native[0].kind);
    try std.testing.expectEqual(Mode.link, m.native[0].mode);
    try std.testing.expectEqualStrings("libb.so.1", m.native[0].needs[0]);
    try std.testing.expectEqual(Kind.both, m.native[1].kind);
    try std.testing.expectEqual(Mode.load, m.native[1].mode);
}

test "a package without natives parses" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const m = try parse(arenaFor(&t), "{\"schema\": 2, \"name\": \"komira-ai/pure\"}");
    try std.testing.expectEqual(@as(usize, 0), m.native.len);
    try std.testing.expectEqual(@as(usize, 0), m.deps.len);
}

test "a schema other than 2 is refused, the old one and a higher one alike" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    try std.testing.expectError(error.UnsupportedSchema, parse(a, "{\"schema\": 1, \"name\": \"json\"}"));
    try std.testing.expectError(error.UnsupportedSchema, parse(a, "{\"schema\": 1, \"name\": \"komira-ai/json\"}"));
    try std.testing.expectError(error.UnsupportedSchema, parse(a, "{\"schema\": 3, \"name\": \"komira-ai/json\"}"));
}

test "name and dependency names must be full names" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    try std.testing.expectError(error.BadName, parse(a, "{\"schema\": 2, \"name\": \"json\"}"));
    try std.testing.expectError(error.BadName, parse(a, "{\"schema\": 2, \"name\": \"Komira/json\"}"));
    try std.testing.expectError(error.BadName, parse(a, "{\"schema\": 2, \"name\": \"komira-ai/json\", \"deps\": [{\"name\": \"bb\"}]}"));
    const m = try parse(a, "{\"schema\": 2, \"name\": \"komira-ai/json\", \"deps\": [{\"name\": \"other/bb\"}]}");
    try std.testing.expectEqualStrings("other/bb", m.deps[0].name);
}

test "invalid documents are refused" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    try std.testing.expectError(error.InvalidMetadata, parse(a, "not json"));
    try std.testing.expectError(error.InvalidMetadata, parse(a, "{\"name\": \"o/xx\"}"));
    try std.testing.expectError(error.InvalidMetadata, parse(a, "{\"schema\": 0, \"name\": \"o/xx\"}"));
    try std.testing.expectError(error.InvalidMetadata, parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [{"id": "a", "soname": "liba.so", "kind": "weird", "file": "f"}]}
    ));
    try std.testing.expectError(error.EmptyName, parse(a, "{\"schema\": 2, \"name\": \"\"}"));
}

test "natives are validated" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    try std.testing.expectError(error.BadSoname, parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [{"id": "a", "soname": "a.so", "file": "f"}]}
    ));
    // shared without a shared file
    try std.testing.expectError(error.MissingFile, parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [{"id": "a", "soname": "liba.so.1"}]}
    ));
    // static without an archive
    try std.testing.expectError(error.MissingFile, parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [{"id": "a", "soname": "liba.a", "kind": "static", "file": "f"}]}
    ));
    // both needs both files
    try std.testing.expectError(error.MissingFile, parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [{"id": "a", "soname": "liba.so.1", "kind": "both", "file": "f"}]}
    ));
}

test "a native library's exclusivity group is read, and is empty when the metadata names none" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const m = try parse(arenaFor(&t),
        \\{"schema": 2, "name": "o/xx", "native": [
        \\  {"id": "a", "soname": "liba.a", "kind": "static", "static_file": "../liba.a", "exclusive": "libcrypto"},
        \\  {"id": "b", "soname": "libb.a", "kind": "static", "static_file": "../libb.a"}]}
    );
    try std.testing.expectEqualStrings("libcrypto", m.native[0].exclusive);
    try std.testing.expectEqualStrings("", m.native[1].exclusive);
}

// Defect it catches: `link` dropped on reading the metadata of an installed package (`mopm build` of a consumer of a C++
// archive then adds no libc++); a name outside the allowed list reaching a linker command line from a published file.
test "a static native's link names are read in order, empty when the metadata names none, and refused when they are not allowed" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    const m = try parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [
        \\  {"id": "a", "soname": "liba.a", "kind": "static", "static_file": "../liba.a", "link": ["c++", "m"]},
        \\  {"id": "b", "soname": "libb.a", "kind": "static", "static_file": "../libb.a"}]}
    );
    try std.testing.expectEqual(@as(usize, 2), m.native[0].link.len);
    try std.testing.expectEqualStrings("c++", m.native[0].link[0]);
    try std.testing.expectEqualStrings("m", m.native[0].link[1]);
    try std.testing.expectEqual(@as(usize, 0), m.native[1].link.len);

    const head = "{\"schema\": 2, \"name\": \"o/xx\", \"native\": [{\"id\": \"a\", \"soname\": \"liba.a\", ";
    // outside the list, twice, on a shared library, on a library the package loads itself
    try std.testing.expectError(error.BadLink, parse(a, head ++ "\"kind\": \"static\", \"static_file\": \"f\", \"link\": [\"stdc++\"]}]}"));
    try std.testing.expectError(error.BadLink, parse(a, head ++ "\"kind\": \"static\", \"static_file\": \"f\", \"link\": [\"-Wl,-rpath,/x\"]}]}"));
    try std.testing.expectError(error.BadLink, parse(a, head ++ "\"kind\": \"static\", \"static_file\": \"f\", \"link\": [\"m\", \"m\"]}]}"));
    try std.testing.expectError(error.BadLink, parse(a, head ++ "\"file\": \"f\", \"link\": [\"m\"]}]}"));
    try std.testing.expectError(error.BadLink, parse(a, head ++ "\"kind\": \"static\", \"mode\": \"load\", \"static_file\": \"f\", \"link\": [\"m\"]}]}"));
    // not a list of strings
    try std.testing.expectError(error.InvalidMetadata, parse(a, head ++ "\"kind\": \"static\", \"static_file\": \"f\", \"link\": \"m\"}]}"));
}

// Defect it catches: a macOS consumer pinning or linking `libx.so` from a package whose osx-arm64 file holds `libx.dylib`;
// `macos` read where it cannot be meant (a static archive), or one that names no library.
test "a shared library's macOS name and file are read, used on macOS only, and refused where they do not fit" {
    var t = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer t.deinit();
    const a = arenaFor(&t);
    const m = try parse(a,
        \\{"schema": 2, "name": "o/xx", "native": [
        \\  {"id": "x", "soname": "libx.so", "file": "../libx.so", "mode": "load",
        \\   "macos": {"soname": "libx.dylib", "file": "../libx.dylib"}},
        \\  {"id": "s", "soname": "libs.a", "kind": "static", "static_file": "../libs.a"}]}
    );
    try std.testing.expectEqualStrings("libx.dylib", m.native[0].macos.?.soname);
    const linux = m.native[0].forOs(.linux);
    try std.testing.expectEqualStrings("libx.so", linux.soname);
    try std.testing.expectEqualStrings("../libx.so", linux.file);
    try std.testing.expect(linux.macos == null);
    const mac = m.native[0].forOs(.macos);
    try std.testing.expectEqualStrings("libx.dylib", mac.soname);
    try std.testing.expectEqualStrings("../libx.dylib", mac.file);
    try std.testing.expectEqual(Mode.load, mac.mode);
    try std.testing.expect(mac.macos == null);
    // No `macos`: the same on both.
    try std.testing.expectEqualStrings("libs.a", m.native[1].forOs(.macos).soname);
    try std.testing.expectEqualStrings("../libs.a", m.native[1].forOs(.macos).static_file);
    const whole = try forOs(a, m, .macos);
    try std.testing.expectEqualStrings("libx.dylib", whole.native[0].soname);
    try std.testing.expectEqualStrings("libs.a", whole.native[1].soname);
    try std.testing.expectEqualStrings("libx.so", m.native[0].soname);

    const head = "{\"schema\": 2, \"name\": \"o/xx\", \"native\": [{\"id\": \"x\", \"soname\": \"libx.so\", \"file\": \"../libx.so\", ";
    // on a static archive, on both kinds, a name that is no library, no file
    try std.testing.expectError(error.BadMacos, parse(a, head ++ "\"kind\": \"static\", \"static_file\": \"../libx.a\", \"macos\": {\"soname\": \"libx.dylib\", \"file\": \"../libx.dylib\"}}]}"));
    try std.testing.expectError(error.BadMacos, parse(a, head ++ "\"kind\": \"both\", \"static_file\": \"../libx.a\", \"macos\": {\"soname\": \"libx.dylib\", \"file\": \"../libx.dylib\"}}]}"));
    try std.testing.expectError(error.BadMacos, parse(a, head ++ "\"macos\": {\"soname\": \"x.dylib\", \"file\": \"../x.dylib\"}}]}"));
    try std.testing.expectError(error.BadMacos, parse(a, head ++ "\"macos\": {\"soname\": \"libx.dylib\", \"file\": \"\"}}]}"));
    // not an object with both strings
    try std.testing.expectError(error.InvalidMetadata, parse(a, head ++ "\"macos\": \"libx.dylib\"}]}"));
    try std.testing.expectError(error.InvalidMetadata, parse(a, head ++ "\"macos\": {\"soname\": \"libx.dylib\"}}]}"));
    // null is no `macos`
    const n = try parse(a, head ++ "\"macos\": null}]}");
    try std.testing.expect(n.native[0].macos == null);
}

test "the OS of a subdir: osx-* is macOS, the others Linux" {
    try std.testing.expectEqual(Os.macos, Os.ofSubdir("osx-arm64"));
    try std.testing.expectEqual(Os.linux, Os.ofSubdir("linux-64"));
    try std.testing.expectEqual(Os.linux, Os.ofSubdir("linux-aarch64"));
    try std.testing.expectEqual(if (@import("builtin").os.tag == .macos) Os.macos else Os.linux, Os.host());
}
