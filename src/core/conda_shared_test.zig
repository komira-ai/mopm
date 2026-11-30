//! Tests of a shared native library in a package `mopm pack` writes (`[native.<id>] kind = "shared"`): the file of each
//! subdir (`lib/lib<stem>.so` on Linux, `lib/lib<stem>.dylib` on macOS), the one metadata that names both, the digests,
//! how the package installs, and what is refused. mopm_core.zig runs them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const conda = @import("conda.zig");
const unpack = @import("conda_unpack.zig");
const env_mod = @import("conda_env.zig");
const fx = @import("conda_fixture.zig");
const metadata = @import("metadata.zig");

fn testArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

/// The first bytes of an ELF64 little-endian file of type `e_type` (3: a shared object) for `machine` (62: x86_64, 183:
/// aarch64), then `tail`: what the packer reads of a shared library built for Linux.
fn elf(a: Allocator, machine: u16, e_type: u16, tail: []const u8) ![]const u8 {
    var h = [_]u8{0} ** 64;
    @memcpy(h[0..4], "\x7fELF");
    h[4] = 2; // ELFCLASS64
    h[5] = 1; // ELFDATA2LSB
    h[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, h[16..18], e_type, .little);
    std.mem.writeInt(u16, h[18..20], machine, .little);
    return std.mem.concat(a, u8, &.{ &h, tail });
}

/// The first bytes of a 64-bit Mach-O file (`magic`, `cputype` 0x0100000c is arm64, `filetype` 6 is a dynamic library),
/// then `tail`.
fn macho(a: Allocator, magic: u32, cputype: u32, filetype: u32, tail: []const u8) ![]const u8 {
    var h = [_]u8{0} ** 32;
    std.mem.writeInt(u32, h[0..4], magic, .little);
    std.mem.writeInt(u32, h[4..8], cputype, .little);
    std.mem.writeInt(u32, h[12..16], filetype, .little);
    return std.mem.concat(a, u8, &.{ &h, tail });
}

/// `bytes` with the byte at `at` set to `v` (an ELF32 file at 4, a big-endian one at 5).
fn withByte(a: Allocator, bytes: []const u8, at: usize, v: u8) ![]const u8 {
    const out = try a.dupe(u8, bytes);
    out[at] = v;
    return out;
}

const so_x86 = 62;
const so_arm = 183;
const mh_magic = 0xfeedfacf;
const arm64 = 0x0100000c;
const mh_dylib = 6;

fn answerInput(subdir: []const u8, natives: []const conda.Native) conda.Input {
    return .{ .name = "example/answer", .version = "1.0.0", .compiler = "1.0.0", .subdir = subdir, .mojoc = "MOJOC", .natives = natives };
}

const answer_meta = "{\"deps\":[],\"name\":\"example/answer\",\"native\":[{\"exclusive\":\"libanswer\",\"file\":\"../libanswer.so\",\"id\":\"answer\",\"kind\":\"shared\"," ++
    "\"macos\":{\"file\":\"../libanswer.dylib\",\"soname\":\"libanswer.dylib\"},\"mode\":\"load\",\"needs\":[\"liba.so\",\"libz.so\"],\"soname\":\"libanswer.so\"}],\"schema\":2,\"version\":\"1.0.0\"}";

