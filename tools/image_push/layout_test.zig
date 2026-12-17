//! layout.zig against archives written here: a good archive of each architecture, each way an archive can be wrong, the
//! image index of the two, and the layout written for skopeo.

const std = @import("std");
const layout = @import("layout.zig");
const Allocator = std.mem.Allocator;

pub const File = struct { name: []const u8, data: []const u8 = "", dir: bool = false };

/// A ustar archive of `files`.
pub fn tarOf(a: Allocator, files: []const File) ![]const u8 {
    var out = std.ArrayList(u8).init(a);
    for (files) |f| {
        var h = [_]u8{0} ** 512;
        @memcpy(h[0..f.name.len], f.name);
        _ = try std.fmt.bufPrint(h[100..108], "{o:0>7}\x00", .{@as(u32, if (f.dir) 0o755 else 0o644)});
        _ = try std.fmt.bufPrint(h[108..116], "0000000\x00", .{});
        _ = try std.fmt.bufPrint(h[116..124], "0000000\x00", .{});
        _ = try std.fmt.bufPrint(h[124..136], "{o:0>11}\x00", .{f.data.len});
        _ = try std.fmt.bufPrint(h[136..148], "00000000000\x00", .{});
        @memset(h[148..156], ' ');
        h[156] = if (f.dir) '5' else '0';
        @memcpy(h[257..265], "ustar\x0000");
        var sum: u32 = 0;
        for (h) |b| sum += b;
        _ = try std.fmt.bufPrint(h[148..156], "{o:0>6}\x00 ", .{sum});
        try out.appendSlice(&h);
        try out.appendSlice(f.data);
        try out.appendNTimes(0, (512 - f.data.len % 512) % 512);
    }
    try out.appendNTimes(0, 1024);
    return out.items;
}

fn blobName(a: Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "blobs/sha256/{s}", .{try layout.sha256Hex(a, data)});
}

fn digest(a: Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "sha256:{s}", .{try layout.sha256Hex(a, data)});
}

/// The blobs of one image: its config (for `arch`), one layer, and the manifest naming them.
pub const Parts = struct {
    config: []const u8,
    layer: []const u8,
    manifest: []const u8,
    index: []const u8,

    pub fn of(a: Allocator, arch: []const u8, variant: ?[]const u8) !Parts {
        const config = if (variant) |v|
            try std.fmt.allocPrint(a, "{{\"architecture\":\"{s}\",\"os\":\"linux\",\"variant\":\"{s}\"}}", .{ arch, v })
        else
            try std.fmt.allocPrint(a, "{{\"architecture\":\"{s}\",\"os\":\"linux\"}}", .{arch});
        const layer = try std.fmt.allocPrint(a, "the layer of {s}", .{arch});
        const manifest = try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"" ++ layout.manifest_type ++ "\",\"config\":{{\"mediaType\":\"application/vnd.oci.image.config.v1+json\",\"digest\":\"{s}\",\"size\":{d}}},\"layers\":[{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"{s}\",\"size\":{d}}}]}}", .{ try digest(a, config), config.len, try digest(a, layer), layer.len });
        return .{ .config = config, .layer = layer, .manifest = manifest, .index = try indexFor(a, layout.manifest_type, try digest(a, manifest), manifest.len) };
    }

    pub fn files(p: Parts, a: Allocator) ![]const File {
        return a.dupe(File, &.{
            .{ .name = "blobs/", .dir = true },
            .{ .name = "blobs/sha256/", .dir = true },
            .{ .name = try blobName(a, p.config), .data = p.config },
            .{ .name = try blobName(a, p.layer), .data = p.layer },
            .{ .name = try blobName(a, p.manifest), .data = p.manifest },
            .{ .name = "index.json", .data = p.index },
            .{ .name = "manifest.json", .data = "[]" },
            .{ .name = "oci-layout", .data = "{\"imageLayoutVersion\":\"1.0.0\"}" },
        });
    }
};

fn indexFor(a: Allocator, media_type: []const u8, d: []const u8, size: usize) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"manifests\":[{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d},\"annotations\":{{\"io.containerd.image.name\":\"mopm-image:1.2.3-amd64\"}}}}]}}", .{ media_type, d, size });
}

fn read(a: Allocator, blobs: std.fs.Dir, files: []const File) !layout.Result(layout.Image) {
    var fbs = std.io.fixedBufferStream(try tarOf(a, files));
    return layout.readArchive(a, fbs.reader(), blobs);
}

const Scratch = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    blobs: std.fs.Dir,

    fn init() !Scratch {
        var tmp = std.testing.tmpDir(.{});
        try tmp.dir.makePath("blobs/sha256");
        return .{ .tmp = tmp, .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .blobs = try tmp.dir.openDir("blobs/sha256", .{}) };
    }

    fn deinit(s: *Scratch) void {
        s.blobs.close();
        s.tmp.cleanup();
        s.arena.deinit();
    }
};

