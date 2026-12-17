//! The OCI layout image-push copies to the registry, made of the two image archives release-image.yml wrote (one per
//! architecture) and an image index that names both.
//!
//! An archive is the tar BuildKit's docker exporter writes with OCI media types: `index.json` naming one image manifest,
//! `blobs/sha256/<hex>` (the manifest, its config and its layers), and `oci-layout` and `manifest.json`, which are not read.
//! `readArchive` copies each blob into the layout's `blobs/sha256/` as it reads it and refuses a blob whose bytes are not its
//! name's sha256, an index.json that names other than one image manifest, and a manifest whose config or a layer the archive
//! does not hold. The platform is the config's `os`, `architecture` and `variant`.
//!
//! `imageIndex` is the image index of exactly one linux/amd64 and one linux/arm64 image, amd64 first; `writeLayout` adds it to
//! the blobs and writes `index.json` naming it under the release's version (`org.opencontainers.image.ref.name`), which
//! `skopeo copy --all oci:<dir>:<version>` reads. The same archives make the same bytes, so the index's digest is a function
//! of the images alone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const manifest_type = "application/vnd.oci.image.manifest.v1+json";
pub const index_type = "application/vnd.oci.image.index.v1+json";
pub const ref_annotation = "org.opencontainers.image.ref.name";

/// A blob: its media type, `sha256:<hex>` and size.
pub const Descriptor = struct { media_type: []const u8, digest: []const u8, size: u64 };

/// One architecture's image, as its archive holds it.
pub const Image = struct {
    manifest: Descriptor,
    os: []const u8,
    architecture: []const u8,
    variant: ?[]const u8,
};

/// A value, or why there is none.
pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, bad: []const u8 };
}

pub fn sha256Hex(a: Allocator, bytes: []const u8) ![]const u8 {
    var d: [32]u8 = undefined;
    Sha256.hash(bytes, &d, .{});
    return std.fmt.allocPrint(a, "{s}", .{std.fmt.fmtSliceHexLower(&d)});
}

fn isHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |ch| if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    return true;
}

/// A string field of a JSON object, or null.
fn field(v: ?std.json.Value, name: []const u8) ?[]const u8 {
    const obj = v orelse return null;
    if (obj != .object) return null;
    const x = obj.object.get(name) orelse return null;
    return if (x == .string) x.string else null;
}

/// A descriptor of JSON `v`: a sha256 digest and a size.
fn descriptor(v: ?std.json.Value) ?Descriptor {
    const obj = v orelse return null;
    const digest = field(obj, "digest") orelse return null;
    if (!std.mem.startsWith(u8, digest, "sha256:") or !isHex64(digest["sha256:".len..])) return null;
    const size = obj.object.get("size") orelse return null;
    if (size != .integer or size.integer < 0) return null;
    return .{ .media_type = field(obj, "mediaType") orelse "", .digest = digest, .size = @intCast(size.integer) };
}

/// Whether the archive held the blob of `d` (`held`, its blobs' hex digests).
fn isHeld(held: []const []const u8, d: Descriptor) bool {
    for (held) |h| {
        if (std.mem.eql(u8, h, d.digest["sha256:".len..])) return true;
    }
    return false;
}

/// The bytes of the JSON blob of `d` in `blobs` (a manifest or a config), when the archive held it.
fn heldBlob(a: Allocator, blobs: std.fs.Dir, held: []const []const u8, d: Descriptor) !?[]const u8 {
    if (!isHeld(held, d)) return null;
    return try blobs.readFileAlloc(a, d.digest["sha256:".len..], 1 << 24);
}