// Behaviour: a shared library is packed for each subdir under that subdir's name, from that subdir's bytes; the metadata
// names the Linux and the macOS file whatever subdir is packed, so it is the same bytes in every file (one manifest_sha256
// per version), and what differs (the library, its digest) is in the file, about.json and what `mopm pack` prints.
test "pack: a shared library goes to lib/lib<stem>.so or .dylib per subdir, under one metadata that names both" {
    var st = testArena();
    defer st.deinit();
    const a = st.allocator();
    const linux_lib = try elf(a, so_x86, 3, "linux-x86_64-code");
    const arm_lib = try elf(a, so_arm, 3, "linux-aarch64-code");
    const mac_lib = try macho(a, mh_magic, arm64, mh_dylib, "macos-arm64-code");
    const Sub = struct { subdir: []const u8, name: []const u8, lib: []const u8 };
    const subs = [_]Sub{
        .{ .subdir = "linux-64", .name = "libanswer.so", .lib = linux_lib },
        .{ .subdir = "linux-aarch64", .name = "libanswer.so", .lib = arm_lib },
        .{ .subdir = "osx-arm64", .name = "libanswer.dylib", .lib = mac_lib },
    };
    const window = try std.testing.allocator.alloc(u8, unpack.window_size);
    defer std.testing.allocator.free(window);
    var manifest_sha: ?[64]u8 = null;
    for (subs) |sub| {
        // `needs` in another order than the metadata writes them: the metadata sorts them.
        const n = [_]conda.Native{.{ .id = "answer", .soname = sub.name, .kind = .shared, .mode = .load, .needs = &.{ "libz.so", "liba.so" }, .exclusive = "libanswer", .archive = sub.lib }};
        const p = try conda.pack(a, answerInput(sub.subdir, &n));
        var diag = unpack.Diag{};
        const got = try unpack.readFiles(a, p.bytes, window, &.{ "lib/libanswer.so", "lib/libanswer.dylib", "lib/mojo/answer.mopm.json" }, &diag);
        const here: usize = if (std.mem.endsWith(u8, sub.name, ".so")) 0 else 1;
        try std.testing.expectEqualStrings(sub.lib, got[here].?);
        try std.testing.expect(got[1 - here] == null);
        try std.testing.expectEqualStrings(answer_meta, got[2].?);
        if (manifest_sha) |m| try std.testing.expectEqualSlices(u8, &m, &p.manifest_sha256);
        manifest_sha = p.manifest_sha256;
        // What `mopm pack` prints: the library of this subdir, its name, sha256 and size.
        try std.testing.expectEqual(@as(usize, 1), p.natives.len);
        try std.testing.expectEqualStrings(sub.name, p.natives[0].soname);
        try std.testing.expectEqualStrings(try fx.sha256Hex(a, sub.lib), &p.natives[0].sha256);
        try std.testing.expectEqual(@as(u64, sub.lib.len), p.natives[0].size);
        // about.json carries the same facts, for this subdir only.
        const about = try conda.aboutJson(a, &n);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{{\"mopm_native\":[{{\"id\":\"answer\",\"sha256\":\"{s}\",\"size\":{d},\"soname\":\"{s}\"}}]}}", .{ try fx.sha256Hex(a, sub.lib), sub.lib.len, sub.name }), about);
        // Twice, the same bytes.
        try std.testing.expectEqualSlices(u8, p.bytes, (try conda.pack(a, answerInput(sub.subdir, &n))).bytes);
    }

    // The reader takes each OS's file from it.
    const m = try metadata.parse(a, answer_meta);
    try std.testing.expectEqual(metadata.Kind.shared, m.native[0].kind);
    try std.testing.expectEqual(metadata.Mode.load, m.native[0].mode);
    try std.testing.expectEqualStrings("../libanswer.so", m.native[0].forOs(.linux).file);
    try std.testing.expectEqualStrings("libanswer.dylib", m.native[0].forOs(.macos).soname);
    try std.testing.expectEqualStrings("../libanswer.dylib", m.native[0].forOs(.macos).file);
}

// Behaviour: a shared library to link is written with mode "link", with no group when none is given, and next to a static
// archive of the same package each keeps its own form.
test "pack: a shared library to link, beside a static archive, each written in its own form" {
    var st = testArena();
    defer st.deinit();
    const a = st.allocator();
    const n = [_]conda.Native{
        .{ .id = "zz_static", .soname = "libzz_static.a", .archive = conda.ar_magic ++ "members" },
        .{ .id = "answer", .soname = "libanswer.dylib", .kind = .shared, .archive = try macho(a, mh_magic, arm64, mh_dylib, "") },
    };
    try std.testing.expectEqualStrings(
        "{\"deps\":[],\"name\":\"example/answer\",\"native\":[{\"file\":\"../libanswer.so\",\"id\":\"answer\",\"kind\":\"shared\",\"macos\":{\"file\":\"../libanswer.dylib\",\"soname\":\"libanswer.dylib\"}," ++
            "\"mode\":\"link\",\"needs\":[],\"soname\":\"libanswer.so\"},{\"id\":\"zz_static\",\"kind\":\"static\",\"mode\":\"link\",\"needs\":[],\"soname\":\"libzz_static.a\",\"static_file\":\"../libzz_static.a\"}],\"schema\":2,\"version\":\"1.0.0\"}",
        try conda.mopmJson(a, answerInput("osx-arm64", &n)),
    );
    const p = try conda.pack(a, answerInput("osx-arm64", &n));
    const window = try std.testing.allocator.alloc(u8, unpack.window_size);
    defer std.testing.allocator.free(window);
    var diag = unpack.Diag{};
    const got = try unpack.readFiles(a, p.bytes, window, &.{ "lib/libanswer.dylib", "lib/libzz_static.a" }, &diag);
    try std.testing.expect(got[0] != null and got[1] != null);
}

