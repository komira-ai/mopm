//! The fake's stand-in for the login service's device flow (docs/design/central-login-and-notifications.md 3.2 and 3.3).
//! A start that asks for it (`sign_in` holds "login_service") while the stage's central sign-in is on opens a row whose
//! first step is the login service's approval of a person (`/_fake/device` with "person"); a person with no linked GitHub
//! account then gets a second code, the link's, on the same row. Every answer has the shape of GitHub's flow, plus the
//! `reason` of a denial and, once, the `link` of a pending answer. The fake models no two-factor flag.

const std = @import("std");
const api = @import("api.zig");
const Ctx = api.Ctx;
const st = @import("state.zig");
const resp = @import("resp.zig");
const Response = resp.Response;
const auth = @import("auth.zig");
const files = @import("files.zig");

/// Whether the start body's `sign_in` asks for the login service: it is an array holding the string "login_service".
/// Anything else (absent, not an array, other items, names this fake does not know) asks for nothing.
pub fn wantsLoginService(obj: std.json.ObjectMap) bool {
    const items = switch (obj.get("sign_in") orelse return false) {
        .array => |a| a.items,
        else => return false,
    };
    for (items) |item| {
        switch (item) {
            .string => |w| if (std.mem.eql(u8, w, "login_service")) return true,
            else => {},
        }
    }
    return false;
}

/// Opens the login service's row and answers `DeviceStartResponse` with the login service's address and lifetime.
pub fn start(ctx: *Ctx) anyerror!Response {
    const s = ctx.state;
    const login = try auth.openDevice(s, null, null);
    login.via = .login_service;
    login.expires_at = s.now() + st.login_service_device_secs;
    return resp.json(ctx.arena, .ok, .{
        .device_code = login.device_code,
        .user_code = login.user_code,
        .verification_uri = try std.fmt.allocPrint(ctx.arena, "{s}/login-service/device", .{s.base_url}),
        .expires_in = st.login_service_device_secs,
        .interval = s.poll_secs,
    });
}

fn denied(ctx: *Ctx, reason: []const u8) anyerror!Response {
    return resp.json(ctx.arena, .ok, .{ .status = "denied", .reason = reason });
}

/// The poll of a row whose `via` is `login_service` or `link`.
pub fn poll(ctx: *Ctx, login: *st.DeviceLogin) anyerror!Response {
    const s = ctx.state;
    // A row that already minted its session answers it again.
    if (login.token) |t| return auth.approvedAnswer(ctx, t);
    switch (login.decision) {
        .pending => {
            if (s.now() >= login.expires_at) return resp.json(ctx.arena, .ok, .{ .status = "expired" });
            return resp.json(ctx.arena, .ok, .{ .status = "pending", .interval = s.poll_secs });
        },
        .denied => {
            s.removeLogin(login);
            return denied(ctx, if (login.via == .link) "github_denied" else "login_denied");
        },
        .approved => return if (login.via == .link) approveLink(ctx, login) else approvePerson(ctx, login),
    }
}

/// The login service approved the person: a linked person gets a session, any other the link step on the same row.
fn approvePerson(ctx: *Ctx, login: *st.DeviceLogin) anyerror!Response {
    const s = ctx.state;
    if (s.fail_after_redemption) {
        s.removeLogin(login);
        return denied(ctx, "login_unavailable");
    }
    if (s.linkedUser(login.person.?)) |user| return mint(ctx, login, user);
    login.via = .link;
    login.user_code = try auth.newUserCode(s);
    login.expires_at = s.now() + st.device_secs;
    login.decision = .pending;
    return resp.json(ctx.arena, .ok, .{
        .status = "pending",
        .interval = s.poll_secs,
        .link = .{
            .verification_uri = try std.fmt.allocPrint(ctx.arena, "{s}/device", .{s.base_url}),
            .user_code = login.user_code,
            .expires_in = st.device_secs,
        },
    });
}

/// GitHub approved the link's code with an account. An account linked to another person is refused and nothing is
/// written; a person already linked (another link step finished first) is approved as their linked account; otherwise the
/// pair is written.
fn approveLink(ctx: *Ctx, login: *st.DeviceLogin) anyerror!Response {
    const s = ctx.state;
    const person = login.person.?;
    const user = login.user.?;
    for (s.login_links.items) |l| {
        if (l.user == user and !std.mem.eql(u8, l.person, person)) {
            s.removeLogin(login);
            return denied(ctx, "github_linked_elsewhere");
        }
    }
    if (s.linkedUser(person)) |linked| return mint(ctx, login, linked);
    try s.login_links.append(s.alloc, .{ .person = person, .user = user });
    return mint(ctx, login, user);
}

/// The 14-day session of `user`, made as a login makes it (with the account's user namespace), and its `approved` answer.
fn mint(ctx: *Ctx, login: *st.DeviceLogin, user: *st.User) anyerror!Response {
    const s = ctx.state;
    const t = try s.newSessionFor(user, true, st.login_service_session_secs);
    login.user = user;
    login.token = t;
    if (try s.loginNamespace(user) != null) try files.rewrite(ctx.arena, s);
    return auth.approvedAnswer(ctx, t);
}
