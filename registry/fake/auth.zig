//! Health, device login, the caller (`/me`) and API tokens, and the bearer
//! checks behind the `userToken` and `freshSession` schemes.

const std = @import("std");
const api = @import("api.zig");
const Ctx = api.Ctx;
const st = @import("state.zig");
const resp = @import("resp.zig");
const Response = resp.Response;
const util = @import("util.zig");
const keys = @import("keys.zig");
const names = @import("names.zig");
const ns_errors = @import("ns_errors.zig");
const files = @import("files.zig");
const login_service = @import("login_service.zig");

// ---------------------------------------------------------------------------
// Bearer tokens
// ---------------------------------------------------------------------------

pub const Auth = union(enum) { ok: *st.Token, fail: Response };

/// The live token in `Authorization: Bearer ...`, or the error to answer.
pub fn authenticate(ctx: *Ctx) anyerror!Auth {
    const header = ctx.authorization orelse return .{ .fail = try resp.fail(ctx.arena, .token_missing, &.{}) };
    const bearer = "Bearer ";
    if (!std.mem.startsWith(u8, header, bearer)) return .{ .fail = try resp.fail(ctx.arena, .token_unknown, &.{}) };
    const secret = std.mem.trim(u8, header[bearer.len..], " ");
    const t = ctx.state.tokenBySecret(secret) orelse return .{ .fail = try resp.fail(ctx.arena, .token_unknown, &.{}) };
    if (t.revoked) return .{ .fail = try resp.fail(ctx.arena, .token_revoked, &.{}) };
    const now = ctx.state.now();
    if (now >= t.expires_at) {
        return .{ .fail = try resp.fail(ctx.arena, .token_expired, &.{.{ "expires_at", try util.rfc3339(ctx.arena, t.expires_at) }}) };
    }
    t.last_used_at = now;
    return .{ .ok = t };
}

/// `userToken`: a live session or API token (not an OIDC publish token).
pub fn userToken(ctx: *Ctx) anyerror!Auth {
    const a = try authenticate(ctx);
    switch (a) {
        .fail => return a,
        .ok => |t| if (t.kind == .oidc) return .{ .fail = try resp.fail(ctx.arena, .token_unknown, &.{}) },
    }
    return a;
}

/// `freshSession`: a session token younger than 15 minutes.
pub fn freshSession(ctx: *Ctx) anyerror!Auth {
    const a = try authenticate(ctx);
    switch (a) {
        .fail => return a,
        .ok => |t| if (t.kind != .session or ctx.state.now() >= t.fresh_until) {
            return .{ .fail = try resp.fail(ctx.arena, .stale_session, &.{}) };
        },
    }
    return a;
}

// ---------------------------------------------------------------------------
// Health and device login
// ---------------------------------------------------------------------------

pub fn getHealth(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    if (ctx.state.readme_objects) return resp.json(ctx.arena, .ok, .{
        .status = "ok",
        .stage = ctx.state.stage,
        .api_version = "v1",
        .read_only = ctx.state.read_only,
        .features = [_][]const u8{@import("group_readmes.zig").feature},
    });
    return resp.json(ctx.arena, .ok, .{
        .status = "ok",
        .stage = ctx.state.stage,
        .api_version = "v1",
        .read_only = ctx.state.read_only,
    });
}

pub fn startDeviceLogin(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const obj = ctx.object() orelse return resp.invalid(ctx.arena, "the body is not a JSON object");
    const client = util.getStr(obj, "client") orelse return resp.invalid(ctx.arena, "'client' must be a string");
    if (client.len == 0 or client.len > 80) return resp.invalid(ctx.arena, "'client' must be 1 to 80 characters");
    if (login_service.wantsLoginService(obj) and ctx.state.central_sign_in) return login_service.start(ctx);
    const login = try openDevice(ctx.state, null, null);
    return deviceStarted(ctx, .ok, login);
}

/// A fresh user code, `AAAA-0000`.
pub fn newUserCode(s: *st.State) std.mem.Allocator.Error![]const u8 {
    var user_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&user_bytes);
    var user_code: [9]u8 = undefined;
    for (0..4) |i| {
        user_code[i] = 'A' + user_bytes[i] % 26;
        user_code[5 + i] = '0' + (user_bytes[i] >> 3) % 10;
    }
    user_code[4] = '-';
    return s.alloc.dupe(u8, &user_code);
}