test "a good archive: every blob copied into the layout under its digest, and the platform its config names" {
    var s = try Scratch.init();
    defer s.deinit();
    const a = s.arena.allocator();
    const p = try Parts.of(a, "arm64", "v8");
    const im = (try read(a, s.blobs, try p.files(a))).ok;
    try std.testing.expectEqualStrings(try digest(a, p.manifest), im.manifest.digest);
    try std.testing.expectEqual(@as(u64, p.manifest.len), im.manifest.size);
    try std.testing.expectEqualStrings(layout.manifest_type, im.manifest.media_type);
    try std.testing.expectEqualStrings("linux", im.os);
    try std.testing.expectEqualStrings("arm64", im.architecture);
    try std.testing.expectEqualStrings("v8", im.variant.?);
    for ([_][]const u8{ p.config, p.layer, p.manifest }) |b| {
        try std.testing.expectEqualStrings(b, try s.blobs.readFileAlloc(a, try layout.sha256Hex(a, b), 1 << 20));
    }
}

/// The archive `files` is refused with exactly `want`.
fn expectRefused(files: []const File, want: []const u8) !void {
    var s = try Scratch.init();
    defer s.deinit();
    const a = s.arena.allocator();
    try std.testing.expectEqualStrings(want, (try read(a, s.blobs, files)).bad);
}

/// The good archive of amd64 with entry `i` replaced by `with` (or dropped, when null).
fn edited(a: Allocator, i: usize, with: ?File) ![]const File {
    const p = try Parts.of(a, "amd64", null);
    var files = std.ArrayList(File).init(a);
    try files.appendSlice(try p.files(a));
    if (with) |w| files.items[i] = w else _ = files.orderedRemove(i);
    return files.items;
}

test "an archive is refused: a blob whose bytes are not its name, a name that is not a sha256, no index.json, an index that is not JSON or names other than one manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try Parts.of(a, "amd64", null);
    const config_hex = try layout.sha256Hex(a, p.config);
    try expectRefused(try edited(a, 2, .{ .name = try blobName(a, p.config), .data = "changed" }), try std.fmt.allocPrint(a, "blobs/sha256/{s}: its bytes hash to {s}", .{ config_hex, try layout.sha256Hex(a, "changed") }));
    try expectRefused(try edited(a, 2, .{ .name = "blobs/sha256/../../etc", .data = "x" }), "blobs/sha256/../../etc: not a sha256 blob name");
    try expectRefused(try edited(a, 5, null), "no index.json");
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = "{" }), "index.json is not JSON");
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = "{\"manifests\":[]}" }), "index.json does not name exactly one manifest");
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = "[]" }), "index.json does not name exactly one manifest");
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = "{\"manifests\":[{\"digest\":\"md5:00\",\"size\":1}]}" }), "index.json: the manifest's descriptor has no sha256 digest and size");
    const no_size = try std.fmt.allocPrint(a, "{{\"manifests\":[{{\"digest\":\"{s}\"}}]}}", .{try digest(a, p.manifest)});
    const negative = try std.fmt.allocPrint(a, "{{\"manifests\":[{{\"digest\":\"{s}\",\"size\":-1}}]}}", .{try digest(a, p.manifest)});
    for ([_][]const u8{ "{\"manifests\":[{\"digest\":\"sha256:00\",\"size\":1}]}", "{\"manifests\":[{\"size\":1}]}", "{\"manifests\":[7]}", no_size, negative }) |bad| {
        try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = bad }), "index.json: the manifest's descriptor has no sha256 digest and size");
    }
}