/// Reads the archive `tar` (a reader of its bytes): each blob into `blobs` (the layout's blobs/sha256), checked against
/// its name, and the image its index.json names.
pub fn readArchive(a: Allocator, tar: anytype, blobs: std.fs.Dir) !Result(Image) {
    var name_buf: [std.fs.MAX_PATH_BYTES]u8 = undefined;
    var link_buf: [std.fs.MAX_PATH_BYTES]u8 = undefined;
    var it = std.tar.iterator(tar, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    var index: ?[]const u8 = null;
    var held = std.ArrayList([]const u8).init(a);
    while (try it.next()) |f| {
        if (f.kind != .file) continue;
        if (std.mem.eql(u8, f.name, "index.json")) {
            var bytes = std.ArrayList(u8).init(a);
            try f.writeAll(bytes.writer());
            index = bytes.items;
            continue;
        }
        if (!std.mem.startsWith(u8, f.name, "blobs/sha256/")) continue;
        const hex = try a.dupe(u8, f.name["blobs/sha256/".len..]);
        if (!isHex64(hex)) return .{ .bad = try std.fmt.allocPrint(a, "{s}: not a sha256 blob name", .{f.name}) };
        var out = try blobs.createFile(hex, .{});
        defer out.close();
        var hasher = Sha256.init(.{});
        var buf: [1 << 16]u8 = undefined;
        while (true) {
            const n = try f.read(&buf);
            if (n == 0) break;
            hasher.update(buf[0..n]);
            try out.writeAll(buf[0..n]);
        }
        var d: [32]u8 = undefined;
        hasher.final(&d);
        const got = try std.fmt.allocPrint(a, "{s}", .{std.fmt.fmtSliceHexLower(&d)});
        if (!std.mem.eql(u8, got, hex)) return .{ .bad = try std.fmt.allocPrint(a, "blobs/sha256/{s}: its bytes hash to {s}", .{ hex, got }) };
        try held.append(hex);
    }
    const index_bytes = index orelse return .{ .bad = "no index.json" };
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, index_bytes, .{}) catch return .{ .bad = "index.json is not JSON" };
    const list = if (doc == .object) doc.object.get("manifests") else null;
    if (list == null or list.? != .array or list.?.array.items.len != 1) return .{ .bad = "index.json does not name exactly one manifest" };
    const m = descriptor(list.?.array.items[0]) orelse return .{ .bad = "index.json: the manifest's descriptor has no sha256 digest and size" };
    if (!std.mem.eql(u8, m.media_type, manifest_type)) return .{ .bad = try std.fmt.allocPrint(a, "index.json: the manifest is {s}, not {s} (build with oci-mediatypes=true)", .{ m.media_type, manifest_type }) };
    const manifest_bytes = (try heldBlob(a, blobs, held.items, m)) orelse return .{ .bad = try std.fmt.allocPrint(a, "the manifest {s} is not in the archive", .{m.digest}) };
    if (manifest_bytes.len != m.size) return .{ .bad = try std.fmt.allocPrint(a, "the manifest {s} is {d} bytes, its descriptor says {d}", .{ m.digest, manifest_bytes.len, m.size }) };
    const manifest = std.json.parseFromSliceLeaky(std.json.Value, a, manifest_bytes, .{}) catch return .{ .bad = "the manifest is not JSON" };
    const config_d = descriptor(if (manifest == .object) manifest.object.get("config") else null) orelse return .{ .bad = "the manifest names no config" };
    const layers = if (manifest == .object) manifest.object.get("layers") else null;
    if (layers == null or layers.? != .array) return .{ .bad = "the manifest has no layers" };
    for (layers.?.array.items) |l| {
        const ld = descriptor(l) orelse return .{ .bad = "the manifest names a layer with no sha256 digest and size" };
        if (!isHeld(held.items, ld)) return .{ .bad = try std.fmt.allocPrint(a, "the layer {s} is not in the archive", .{ld.digest}) };
    }
    const config_bytes = (try heldBlob(a, blobs, held.items, config_d)) orelse return .{ .bad = try std.fmt.allocPrint(a, "the config {s} is not in the archive", .{config_d.digest}) };
    const config = std.json.parseFromSliceLeaky(std.json.Value, a, config_bytes, .{}) catch return .{ .bad = "the config is not JSON" };
    return .{ .ok = .{
        .manifest = m,
        .os = field(config, "os") orelse "",
        .architecture = field(config, "architecture") orelse "",
        .variant = field(config, "variant"),
    } };
}

/// The image index of `images`: exactly one linux/amd64 and one linux/arm64 image, written amd64 first.
pub fn imageIndex(a: Allocator, images: []const Image) !Result([]const u8) {
    var amd64: ?Image = null;
    var arm64: ?Image = null;
    for (images) |im| {
        const slot = if (!std.mem.eql(u8, im.os, "linux"))
            null
        else if (std.mem.eql(u8, im.architecture, "amd64")) &amd64 else if (std.mem.eql(u8, im.architecture, "arm64")) &arm64 else null;
        const s = slot orelse return .{ .bad = try std.fmt.allocPrint(a, "an image for {s}/{s}: only linux/amd64 and linux/arm64 are released", .{ im.os, im.architecture }) };
        if (s.* != null) return .{ .bad = try std.fmt.allocPrint(a, "two images for linux/{s}", .{im.architecture}) };
        s.* = im;
    }
    if (amd64 == null or arm64 == null) return .{ .bad = "the images are not exactly one linux/amd64 and one linux/arm64" };
    var out = std.ArrayList(u8).init(a);
    const w = out.writer();
    try w.writeAll("{\"schemaVersion\":2,\"mediaType\":\"" ++ index_type ++ "\",\"manifests\":[");
    for ([_]Image{ amd64.?, arm64.? }, 0..) |im, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d},\"platform\":{{\"architecture\":\"{s}\",\"os\":\"linux\"", .{ im.manifest.media_type, im.manifest.digest, im.manifest.size, im.architecture });
        if (im.variant) |v| try w.print(",\"variant\":\"{s}\"", .{v});
        try w.writeAll("}}");
    }
    try w.writeAll("]}");
    return .{ .ok = out.items };
}

/// Adds the image index `index` to the layout `dir` (whose blobs/sha256 holds the images' blobs) and writes its index.json
/// naming it under `version`, and its oci-layout. The index's digest.
pub fn writeLayout(a: Allocator, dir: std.fs.Dir, index: []const u8, version: []const u8) ![]const u8 {
    const hex = try sha256Hex(a, index);
    try dir.writeFile(try std.fmt.allocPrint(a, "blobs/sha256/{s}", .{hex}), index);
    try dir.writeFile("oci-layout", "{\"imageLayoutVersion\":\"1.0.0\"}");
    try dir.writeFile("index.json", try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"" ++ index_type ++ "\",\"manifests\":[{{\"mediaType\":\"" ++ index_type ++ "\",\"digest\":\"sha256:{s}\",\"size\":{d},\"annotations\":{{\"" ++ ref_annotation ++ "\":\"{s}\"}}}}]}}", .{ hex, index.len, version }));
    return std.fmt.allocPrint(a, "sha256:{s}", .{hex});
}