/// A new device row. A login passes no namespace and no account; the registration of an organization namespace passes
/// the namespace it asks for and the account that asked.
pub fn openDevice(s: *st.State, org_namespace: ?[]const u8, account: ?*st.User) std.mem.Allocator.Error!*st.DeviceLogin {
    var code_bytes: [20]u8 = undefined;
    std.crypto.random.bytes(&code_bytes);
    return s.addLogin(.{
        .device_code = try std.fmt.allocPrint(s.alloc, "{s}", .{std.fmt.fmtSliceHexLower(&code_bytes)}),
        .user_code = try newUserCode(s),
        .expires_at = s.now() + st.device_secs,
        .org_namespace = if (org_namespace) |n| try s.alloc.dupe(u8, n) else null,
        .account = account,
    });
}

/// `DeviceStartResponse` of `login`, with `status`.
pub fn deviceStarted(ctx: *Ctx, status: std.http.Status, login: *const st.DeviceLogin) anyerror!Response {
    return resp.json(ctx.arena, status, .{
        .device_code = login.device_code,
        .user_code = login.user_code,
        .verification_uri = try std.fmt.allocPrint(ctx.arena, "{s}/device", .{ctx.state.base_url}),
        .expires_in = st.device_secs,
        .interval = ctx.state.poll_secs,
    });
}

pub fn pollDeviceLogin(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const obj = ctx.object() orelse return resp.invalid(ctx.arena, "the body is not a JSON object");
    const code = util.getStr(obj, "device_code") orelse return resp.invalid(ctx.arena, "'device_code' must be a string");
    if (code.len < 16) return resp.invalid(ctx.arena, "'device_code' is at least 16 characters");
    const s = ctx.state;
    const login = s.loginByDeviceCode(code) orelse return resp.fail(ctx.arena, .device_code_unknown, &.{});
    // The device row of an organization registration is polled at `pollNamespace`, by the account that started it.
    if (login.org_namespace != null) return resp.fail(ctx.arena, .device_code_unknown, &.{});
    if (login.via != .github) return login_service.poll(ctx, login);
    switch (login.decision) {
        .denied => return resp.json(ctx.arena, .ok, .{ .status = "denied" }),
        .pending => {
            if (s.now() >= login.expires_at) return resp.json(ctx.arena, .ok, .{ .status = "expired" });
            return resp.json(ctx.arena, .ok, .{ .status = "pending", .interval = s.poll_secs });
        },
        .approved => {
            const t = login.token orelse blk: {
                const fresh = try s.newSession(login.user.?, true);
                login.token = fresh;
                // A login makes the account's user namespace when its login is free (docs/design/namespaces.md 2.1).
                if (try s.loginNamespace(login.user.?) != null) try files.rewrite(ctx.arena, s);
                break :blk fresh;
            };
            return approvedAnswer(ctx, t);
        },
    }
}

/// The `approved` answer of a device poll for the session `t`.
pub fn approvedAnswer(ctx: *Ctx, t: *const st.Token) anyerror!Response {
    return resp.json(ctx.arena, .ok, .{
        .status = "approved",
        .token = t.secret,
        .token_kind = "session",
        .expires_at = try util.rfc3339(ctx.arena, t.expires_at),
        .fresh_until = try util.rfc3339(ctx.arena, t.fresh_until),
        .handle = t.user.handle,
    });
}

// ---------------------------------------------------------------------------
// The caller and API tokens
// ---------------------------------------------------------------------------

pub fn getMe(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const t = switch (try userToken(ctx)) {
        .ok => |t| t,
        .fail => |r| return r,
    };
    return resp.json(ctx.arena, .ok, .{
        .github_id = t.user.github_id,
        .handle = t.user.handle,
        .packages = try ctx.state.ownedNames(ctx.arena, t.user),
        .pending_invitations = (try ctx.state.pendingInvitations(ctx.arena, t.user)).len,
    });
}

/// `packages` of a token as the API writes it: a list, or `"all_current"`.
const Packages = struct {
    t: *const st.Token,
    pub fn jsonStringify(self: Packages, jw: anytype) !void {
        if (self.t.all_current) try jw.write("all_current") else try jw.write(self.t.packages);
    }
};