test "an archive is refused: a docker manifest, a manifest it lacks or of another size, not JSON, no config, no layers, a layer or a config it lacks, a config not JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try Parts.of(a, "amd64", null);
    const md = try digest(a, p.manifest);
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = try indexFor(a, "application/vnd.docker.distribution.manifest.v2+json", md, p.manifest.len) }), "index.json: the manifest is application/vnd.docker.distribution.manifest.v2+json, not application/vnd.oci.image.manifest.v1+json (build with oci-mediatypes=true)");
    try expectRefused(try edited(a, 4, null), try std.fmt.allocPrint(a, "the manifest {s} is not in the archive", .{md}));
    try expectRefused(try edited(a, 5, .{ .name = "index.json", .data = try indexFor(a, layout.manifest_type, md, 3) }), try std.fmt.allocPrint(a, "the manifest {s} is {d} bytes, its descriptor says 3", .{ md, p.manifest.len }));

    // A manifest of the given text, named by index.json.
    const Case = struct { manifest: []const u8, want: []const u8 };
    const layer_d = try std.fmt.allocPrint(a, "{{\"digest\":\"{s}\",\"size\":{d}}}", .{ try digest(a, p.layer), p.layer.len });
    const config_d = try std.fmt.allocPrint(a, "{{\"digest\":\"{s}\",\"size\":{d}}}", .{ try digest(a, p.config), p.config.len });
    const missing = try std.fmt.allocPrint(a, "{{\"digest\":\"{s}\",\"size\":4}}", .{try digest(a, "gone")});
    const cases = [_]Case{
        .{ .manifest = "not json", .want = "the manifest is not JSON" },
        .{ .manifest = "[]", .want = "the manifest names no config" },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"layers\":[{s}]}}", .{layer_d}), .want = "the manifest names no config" },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"config\":{s}}}", .{config_d}), .want = "the manifest has no layers" },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"config\":{s},\"layers\":[7]}}", .{config_d}), .want = "the manifest names a layer with no sha256 digest and size" },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"config\":{s},\"layers\":[{s}]}}", .{ config_d, missing }), .want = try std.fmt.allocPrint(a, "the layer {s} is not in the archive", .{try digest(a, "gone")}) },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"config\":{s},\"layers\":[{s}]}}", .{ missing, layer_d }), .want = try std.fmt.allocPrint(a, "the config {s} is not in the archive", .{try digest(a, "gone")}) },
        .{ .manifest = try std.fmt.allocPrint(a, "{{\"config\":{s},\"layers\":[{s}]}}", .{ layer_d, layer_d }), .want = "the config is not JSON" },
    };
    for (cases) |cs| {
        var files = std.ArrayList(File).init(a);
        try files.appendSlice(try edited(a, 4, .{ .name = try blobName(a, cs.manifest), .data = cs.manifest }));
        files.items[5] = .{ .name = "index.json", .data = try indexFor(a, layout.manifest_type, try digest(a, cs.manifest), cs.manifest.len) };
        try expectRefused(files.items, cs.want);
    }
}

fn image(arch: []const u8, os: []const u8, variant: ?[]const u8, d: []const u8) layout.Image {
    return .{ .manifest = .{ .media_type = layout.manifest_type, .digest = d, .size = 10 }, .os = os, .architecture = arch, .variant = variant };
}

test "imageIndex: amd64 first whatever the order given, the variant kept; other platforms, a second amd64 or a missing arm64 refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const amd = image("amd64", "linux", null, "sha256:aa");
    const arm = image("arm64", "linux", "v8", "sha256:bb");
    const want = "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[" ++
        "{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"sha256:aa\",\"size\":10,\"platform\":{\"architecture\":\"amd64\",\"os\":\"linux\"}}," ++
        "{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"sha256:bb\",\"size\":10,\"platform\":{\"architecture\":\"arm64\",\"os\":\"linux\",\"variant\":\"v8\"}}]}";
    try std.testing.expectEqualStrings(want, (try layout.imageIndex(a, &.{ arm, amd })).ok);
    try std.testing.expectEqualStrings(want, (try layout.imageIndex(a, &.{ amd, arm })).ok);
    try std.testing.expectEqualStrings("an image for windows/amd64: only linux/amd64 and linux/arm64 are released", (try layout.imageIndex(a, &.{ amd, image("amd64", "windows", null, "sha256:cc") })).bad);
    try std.testing.expectEqualStrings("an image for linux/riscv64: only linux/amd64 and linux/arm64 are released", (try layout.imageIndex(a, &.{image("riscv64", "linux", null, "sha256:cc")})).bad);
    try std.testing.expectEqualStrings("two images for linux/amd64", (try layout.imageIndex(a, &.{ amd, arm, amd })).bad);
    try std.testing.expectEqualStrings("the images are not exactly one linux/amd64 and one linux/arm64", (try layout.imageIndex(a, &.{amd})).bad);
}

test "writeLayout: the index blob under its digest, index.json naming it under the version, and oci-layout" {
    var s = try Scratch.init();
    defer s.deinit();
    const a = s.arena.allocator();
    const index = "{\"schemaVersion\":2}";
    const d = try layout.writeLayout(a, s.tmp.dir, index, "1.2.3");
    const hex = try layout.sha256Hex(a, index);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "sha256:{s}", .{hex}), d);
    try std.testing.expectEqualStrings(index, try s.blobs.readFileAlloc(a, hex, 1 << 10));
    try std.testing.expectEqualStrings("{\"imageLayoutVersion\":\"1.0.0\"}", try s.tmp.dir.readFileAlloc(a, "oci-layout", 1 << 10));
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[{{\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"digest\":\"sha256:{s}\",\"size\":{d},\"annotations\":{{\"org.opencontainers.image.ref.name\":\"1.2.3\"}}}}]}}", .{ hex, index.len }),
        try s.tmp.dir.readFileAlloc(a, "index.json", 1 << 10),
    );
}
