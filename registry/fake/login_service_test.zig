//! Unit tests of the fake's stand-in for the login service's device flow (login_service.zig, and the start and poll of
//! auth.zig around it), by behaviour: requests go through `api.handle` with the fixture of namespaces_test.zig.

const std = @import("std");
const t = @import("namespaces_test.zig");
const Nx = t.Nx;
const Reply = t.Reply;
const expectStatus = t.expectStatus;
const expectCode = t.expectCode;
const str = t.str;
const st = @import("state.zig");

const login_start = "{\"client\":\"test\",\"sign_in\":[\"login_service\"]}";

fn startWith(nx: *Nx, body: []const u8) !Reply {
    const r = try nx.call(.POST, "/api/v1/auth/device", body, null);
    try expectStatus(r, 200);
    return r;
}

fn poll(nx: *Nx, started: Reply) !Reply {
    const body = try nx.fmt("{{\"device_code\":\"{s}\"}}", .{str(started.value, "device_code")});
    const r = try nx.call(.POST, "/api/v1/auth/device/poll", body, null);
    try expectStatus(r, 200);
    return r;
}

fn expectStatusWord(r: Reply, want: []const u8) !void {
    if (!std.mem.eql(u8, str(r.value, "status"), want)) {
        std.debug.print("want status {s}: {s}\n", .{ want, r.body });
        return error.TestUnexpectedResult;
    }
}

fn expectReason(r: Reply, reason: []const u8) !void {
    try expectStatusWord(r, "denied");
    try std.testing.expectEqualStrings(reason, str(r.value, "reason"));
}

/// The person approves the login service's row.
fn approvePerson(nx: *Nx, started: Reply, person: []const u8) !void {
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"person\":\"{s}\"}}", .{ str(started.value, "user_code"), person }));
}

/// Seconds a session of the answer `r` lives from its creation.
fn sessionSecs(nx: *Nx, r: Reply) i64 {
    const token = nx.state.tokenBySecret(str(r.value, "token")).?;
    return token.expires_at - token.created_at;
}

/// A sign-in of `person` through the login service up to the link step: the poll's `pending` answer with its `link`.
fn signInToLink(nx: *Nx, person: []const u8) !struct { started: Reply, link: Reply } {
    try nx.control("/_fake/central", "{\"sign_in\":true}");
    const started = try startWith(nx, login_start);
    try approvePerson(nx, started, person);
    const link = try poll(nx, started);
    try expectStatusWord(link, "pending");
    return .{ .started = started, .link = link };
}

fn approveLink(nx: *Nx, link: Reply, handle: []const u8) !void {
    const code = str(link.value.object.get("link").?, "user_code");
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"{s}\"}}", .{ code, handle }));
}

test "a start without sign_in, or with sign_in while central sign-in is off, opens GitHub's flow with a 30-day session" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();

    const plain = try startWith(&nx, "{\"client\":\"test\"}");
    try std.testing.expectEqualStrings("http://fake.test/device", str(plain.value, "verification_uri"));
    try std.testing.expectEqual(@as(i64, 600), plain.value.object.get("expires_in").?.integer);
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"alice\"}}", .{str(plain.value, "user_code")}));
    const approved = try poll(&nx, plain);
    try expectStatusWord(approved, "approved");
    try std.testing.expectEqual(30 * st.day, sessionSecs(&nx, approved));

    // The switch is off: a client that asks for the login service still gets GitHub's flow.
    const asked = try startWith(&nx, login_start);
    try std.testing.expectEqualStrings("http://fake.test/device", str(asked.value, "verification_uri"));
    try std.testing.expectEqual(@as(i64, 600), asked.value.object.get("expires_in").?.integer);
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"deny\"}}", .{str(asked.value, "user_code")}));
    const denied = try poll(&nx, asked);
    try std.testing.expectEqualStrings("{\"status\":\"denied\"}", denied.body);

    // The switch is on but the client did not ask, or asked for a flow this fake does not know.
    try nx.control("/_fake/central", "{\"sign_in\":true}");
    for ([_][]const u8{ "{\"client\":\"test\"}", "{\"client\":\"test\",\"sign_in\":[\"other\"]}" }) |body| {
        const r = try startWith(&nx, body);
        try std.testing.expectEqualStrings("http://fake.test/device", str(r.value, "verification_uri"));
    }
}