// Behaviour: a package with a shared library installs it at lib/<name of the subdir's file>, byte for byte, beside the
// metadata that names it; the reader of the installed metadata finds the file that is there.
test "install: the shared library of the package's subdir lands in lib/, the bytes packed" {
    var st = testArena();
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("pkgs");
    try tmp.dir.makeDir("m");
    var cache = try tmp.dir.openDir("pkgs", .{});
    defer cache.close();
    var parent = try tmp.dir.openDir("m", .{});
    defer parent.close();

    const lib = try macho(a, mh_magic, arm64, mh_dylib, "the code");
    const n = [_]conda.Native{.{ .id = "answer", .soname = "libanswer.dylib", .kind = .shared, .mode = .load, .archive = lib }};
    const p = try conda.pack(a, answerInput("osx-arm64", &n));
    try cache.writeFile(p.file_name, p.bytes);
    const pin = env_mod.Pkg{
        .name = "mojo-example.answer",
        .version = "1.0.0",
        .dir = cache,
        .file_name = p.file_name,
        .sha256 = &p.sha256,
        .size = p.bytes.len,
        .url = "http://127.0.0.1:1/osx-arm64/mojo-example.answer-1.0.0-mojo1.0.0_0.conda",
    };
    var diag = env_mod.Diag{};
    _ = try env_mod.recover(a, parent, "env");
    const cand = try env_mod.stage(a, parent, "env", "/opt/mopm/env", &.{pin}, "stamp", &diag);
    _ = try env_mod.commit(a, parent, "env", cand, &diag);

    var env = try parent.openDir("env", .{});
    defer env.close();
    try std.testing.expectEqualStrings(lib, try env.readFileAlloc(a, "lib/libanswer.dylib", 1 << 20));
    try std.testing.expectError(error.FileNotFound, env.access("lib/libanswer.so", .{}));
    const meta = try metadata.parse(a, try env.readFileAlloc(a, "lib/mojo/answer.mopm.json", 1 << 20));
    const mac = meta.native[0].forOs(.macos);
    try std.testing.expectEqualStrings("../libanswer.dylib", mac.file);
    try env.access(try std.fs.path.join(a, &.{ "lib/mojo", mac.file }), .{});
}

