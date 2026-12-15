//! The checks of `e2e_test.zig` that hold no state of its server: JSON compared with members in any order, a stand-in
//! request's headers, an invocation's error post, and the app credential (`src/credential.rs`) checked against the test
//! key. Pure functions; `e2e_test.zig` imports this file.

const std = @import("std");

/// Whether two JSON values are equal, an object's members in any order.
pub fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and x == b.bool,
        .integer => |x| b == .integer and x == b.integer,
        .float => |x| b == .float and x == b.float,
        .number_string => |x| b == .number_string and std.mem.eql(u8, x, b.number_string),
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |p, q| if (!jsonEqual(p, q)) break :blk false;
            break :blk true;
        },
        .object => |x| blk: {
            if (b != .object or x.count() != b.object.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse break :blk false;
                if (!jsonEqual(e.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// A stand-in request's headers as a call's `headers` names them: all but `host`, `content-length` and the
/// credential, `name: value` with the name in lower case, sorted, joined by newlines. The credential, when present, is
/// returned in `credential`.
pub fn standInHeaders(gpa: std.mem.Allocator, head: []const u8, credential: *?[]const u8) ![]u8 {
    var lines = std.ArrayList([]u8).init(gpa);
    defer lines.deinit();
    var it = std.mem.splitSequence(u8, head, "\r\n");
    _ = it.next();
    while (it.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const name = try std.ascii.allocLowerString(gpa, l[0..colon]);
        const value = std.mem.trim(u8, l[colon + 1 ..], " ");
        if (std.mem.eql(u8, name, "host") or std.mem.eql(u8, name, "content-length")) continue;
        if (std.mem.eql(u8, name, "x-komira-app-credential")) {
            credential.* = value;
            continue;
        }
        try lines.append(try std.fmt.allocPrint(gpa, "{s}: {s}", .{ name, value }));
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return std.mem.join(gpa, "\n", lines.items);
}

/// An invocation's error post: lambda_runtime's `{"errorType":...,"errorMessage":...}`, the message exactly. The type is
/// the Rust type name lambda_runtime derives, which is the library's and not the function's: only its presence is held.
pub fn checkError(a: std.mem.Allocator, body: []const u8, message: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
        std.debug.print("the error post is not JSON: {s}\n", .{body});
        return error.BadErrorPost;
    };
    const v = parsed.value;
    if (v != .object or v.object.count() != 2 or (v.object.get("errorType") orelse .null) != .string) {
        std.debug.print("the error post is not an errorType and an errorMessage: {s}\n", .{body});
        return error.BadErrorPost;
    }
    const got = v.object.get("errorMessage") orelse .null;
    try std.testing.expect(got == .string);
    try std.testing.expectEqualStrings(message, got.string);
}

const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const b64 = std.base64.url_safe_no_pad;

/// The test key: the private scalar of `e2e_test.zig`'s `key_secret` (`src/test_support.rs`, `SCALAR`, 32 bytes of 7).
fn testKey() !Ecdsa.KeyPair {
    return Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes([_]u8{7} ** 32));
}

fn decode64(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try a.alloc(u8, try b64.Decoder.calcSizeForSlice(text));
    try b64.Decoder.decode(out, text);
    return out;
}

/// One app credential as the login service's stand-in received it, held to `src/credential.rs` and
/// `src/credential_tests.rs`: three base64url parts; the header `{"alg":"ES256","typ":"JWT","kid":<kid>}` byte for
/// byte, the key id being the base64url SHA-256 of the test key's `x || y`, worked out here from the key; the claims
/// byte for byte, `iss`, `sub` and `aud` the stage's app id, `sub_kind` `service`, `org` the nil UUID, `exp` 300 seconds
/// after `iat`, and `iat` between this test's readings before the bootstrap started and after it was done; and the
/// signature, 64 bytes `r || s` of the first two parts, verified under the test key's public key.
pub fn checkCredential(a: std.mem.Allocator, credential: []const u8, started_s: i64, done_s: i64) !void {
    errdefer std.debug.print("the credential: {s}\n", .{credential});
    var parts = std.mem.splitScalar(u8, credential, '.');
    const header64 = parts.next().?;
    const claims64 = parts.next() orelse return error.BadCredential;
    const signature64 = parts.next() orelse return error.BadCredential;
    if (parts.next() != null) return error.BadCredential;

    const key = try testKey();
    const public = key.public_key.toUncompressedSec1();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(public[1..], &digest, .{});
    var kid: [b64.Encoder.calcSize(32)]u8 = undefined;
    _ = b64.Encoder.encode(&kid, &digest);
    const want_header = try std.fmt.allocPrint(a, "{{\"alg\":\"ES256\",\"typ\":\"JWT\",\"kid\":\"{s}\"}}", .{&kid});
    try std.testing.expectEqualStrings(want_header, try decode64(a, header64));

    const claims = try decode64(a, claims64);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, claims, .{});
    const iat_value = if (parsed.value == .object) parsed.value.object.get("iat") else null;
    if (iat_value == null or iat_value.? != .integer) return error.BadCredential;
    const iat = iat_value.?.integer;
    const org = "00000000-0000-0000-0000-" ++ "0" ** 12;
    const want_claims = try std.fmt.allocPrint(
        a,
        "{{\"iss\":\"app_mopm-beta\",\"sub\":\"app_mopm-beta\",\"sub_kind\":\"service\",\"aud\":\"app_mopm-beta\",\"org\":\"" ++ org ++
            "\",\"iat\":{d},\"exp\":{d}}}",
        .{ iat, iat + 300 },
    );
    try std.testing.expectEqualStrings(want_claims, claims);
    if (iat < started_s or iat > done_s) {
        std.debug.print("iat {d} is not between {d} and {d}\n", .{ iat, started_s, done_s });
        return error.BadCredential;
    }

    const signature = try decode64(a, signature64);
    if (signature.len != 64) return error.BadCredential;
    const signed = credential[0 .. header64.len + 1 + claims64.len];
    try Ecdsa.Signature.fromBytes(signature[0..64].*).verify(signed, key.public_key);
}