test "the login service's start answers its address, 300 seconds and the poll interval" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();
    try nx.control("/_fake/central", "{\"sign_in\":true}");

    const started = try startWith(&nx, login_start);
    try std.testing.expectEqualStrings("http://fake.test/login-service/device", str(started.value, "verification_uri"));
    try std.testing.expectEqual(@as(i64, 300), started.value.object.get("expires_in").?.integer);
    try std.testing.expectEqual(nx.state.poll_secs, started.value.object.get("interval").?.integer);
    try std.testing.expect(started.value.object.get("device_code") != null and started.value.object.get("user_code") != null);
}

test "a login-service row answers pending, denied login_denied and expired" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();
    try nx.control("/_fake/central", "{\"sign_in\":true}");

    const waiting = try startWith(&nx, login_start);
    const pending = try poll(&nx, waiting);
    try expectStatusWord(pending, "pending");
    try std.testing.expectEqual(nx.state.poll_secs, pending.value.object.get("interval").?.integer);
    try std.testing.expect(pending.value.object.get("link") == null);

    // Past its 300 seconds the row is expired; the GitHub row's 600 seconds are not the login service's.
    try nx.control("/_fake/clock", "{\"advance_seconds\":301}");
    try expectStatusWord(try poll(&nx, waiting), "expired");

    const refused = try startWith(&nx, login_start);
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"deny\"}}", .{str(refused.value, "user_code")}));
    try expectReason(try poll(&nx, refused), "login_denied");
    // The row ended with the answer.
    const body = try nx.fmt("{{\"device_code\":\"{s}\"}}", .{str(refused.value, "device_code")});
    try expectCode(try nx.call(.POST, "/api/v1/auth/device/poll", body, null), 404, "device_code_unknown");
}

test "an approval the login service redeemed answers login_unavailable and ends the row while the control is on" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();
    try nx.control("/_fake/central", "{\"sign_in\":true}");
    try nx.control("/_fake/login_service", "{\"fail_after_redemption\":true}");

    const started = try startWith(&nx, login_start);
    try approvePerson(&nx, started, "person-1");
    try expectReason(try poll(&nx, started), "login_unavailable");
    const body = try nx.fmt("{{\"device_code\":\"{s}\"}}", .{str(started.value, "device_code")});
    try expectCode(try nx.call(.POST, "/api/v1/auth/device/poll", body, null), 404, "device_code_unknown");
    try std.testing.expectEqual(@as(usize, 0), nx.state.login_links.items.len);

    // Off again, the same person gets through to the link step.
    try nx.control("/_fake/login_service", "{\"fail_after_redemption\":false}");
    const again = try startWith(&nx, login_start);
    try approvePerson(&nx, again, "person-1");
    try expectStatusWord(try poll(&nx, again), "pending");
}

test "an unlinked person gets a link code, approving it links the account, and the next sign-in has no link step" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();

    const first = try signInToLink(&nx, "person-1");
    const link = first.link.value.object.get("link").?;
    try std.testing.expectEqualStrings("http://fake.test/device", str(link, "verification_uri"));
    try std.testing.expectEqual(@as(i64, 600), link.object.get("expires_in").?.integer);
    try std.testing.expect(!std.mem.eql(u8, str(link, "user_code"), str(first.started.value, "user_code")));
    try std.testing.expectEqual(nx.state.poll_secs, first.link.value.object.get("interval").?.integer);

    // Before the link code is answered the row polls pending, without a second `link`.
    const waiting = try poll(&nx, first.started);
    try expectStatusWord(waiting, "pending");
    try std.testing.expect(waiting.value.object.get("link") == null);

    try approveLink(&nx, first.link, "alice");
    const approved = try poll(&nx, first.started);
    try expectStatusWord(approved, "approved");
    try std.testing.expectEqualStrings("alice", str(approved.value, "handle"));
    try std.testing.expectEqualStrings("session", str(approved.value, "token_kind"));
    try std.testing.expect(approved.value.object.get("fresh_until") != null);
    try std.testing.expectEqual(14 * st.day, sessionSecs(&nx, approved));
    // A repeat poll of the approved row answers the same session.
    try std.testing.expectEqualStrings(str(approved.value, "token"), str((try poll(&nx, first.started)).value, "token"));
    // The session is the account's: its user namespace exists, as after any login.
    try std.testing.expect(nx.state.namespaceByName("alice") != null);

    const second = try startWith(&nx, login_start);
    try approvePerson(&nx, second, "person-1");
    const again = try poll(&nx, second);
    try expectStatusWord(again, "approved");
    try std.testing.expectEqualStrings("alice", str(again.value, "handle"));
    try std.testing.expectEqual(14 * st.day, sessionSecs(&nx, again));
    try std.testing.expectEqual(@as(usize, 1), nx.state.login_links.items.len);
}