pub fn createToken(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const session = switch (try freshSession(ctx)) {
        .ok => |t| t,
        .fail => |r| return r,
    };
    const obj = ctx.object() orelse return resp.invalid(ctx.arena, "the body is not a JSON object");
    const s = ctx.state;
    const name = util.getStr(obj, "name") orelse return resp.invalid(ctx.arena, "'name' must be a string");
    if (name.len == 0 or name.len > 80) return resp.invalid(ctx.arena, "'name' must be 1 to 80 characters");
    const days = util.getInt(obj, "expires_in_days") orelse return resp.invalid(ctx.arena, "'expires_in_days' must be an integer");
    if (days < 1 or days > 90) return resp.invalid(ctx.arena, "'expires_in_days' must be 1 to 90");

    var scopes = std.ArrayList(st.Scope).init(s.alloc);
    const scope_values = switch (obj.get("scopes") orelse return resp.invalid(ctx.arena, "'scopes' is required")) {
        .array => |a| a.items,
        else => return resp.invalid(ctx.arena, "'scopes' must be an array"),
    };
    if (scope_values.len == 0) return resp.invalid(ctx.arena, "'scopes' must not be empty");
    for (scope_values) |v| {
        const word = switch (v) {
            .string => |w| w,
            else => return resp.invalid(ctx.arena, "each scope must be a string"),
        };
        const scope = std.meta.stringToEnum(st.Scope, word) orelse return resp.invalid(ctx.arena, "a scope is publish, yank or stage");
        if (std.mem.indexOfScalar(st.Scope, scopes.items, scope) != null) return resp.invalid(ctx.arena, "'scopes' repeats a scope");
        try scopes.append(scope);
    }

    var all_current = false;
    var packages = std.ArrayList([]const u8).init(s.alloc);
    switch (obj.get("packages") orelse return resp.invalid(ctx.arena, "'packages' is required")) {
        .string => |w| {
            if (!std.mem.eql(u8, w, "all_current")) return resp.invalid(ctx.arena, "'packages' is a list of names or \"all_current\"");
            all_current = true;
            // A snapshot of the caller's packages now, not future claims; under v2, the packages of every namespace the
            // caller can write now.
            if (ctx.v2) {
                for (try writable(ctx, session.user)) |owned| try packages.append(try s.alloc.dupe(u8, owned));
            } else {
                for (try s.ownedNames(ctx.arena, session.user)) |owned| try packages.append(try s.alloc.dupe(u8, owned));
            }
        },
        .array => |a| {
            if (a.items.len == 0) return resp.invalid(ctx.arena, "'packages' must not be empty");
            for (a.items) |v| {
                const pkg = switch (v) {
                    .string => |w| w,
                    else => return resp.invalid(ctx.arena, "each package must be a string"),
                };
                if (try keys.problem(ctx, pkg)) |r| return r;
                // Under v2 a token may name a package not created yet, in a namespace the caller can write now.
                if (names.namespaceOf(pkg)) |n| {
                    const in = s.namespaceByName(n) orelse return ns_errors.fail(ctx.arena, .namespace_not_found, &.{.{ "namespace", n }});
                    if (try keys.namespaceRefusal(ctx, in, session.user)) |r| return r;
                }
                for (packages.items) |seen| {
                    if (std.mem.eql(u8, seen, pkg)) return resp.invalid(ctx.arena, "'packages' repeats a name");
                }
                try packages.append(try s.alloc.dupe(u8, pkg));
            }
        },
        else => return resp.invalid(ctx.arena, "'packages' is a list of names or \"all_current\""),
    }

    const now = s.now();
    const t = try s.addToken(.{
        .id = try util.newId(s.alloc, "tok"),
        .secret = try util.newToken(s.alloc),
        .kind = .api,
        .user = session.user,
        .name = try s.alloc.dupe(u8, name),
        .scopes = try scopes.toOwnedSlice(),
        .packages = try packages.toOwnedSlice(),
        .all_current = all_current,
        .created_at = now,
        .expires_at = now + days * st.day,
    });
    return resp.json(ctx.arena, .created, .{
        .id = t.id,
        .name = t.name,
        .token = t.secret,
        .scopes = t.scopes,
        .packages = Packages{ .t = t },
        .expires_at = try util.rfc3339(ctx.arena, t.expires_at),
    });
}

/// The full names of the packages in namespaces that `u` can write now, sorted.
pub fn writable(ctx: *Ctx, u: *const st.User) std.mem.Allocator.Error![]const []const u8 {
    var out = std.ArrayList([]const u8).init(ctx.arena);
    for (ctx.state.packages.items) |p| {
        if (p.namespace != null and p.isOwner(u)) try out.append(p.name);
    }
    std.mem.sort([]const u8, out.items, {}, st.lessString);
    return out.items;
}