// Behaviour: what is not a shared library of the subdir it is packed for never leaves the packer: a name of another
// platform or with a version, bytes of another machine or another kind of file, a fat Mach-O, a library for noarch,
// `link` on a shared library, and kind both. Each is refused by name, and `pack` refuses it too.
test "pack refuses a shared library of another platform, name or form, and says which" {
    var st = testArena();
    defer st.deinit();
    const a = st.allocator();
    const linux_lib = try elf(a, so_x86, 3, "");
    const mac_lib = try macho(a, mh_magic, arm64, mh_dylib, "");
    const Case = struct { subdir: []const u8, n: conda.Native, want: []const u8 };
    const cases = [_]Case{
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = linux_lib }, .want = "native 's': 'libs.dylib' is not a shared library name for linux-64; it must be lib<name>.so with no other dot" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = mac_lib }, .want = "native 's': 'libs.so' is not a shared library name for osx-arm64; it must be lib<name>.dylib with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so.1", .kind = .shared, .archive = linux_lib }, .want = "it must be lib<name>.so with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.1.so", .kind = .shared, .archive = linux_lib }, .want = "it must be lib<name>.so with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "lib.so", .kind = .shared, .archive = linux_lib }, .want = "it must be lib<name>.so with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "s.so", .kind = .shared, .archive = linux_lib }, .want = "it must be lib<name>.so with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.a", .kind = .shared, .archive = linux_lib }, .want = "it must be lib<name>.so with no other dot" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = try elf(a, so_arm, 3, "") }, .want = "native 's': libs.so is not a shared library for linux-64 (it is not an ELF shared object for x86_64)" },
        .{ .subdir = "linux-aarch64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = linux_lib }, .want = "native 's': libs.so is not a shared library for linux-aarch64 (it is not an ELF shared object for aarch64)" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = try elf(a, so_x86, 2, "") }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = (try elf(a, so_x86, 3, ""))[0..63] }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = mac_lib }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = try withByte(a, linux_lib, 4, 1) }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = try withByte(a, linux_lib, 5, 2) }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = conda.ar_magic ++ "members" }, .want = "is not a shared library for linux-64" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = linux_lib }, .want = "native 's': libs.dylib is not a shared library for osx-arm64 (it is not a 64-bit Mach-O dynamic library for arm64)" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = try macho(a, mh_magic, 0x01000007, mh_dylib, "") }, .want = "is not a shared library for osx-arm64" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = try macho(a, mh_magic, arm64, 2, "") }, .want = "is not a shared library for osx-arm64" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = try macho(a, 0xbebafeca, arm64, mh_dylib, "") }, .want = "is not a shared library for osx-arm64" },
        .{ .subdir = "osx-arm64", .n = .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = mac_lib[0..31] }, .want = "is not a shared library for osx-arm64" },
        .{ .subdir = "noarch", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = linux_lib }, .want = "native 's': a shared library is built for one platform; it cannot be packed for noarch" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .link = &.{"m"}, .archive = linux_lib }, .want = "native 's': link is for a static archive; a shared library names what it needs itself" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .needs = &.{"libs.so"}, .archive = linux_lib }, .want = "native 's' needs itself" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .shared, .needs = &.{"zlib"}, .archive = linux_lib }, .want = "'zlib' is not a library name" },
        .{ .subdir = "linux-64", .n = .{ .id = "s", .soname = "libs.so", .kind = .both, .archive = linux_lib }, .want = "native 's': kind = \"both\" is not packed; pack a static archive or a shared library" },
    };
    for (cases) |c| {
        const why = (try conda.nativeProblem(a, c.n, c.subdir)) orelse {
            std.debug.print("accepted for {s}, want: {s}\n", .{ c.subdir, c.want });
            return error.TestUnexpectedResult;
        };
        std.testing.expect(std.mem.indexOf(u8, why, c.want) != null) catch |e| {
            std.debug.print("said '{s}', want '{s}'\n", .{ why, c.want });
            return e;
        };
        try std.testing.expectError(error.BadNative, conda.pack(a, answerInput(c.subdir, &.{c.n})));
    }
    // The controls: the same libraries, each for its own subdir.
    try std.testing.expect((try conda.nativeProblem(a, .{ .id = "s", .soname = "libs.so", .kind = .shared, .archive = linux_lib }, "linux-64")) == null);
    try std.testing.expect((try conda.nativeProblem(a, .{ .id = "s", .soname = "libs.so", .kind = .shared, .mode = .load, .archive = try elf(a, so_arm, 3, "") }, "linux-aarch64")) == null);
    try std.testing.expect((try conda.nativeProblem(a, .{ .id = "s", .soname = "libs.dylib", .kind = .shared, .archive = mac_lib }, "osx-arm64")) == null);
}

test "sharedNames: one stem, the name on each OS; anything but lib<stem>.so or .dylib has none" {
    var st = testArena();
    defer st.deinit();
    const a = st.allocator();
    for ([_][]const u8{ "libkomira.so", "libkomira.dylib" }) |name| {
        const n = (try conda.sharedNames(a, name)).?;
        try std.testing.expectEqualStrings("libkomira.so", n.linux);
        try std.testing.expectEqualStrings("libkomira.dylib", n.macos);
        try std.testing.expectEqualStrings("libkomira.so", n.forSubdir("linux-64"));
        try std.testing.expectEqualStrings("libkomira.so", n.forSubdir("linux-aarch64"));
        try std.testing.expectEqualStrings("libkomira.dylib", n.forSubdir("osx-arm64"));
    }
    for ([_][]const u8{ "komira.so", "lib.so", "lib.dylib", "libkomira.so.1", "libkomira.1.dylib", "libkomira.a", "libko/mira.so", "libkomira" }) |name| {
        try std.testing.expect((try conda.sharedNames(a, name)) == null);
    }
}