test "a link row answers github_denied when the link code is denied, and expired when it is not answered" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();

    const first = try signInToLink(&nx, "person-1");
    const code = str(first.link.value.object.get("link").?, "user_code");
    try nx.control("/_fake/device", try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"deny\"}}", .{code}));
    try expectReason(try poll(&nx, first.started), "github_denied");

    const slow = try signInToLink(&nx, "person-2");
    try nx.control("/_fake/clock", "{\"advance_seconds\":601}");
    try expectStatusWord(try poll(&nx, slow.started), "expired");
    try std.testing.expectEqual(@as(usize, 0), nx.state.login_links.items.len);
}

test "a GitHub account linked to another person answers github_linked_elsewhere and writes nothing" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();

    const first = try signInToLink(&nx, "person-1");
    try approveLink(&nx, first.link, "alice");
    try expectStatusWord(try poll(&nx, first.started), "approved");

    const other = try signInToLink(&nx, "person-2");
    try approveLink(&nx, other.link, "alice");
    try expectReason(try poll(&nx, other.started), "github_linked_elsewhere");
    try std.testing.expectEqual(@as(usize, 1), nx.state.login_links.items.len);
    try std.testing.expectEqualStrings("person-1", nx.state.login_links.items[0].person);
    try std.testing.expect(nx.state.linkedUser("person-2") == null);

    // A person linked meanwhile by another link row is approved as their linked account, and nothing is written.
    const racing = try signInToLink(&nx, "person-3");
    const racing_too = try signInToLink(&nx, "person-3");
    try approveLink(&nx, racing.link, "bob");
    try expectStatusWord(try poll(&nx, racing.started), "approved");
    try approveLink(&nx, racing_too.link, "carol");
    const same = try poll(&nx, racing_too.started);
    try expectStatusWord(same, "approved");
    try std.testing.expectEqualStrings("bob", str(same.value, "handle"));
    try std.testing.expectEqual(14 * st.day, sessionSecs(&nx, same));
    try std.testing.expectEqual(@as(usize, 2), nx.state.login_links.items.len);
}

test "a login-service approval needs a person, and a sign_in that does not hold login_service gets GitHub's flow" {
    var nx: Nx = undefined;
    try nx.setup();
    defer nx.deinit();
    try nx.control("/_fake/central", "{\"sign_in\":true}");

    const started = try startWith(&nx, login_start);
    const no_person = try nx.fmt("{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"alice\"}}", .{str(started.value, "user_code")});
    try expectCode(try nx.call(.POST, "/_fake/device", no_person, null), 400, "invalid_request");

    for ([_][]const u8{
        "{\"client\":\"test\",\"sign_in\":\"login_service\"}",
        "{\"client\":\"test\",\"sign_in\":[1]}",
        "{\"client\":\"test\",\"sign_in\":[\"passkey\"]}",
        "{\"client\":\"test\",\"sign_in\":{}}",
    }) |body| {
        const r = try startWith(&nx, body);
        try std.testing.expectEqualStrings("http://fake.test/device", str(r.value, "verification_uri"));
    }
    // Items that are not strings and names the fake does not know are skipped; the one it knows is honoured.
    const mixed = try startWith(&nx, "{\"client\":\"test\",\"sign_in\":[1,\"passkey\",\"login_service\"]}");
    try std.testing.expectEqualStrings("http://fake.test/login-service/device", str(mixed.value, "verification_uri"));
    try expectCode(try nx.call(.POST, "/_fake/central", "{\"sign_in\":\"yes\"}", null), 400, "invalid_request");
    try expectCode(try nx.call(.POST, "/_fake/login_service", "{}", null), 400, "invalid_request");
}