pub fn listTokens(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const session = switch (try freshSession(ctx)) {
        .ok => |t| t,
        .fail => |r| return r,
    };
    const Meta = struct {
        id: []const u8,
        name: []const u8,
        scopes: []const st.Scope,
        packages: Packages,
        created_at: []const u8,
        expires_at: []const u8,
        last_used_at: ?[]const u8,
    };
    var out = std.ArrayList(Meta).init(ctx.arena);
    const now = ctx.state.now();
    for (ctx.state.tokens.items) |t| {
        if (t.kind != .api or t.user != session.user or t.revoked or now >= t.expires_at) continue;
        try out.append(.{
            .id = t.id,
            .name = t.name,
            .scopes = t.scopes,
            .packages = .{ .t = t },
            .created_at = try util.rfc3339(ctx.arena, t.created_at),
            .expires_at = try util.rfc3339(ctx.arena, t.expires_at),
            .last_used_at = if (t.last_used_at) |at| try util.rfc3339(ctx.arena, at) else null,
        });
    }
    return resp.json(ctx.arena, .ok, .{ .tokens = out.items });
}

pub fn revokeToken(ctx: *Ctx, params: []const []const u8) anyerror!Response {
    const session = switch (try freshSession(ctx)) {
        .ok => |t| t,
        .fail => |r| return r,
    };
    for (ctx.state.tokens.items) |t| {
        if (t.kind == .api and t.user == session.user and !t.revoked and std.mem.eql(u8, t.id, params[0])) {
            t.revoked = true;
            return resp.empty(.no_content);
        }
    }
    return resp.fail(ctx.arena, .token_not_found, &.{});
}

// ---------------------------------------------------------------------------
// CI identity exchange (OIDC)
// ---------------------------------------------------------------------------

/// The `repository` claim of a JWT-shaped CI identity token (three base64url
/// parts, the middle one a JSON object), or null. The fake checks the shape
/// and the claim, not a signature: there is no identity provider to ask.
pub fn oidcRepository(ctx: *Ctx, jwt: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, jwt, '.');
    _ = parts.next() orelse return null;
    const payload = parts.next() orelse return null;
    _ = parts.next() orelse return null;
    if (parts.next() != null) return null;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const n = decoder.calcSizeForSlice(payload) catch return null;
    const buf = ctx.arena.alloc(u8, n) catch return null;
    decoder.decode(buf, payload) catch return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, buf, .{}) catch return null;
    return switch (v) {
        .object => |o| util.getStr(o, "repository"),
        else => null,
    };
}

/// The `packages` form: `{jwt, packages: [{name, version}]}` (1 to 500 entries, the most a group holds, no name twice). For a CI publisher the
/// deployment trusts by configuration; every name must be unclaimed (it is created, owned by the publisher) or already the
/// publisher's, else `not_owner` and nothing is created. The one token may publish exactly those versions.
fn exchangePackages(ctx: *Ctx, obj: std.json.ObjectMap, jwt: []const u8, stage: bool) anyerror!Response {
    if (obj.get("name") != null or obj.get("version") != null) return resp.invalid(ctx.arena, "send 'packages' or 'name' and 'version', not both");
    const list = switch (obj.get("packages").?) {
        .array => |arr| arr.items,
        else => return resp.invalid(ctx.arena, "'packages' must be an array"),
    };
    if (list.len < 1 or list.len > 500) return resp.invalid(ctx.arena, "'packages' holds 1 to 500 entries");
    var wanted = std.ArrayList(st.NameVersion).init(ctx.arena);
    for (list) |e| {
        const o = switch (e) {
            .object => |o| o,
            else => return resp.invalid(ctx.arena, "'packages' holds objects"),
        };
        const name = util.getStr(o, "name") orelse return resp.invalid(ctx.arena, "'name' must be a string");
        const version = util.getStr(o, "version") orelse return resp.invalid(ctx.arena, "'version' must be a string");
        if (!util.isName(name)) return resp.fail(ctx.arena, .invalid_name, &.{.{ "name", name }});
        if (!util.isVersion(version)) return resp.fail(ctx.arena, .invalid_version, &.{.{ "version", version }});
        for (wanted.items) |w| {
            if (std.mem.eql(u8, w.name, name)) return resp.invalid(ctx.arena, "'packages' names a package twice");
        }
        try wanted.append(.{ .name = name, .version = version });
    }
    const repository = oidcRepository(ctx, jwt) orelse
        return resp.fail(ctx.arena, .oidc_token_invalid, &.{.{ "detail", "not a token with a repository claim" }});
    const s = ctx.state;
    var trusted = false;
    for (s.ci_repos.items) |r| {
        if (std.mem.eql(u8, r, repository)) trusted = true;
    }
    if (!trusted) return resp.fail(ctx.arena, .oidc_not_trusted, &.{.{ "name", wanted.items[0].name }});
    const owner = try s.ensureUser(try std.fmt.allocPrint(ctx.arena, "ci/{s}", .{repository}));
    for (wanted.items) |w| {
        if (s.packageByName(w.name)) |p| {
            if (!p.isOwner(owner)) return resp.fail(ctx.arena, .not_owner, &.{.{ "name", w.name }});
        } else if (!s.v1_creation) return ns_errors.flatCreationRefused(ctx.arena, w.name);
    }
    const now = s.now();
    var kept = try s.alloc.alloc(st.NameVersion, wanted.items.len);
    for (wanted.items, 0..) |w, i| {
        kept[i] = .{ .name = try s.alloc.dupe(u8, w.name), .version = try s.alloc.dupe(u8, w.version) };
        if (s.packageByName(w.name) == null) {
            const p = try s.addPackage(.{ .name = kept[i].name, .created_at = now, .updated_at = now, .claim_expires_at = now + st.claim_secs });
            try p.owners.append(s.alloc, owner);
        }
    }
    const t = try s.addToken(.{
        .id = try util.newId(s.alloc, "oidc"),
        .secret = try util.newToken(s.alloc),
        .kind = .oidc,
        .user = owner,
        .oidc_repository = try s.alloc.dupe(u8, repository),
        .oidc_set = kept,
        .oidc_stage = stage,
        .created_at = now,
        .expires_at = now + st.oidc_secs,
    });
    return resp.json(ctx.arena, .ok, .{
        .token = t.secret,
        .token_kind = kindOf(stage),
        .expires_at = try util.rfc3339(ctx.arena, t.expires_at),
        .packages = kept,
    });
}

pub fn kindOf(stage: bool) []const u8 {
    return if (stage) "stage" else "publish";
}

pub fn exchangeOidcToken(ctx: *Ctx, _: []const []const u8) anyerror!Response {
    const obj = ctx.object() orelse return resp.invalid(ctx.arena, "the body is not a JSON object");
    const jwt = util.getStr(obj, "jwt") orelse return resp.invalid(ctx.arena, "'jwt' must be a string");
    // `purpose` is `publish` (the default) or `stage`: anything else is the caller's mistake, found before the token is looked at.
    const stage = if (obj.get("purpose")) |v| switch (v) {
        .string => |w| if (std.mem.eql(u8, w, "stage")) true else if (std.mem.eql(u8, w, "publish")) false else return resp.invalid(ctx.arena, "'purpose' is publish or stage"),
        else => return resp.invalid(ctx.arena, "'purpose' is publish or stage"),
    } else false;
    if (obj.get("packages") != null) return exchangePackages(ctx, obj, jwt, stage);
    const name = util.getStr(obj, "name") orelse return resp.invalid(ctx.arena, "'name' must be a string");
    const version = util.getStr(obj, "version") orelse return resp.invalid(ctx.arena, "'version' must be a string");
    if (!util.isName(name)) return resp.fail(ctx.arena, .invalid_name, &.{.{ "name", name }});
    if (!util.isVersion(version)) return resp.fail(ctx.arena, .invalid_version, &.{.{ "version", version }});
    const repository = oidcRepository(ctx, jwt) orelse
        return resp.fail(ctx.arena, .oidc_token_invalid, &.{.{ "detail", "not a token with a repository claim" }});
    const s = ctx.state;
    const p = s.packageByName(name) orelse {
        // Once names are in namespaces, v1 creates nothing: a name nobody has gets the hint to update mopm.
        if (!s.v1_creation) return ns_errors.flatCreationRefused(ctx.arena, name);
        return resp.fail(ctx.arena, .oidc_not_trusted, &.{.{ "name", name }});
    };
    for (p.trusted.items) |r| {
        if (!std.mem.eql(u8, r, repository)) continue;
        const now = s.now();
        const t = try s.addToken(.{
            .id = try util.newId(s.alloc, "oidc"),
            .secret = try util.newToken(s.alloc),
            .kind = .oidc,
            .user = p.owners.items[0],
            .oidc_package = p.name,
            .oidc_version = try s.alloc.dupe(u8, version),
            .oidc_repository = r,
            .oidc_stage = stage,
            .created_at = now,
            .expires_at = now + st.oidc_secs,
        });
        return resp.json(ctx.arena, .ok, .{
            .token = t.secret,
            .token_kind = kindOf(stage),
            .expires_at = try util.rfc3339(ctx.arena, t.expires_at),
            .name = p.name,
            .version = t.oidc_version,
        });
    }
    return resp.fail(ctx.arena, .oidc_not_trusted, &.{.{ "name", name }});
}
