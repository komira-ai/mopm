//! `mopm login` and `mopm logout`: an account on a registry (`mopm whoami` is generated from GET /me, see api_cmd.zig).
//!
//!   mopm login  [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
//!   mopm logout [--registry ...] [--config-dir <dir>]
//!
//! Login is a device flow through the registry: mopm prints a code and a page
//! to enter it on, and polls until the person decides. The start says the
//! client can sign in through the login service (`sign_in: ["login_service"]`);
//! a registry whose stage has central sign-in on then runs the login service's
//! flow, and every other registry runs GitHub's, as before. A person the login
//! service approved who has no linked GitHub account is shown a second code, the
//! link step, and the login then waits as long as that code lasts. Once approved it
//! asks `GET <api_v2_url>/me` who the account is and which namespaces it has.
//! What is stored in `<config dir>/credentials.json` (mode 0600), per registry,
//! is the session token (never printed), the handle and the account's user
//! namespace: the namespace of kind "user" equal to the handle in lower case,
//! else the first of kind "user", else none (an account whose GitHub login is
//! not a namespace has none, and the registry says why in `unavailable_namespace`).
//! A /me that fails does not fail the login: the token is stored without a
//! namespace and mopm says so.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("mopm_core");
const http = core.http;
const registry = core.registry;
const v2 = core.registry_v2;
const credentials = core.credentials;
const gp = @import("group_publish.zig");

const usage =
    \\usage: mopm login  [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\       mopm logout [--registry <prod|gamma|beta|url>] [--config-dir <dir>]
    \\
;

pub const Flags = struct {
    registry: []const u8 = "prod",
    config_dir: ?[]const u8 = null,
};

/// `--registry` and `--config-dir`; null on anything else.
pub fn parseFlags(args: []const []const u8) ?Flags {
    var f = Flags{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (i + 1 >= args.len) return null;
        if (std.mem.eql(u8, args[i], "--registry")) {
            f.registry = args[i + 1];
        } else if (std.mem.eql(u8, args[i], "--config-dir")) {
            f.config_dir = args[i + 1];
        } else return null;
        i += 1;
    }
    return f;
}

/// What every account command needs: the registry's config and where the
/// credentials live.
pub const Session = struct {
    arena: Allocator,
    config: registry.Config,
    config_dir: []const u8,
};

fn err(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdErr().writer().print("mopm: " ++ fmt, args) catch {};
}

/// Resolves the flags to a session, or prints why not and returns null.
pub fn open(arena: Allocator, flags: Flags, cli_version: []const u8) ?Session {
    const base = switch (registry.resolve(flags.registry)) {
        .ok => |b| b,
        .bad => |why| {
            err("--registry {s}: {s}\n", .{ flags.registry, why });
            return null;
        },
    };
    const config = switch (registry.load(arena, base, cli_version) catch |e| {
        err("{s}: {s}\n", .{ base, @errorName(e) });
        return null;
    }) {
        .ok => |c| c,
        .bad => |why| {
            err("{s}: {s}\n", .{ base, why });
            return null;
        },
    };
    const dir = flags.config_dir orelse (credentials.defaultDir(arena) catch {
        err("no config directory: set HOME or pass --config-dir\n", .{});
        return null;
    });
    return .{ .arena = arena, .config = config, .config_dir = dir };
}

pub fn main(arena: Allocator, cmd: []const u8, args: []const []const u8, cli_version: []const u8) u8 {
    const flags = parseFlags(args) orelse {
        std.io.getStdErr().writeAll(usage) catch {};
        return 2;
    };
    const s = open(arena, flags, cli_version) orelse return 1;
    var con = gp.Console.init(arena, gp.Console.stdStreams);
    const result = if (std.mem.eql(u8, cmd, "login"))
        login(s, gp.realNet(), &con, cli_version)
    else
        logout(s);
    return result catch |e| {
        err("{s}\n", .{@errorName(e)});
        return 1;
    };
}

pub fn printFailure(a: http.Answer) void {
    const text = http.describe(std.heap.page_allocator, a) catch return;
    std.io.getStdErr().writer().print("mopm: {s}", .{text}) catch {};
}

/// `printFailure`, through `con`.
pub fn reportFailure(con: *gp.Console, a: http.Answer) void {
    const text = http.describe(std.heap.page_allocator, a) catch return;
    con.fail("{s}", .{text});
}

/// `GET /me` with `token`; the answer, or the failed answer for the caller to report.
fn getMe(s: Session, net: gp.Net, token: []const u8) anyerror!http.Answer {
    return v2.send(v2.GetMe, s.arena, net, net.policy, s.config.api_v2_url, token, .{});
}

/// The account's user namespace: the one of kind "user" equal to `handle` in lower case, else the first of kind "user".
fn userNamespace(me: v2.MeV2, handle: []const u8) ?[]const u8 {
    for (me.namespaces) |n| {
        if (n.kind == .user and std.ascii.eqlIgnoreCase(n.namespace, handle)) return n.namespace;
    }
    for (me.namespaces) |n| {
        if (n.kind == .user) return n.namespace;
    }
    return null;
}

/// Reads /me for a login that was just approved; null when it cannot be read (the request failed, was refused, or
/// its body is not a `MeV2`).
fn readMe(s: Session, net: gp.Net, token: []const u8) ?v2.MeV2 {
    const answer = getMe(s, net, token) catch return null;
    if (!answer.ok()) return null;
    return v2.decode(v2.GetMe, s.arena, answer.body) catch null;
}

/// The sign-in flows this client can show besides GitHub's, sent in every device start: the login service's, whose link step
/// it prints.
const sign_in_flows: []const []const u8 = &.{"login_service"};

/// Seconds the login keeps polling past the `expires_in` of the start, or of a link step.
const deadline_grace_secs: i64 = 30;

/// What `mopm login` says when the registry denies the login, by its reason. GitHub's own reasons, a reason this client does not
/// know and no reason at all keep the words every release prints.
fn deniedMessage(reason: ?v2.DevicePollResponseReason) []const u8 {
    return switch (reason orelse .unknown) {
        .login_denied => "the login was denied at the login service\n",
        .login_unavailable => "the login service could not finish the login after it was approved; run 'mopm login' again\n",
        .github_linked_elsewhere => "that GitHub account is already linked to another person; run 'mopm login' again and link a GitHub account of your own\n",
        .github_denied, .two_factor_required, .unknown => "the login was denied\n",
    };
}

/// The device flow. The clock, the pauses between polls and the requests are `net`'s, and everything it says goes through
/// `con`, so a test drives it without waiting and without touching the real standard streams.
fn login(s: Session, net: gp.Net, con: *gp.Console, cli_version: []const u8) anyerror!u8 {
    const client = try std.fmt.allocPrint(s.arena, "mopm {s}", .{cli_version});
    const started = try v2.sendOnce(v2.StartDeviceLogin, s.arena, net, s.config.api_url, null, .{ .body = .{ .client = client, .sign_in = sign_in_flows } });
    if (!started.ok()) {
        reportFailure(con, started);
        return 1;
    }
    const start = try v2.decode(v2.StartDeviceLogin, s.arena, started.body);
    con.say("To log in to {s}, open {s} and enter the code {s}\n", .{ s.config.stage, start.verification_uri, start.user_code });

    var interval = @max(start.interval, 1);
    var deadline = net.now() + start.expires_in + deadline_grace_secs;
    // The user code of the link step last printed: a pending answer that repeats it neither prints it nor moves the deadline.
    var shown_link: ?[]const u8 = null;
    while (net.now() < deadline) {
        net.pause(@intCast(interval));
        const polled = try v2.sendOnce(v2.PollDeviceLogin, s.arena, net, s.config.api_url, null, .{ .body = .{ .device_code = start.device_code } });
        if (!polled.ok()) {
            reportFailure(con, polled);
            return 1;
        }
        const state = try v2.decode(v2.PollDeviceLogin, s.arena, polled.body);
        if (state.status == .pending) {
            if (state.interval) |n| interval = @max(n, 1);
            if (state.link) |link| {
                const seen = if (shown_link) |code| std.mem.eql(u8, code, link.user_code) else false;
                if (!seen) {
                    shown_link = link.user_code;
                    con.say("Now link your GitHub account: open {s} and enter {s}\n", .{ link.verification_uri, link.user_code });
                    deadline = net.now() + @max(link.expires_in, 0) + deadline_grace_secs;
                }
            }
            continue;
        }
        if (state.status == .approved) {
            const handle = state.handle orelse "";
            const token = state.token orelse return error.ApprovedWithoutToken;
            if (s.config.api_v2_url.len == 0) {
                try credentials.store(s.arena, s.config_dir, s.config.api_url, .{ .token = token, .handle = handle });
                con.say("Logged in to {s} as {s}.\n", .{ s.config.stage, handle });
                return 0;
            }
            const me = readMe(s, net, token) orelse {
                try credentials.store(s.arena, s.config_dir, s.config.api_url, .{ .token = token, .handle = handle });
                con.say("Logged in to {s} as {s}.\n", .{ s.config.stage, handle });
                con.fail("could not read your namespace from {s}; 'mopm whoami' shows it\n", .{s.config.stage});
                return 0;
            };
            const namespace = userNamespace(me, handle);
            try credentials.store(s.arena, s.config_dir, s.config.api_url, .{ .token = token, .handle = handle, .namespace = namespace });
            if (namespace) |ns| {
                con.say("Logged in to {s} as {s}; your namespace is {s}.\n", .{ s.config.stage, handle, ns });
            } else if (me.unavailable_namespace) |login_name| {
                con.say("Logged in to {s} as {s}. Your GitHub login '{s}' is not a namespace on {s} (another account holds it, it is reserved, or it is not a valid namespace); publish in an organization's namespace.\n", .{ s.config.stage, handle, login_name, s.config.stage });
            } else {
                con.say("Logged in to {s} as {s}.\n", .{ s.config.stage, handle });
            }
            return 0;
        }
        if (state.status == .denied) {
            con.fail("{s}", .{deniedMessage(state.reason)});
            return 1;
        }
        con.fail("the login expired; run 'mopm login' again\n", .{});
        return 1;
    }
    con.fail("the login expired; run 'mopm login' again\n", .{});
    return 1;
}

fn logout(s: Session) anyerror!u8 {
    const out = std.io.getStdOut().writer();
    if (try credentials.remove(s.arena, s.config_dir, s.config.api_url)) {
        try out.print("Logged out of {s}.\n", .{s.config.stage});
    } else {
        try out.print("Not logged in to {s}.\n", .{s.config.stage});
    }
    return 0;
}

test "account command flags" {
    const f = parseFlags(&.{ "--registry", "beta", "--config-dir", "/tmp/x" }).?;
    try std.testing.expectEqualStrings("beta", f.registry);
    try std.testing.expectEqualStrings("/tmp/x", f.config_dir.?);
    try std.testing.expectEqualStrings("prod", parseFlags(&.{}).?.registry);
    try std.testing.expect(parseFlags(&.{"--registry"}) == null);
    try std.testing.expect(parseFlags(&.{ "--token", "x" }) == null);
}

const gt = @import("group_publish_test.zig");

fn begun(comptime expires_in: []const u8, comptime interval: []const u8) gt.Script.Step {
    return .{ .method = .POST, .suffix = v2.StartDeviceLogin.path_template, .status = 200, .body = "{\"device_code\":\"dc\",\"user_code\":\"AB-12\",\"verification_uri\":\"https://example.test/device\",\"expires_in\":" ++ expires_in ++ ",\"interval\":" ++ interval ++ "}" };
}

fn poll(comptime body: []const u8) gt.Script.Step {
    return .{ .method = .POST, .suffix = v2.PollDeviceLogin.path_template, .status = 200, .body = body };
}

fn me_step(comptime body: []const u8) gt.Script.Step {
    return .{ .method = .GET, .suffix = v2.GetMe.path_template, .status = 200, .body = body };
}

const me_ada = "{\"github_id\":7,\"handle\":\"ada\",\"namespaces\":[{\"namespace\":\"ada\",\"kind\":\"user\",\"role\":\"owner\",\"packages\":[]}]}";

fn loginSession(a: Allocator, dir: []const u8) Session {
    return .{ .arena = a, .config = .{ .stage = "beta", .api_url = "http://127.0.0.1:1/api/v1", .api_v2_url = "http://127.0.0.1:1/api/v2", .channel_url = "", .min_cli_version = "", .read_only = false }, .config_dir = dir };
}

test "login pauses the interval the registry named before the first poll and the one each pending answer names after, then stores the token" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var script = gt.Script{ .steps = &.{
        begun("900", "5"),
        poll("{\"status\":\"pending\",\"interval\":2}"),
        poll("{\"status\":\"pending\"}"),
        poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"handle\":\"ada\"}"),
        me_step(me_ada),
    }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 0), try login(loginSession(a, dir), script.net(), &con, "1.2.3"));
    try std.testing.expect(script.mismatch == null);
    // The device request carries the client; each of the three polls carries the device code; /me is a GET, last.
    try std.testing.expectEqual(@as(usize, 5), script.seen.items.len);
    try std.testing.expectEqualStrings("{\"client\":\"mopm 1.2.3\",\"sign_in\":[\"login_service\"]}", script.seen.items[0].body.?);
    for (script.seen.items[1..4]) |x| try std.testing.expectEqualStrings("{\"device_code\":\"dc\"}", x.body.?);
    try std.testing.expect(script.seen.items[4].body == null);
    // 5 before the first poll, 2 after the interval it was told, 2 again when the next pending names none: 9, not 15.
    try std.testing.expectEqual(@as(u64, 9), script.slept);
    const entry = (try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")).?;
    try std.testing.expectEqualStrings("mopm_tok", entry.token);
    try std.testing.expectEqualStrings("ada", entry.handle);
    try std.testing.expectEqualStrings("ada", entry.namespace.?);
    // /me is asked with the new token, under API version 2.
    const last = script.seen.items[script.seen.items.len - 1];
    try std.testing.expectEqualStrings("http://127.0.0.1:1/api/v2/me", last.url);
    try std.testing.expectEqualStrings("mopm_tok", last.token.?);
    // What it says goes through the console it was given, not the process's standard output.
    try std.testing.expectEqualStrings("To log in to beta, open https://example.test/device and enter the code AB-12\nLogged in to beta as ada; your namespace is ada.\n", con.out.items);
    try std.testing.expectEqualStrings("", con.err.items);
}

test "login gives up when the net's clock passes expires_in plus 30 seconds, and polls at least once a second" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    // Limit 10 + 30 = 40 seconds at an interval of 5: eight polls, forty seconds of pauses.
    var slow = gt.Script{ .steps = &.{ begun("10", "5"), poll("{\"status\":\"pending\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, dir), slow.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(usize, 9), slow.seen.items.len);
    try std.testing.expectEqual(@as(u64, 40), slow.slept);
    try std.testing.expect((try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")) == null);

    // An interval of 0 is raised to 1: thirty seconds of limit is thirty one-second pauses.
    var zero = gt.Script{ .steps = &.{ begun("0", "0"), poll("{\"status\":\"pending\",\"interval\":0}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, dir), zero.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 30), zero.slept);
}

test "login stops with no pause when the registry refuses the device request, and after the first pause when it refuses a poll" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var refused = gt.Script{ .steps = &.{.{ .method = .POST, .suffix = "/auth/device", .status = 503 }}, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), refused.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 0), refused.slept);
    try std.testing.expectEqual(@as(usize, 1), refused.seen.items.len);
    var broken = gt.Script{ .steps = &.{ begun("900", "4"), .{ .method = .POST, .suffix = "/auth/device/poll", .status = 500 } }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), broken.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 4), broken.slept);
    try std.testing.expectEqual(@as(usize, 2), broken.seen.items.len);
}

test "login ends at once, with no more pauses, when the person denies or the registry says expired" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var denied = gt.Script{ .steps = &.{ begun("900", "3"), poll("{\"status\":\"denied\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, dir), denied.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 3), denied.slept);
    try std.testing.expect(std.mem.endsWith(u8, con.err.items, "mopm: the login was denied\n"));
    var expired = gt.Script{ .steps = &.{ begun("900", "3"), poll("{\"status\":\"expired\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, dir), expired.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 3), expired.slept);
    try std.testing.expect((try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")) == null);
}

test "login keeps working when a poll answer carries a link or a denial reason it does not know" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    // A pending answer with a `link` keeps the same device code polling; the approved answer then stores the token.
    var linked = gt.Script{ .steps = &.{
        begun("900", "1"),
        poll("{\"status\":\"pending\",\"link\":{\"verification_uri\":\"https://example.test/link\",\"user_code\":\"CD-34\",\"expires_in\":600}}"),
        poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"handle\":\"ada\"}"),
        me_step(me_ada),
    }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 0), try login(loginSession(a, dir), linked.net(), &con, "1.2.3"));
    try std.testing.expect(linked.mismatch == null);
    try std.testing.expectEqual(@as(usize, 4), linked.seen.items.len);
    for (linked.seen.items[1..3]) |x| try std.testing.expectEqualStrings("{\"device_code\":\"dc\"}", x.body.?);
    const entry = (try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")).?;
    try std.testing.expectEqualStrings("mopm_tok", entry.token);
    // A denial with a reason this client does not know ends the login as denied (the reasons it knows: the test below).
    var denied = gt.Script{ .steps = &.{ begun("900", "3"), poll("{\"status\":\"denied\",\"reason\":\"some_future_reason\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    var dcon = gp.Console.init(a, null);
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), denied.net(), &dcon, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 3), denied.slept);
    try std.testing.expect(std.mem.endsWith(u8, dcon.err.items, "mopm: the login was denied\n"));
}

test "login sends sign_in [\"login_service\"] in the device start, beside the client" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var script = gt.Script{ .steps = &.{ begun("900", "2"), poll("{\"status\":\"expired\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), script.net(), &con, "1.2.3"));
    try std.testing.expect(script.mismatch == null);
    try std.testing.expectEqual(std.http.Method.POST, script.seen.items[0].method);
    try std.testing.expectEqualStrings("http://127.0.0.1:1/api/v1/auth/device", script.seen.items[0].url);
    try std.testing.expectEqualStrings("{\"client\":\"mopm 1.2.3\",\"sign_in\":[\"login_service\"]}", script.seen.items[0].body.?);
    // The poll carries the device code only.
    try std.testing.expectEqualStrings("{\"device_code\":\"dc\"}", script.seen.items[1].body.?);
}

const link_cd34 = "{\"status\":\"pending\",\"link\":{\"verification_uri\":\"https://example.test/link\",\"user_code\":\"CD-34\",\"expires_in\":";

test "a pending poll with link prints the link step once and moves the deadline to link.expires_in plus 30 seconds" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    const first = "To log in to beta, open https://example.test/device and enter the code AB-12\n";
    const step = "Now link your GitHub account: open https://example.test/link and enter CD-34\n";
    const expired = "mopm: the login expired; run 'mopm login' again\n";

    // Longer than the start's limit (10 + 30 = 40): the first poll, at 5, names a link of 100 seconds, so polling goes on to
    // 5 + 100 + 30 = 135. The same link again at 10 is not printed again and does not move the deadline (that would be 140).
    {
        var con = gp.Console.init(a, null);
        var script = gt.Script{ .steps = &.{ begun("10", "5"), poll(link_cd34 ++ "100}}"), poll(link_cd34 ++ "100}}"), poll("{\"status\":\"pending\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
        try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), script.net(), &con, "1.2.3"));
        try std.testing.expect(script.mismatch == null);
        try std.testing.expectEqual(@as(u64, 135), script.slept);
        try std.testing.expectEqual(@as(usize, 1 + 27), script.seen.items.len);
        for (script.seen.items[1..]) |x| try std.testing.expectEqualStrings("{\"device_code\":\"dc\"}", x.body.?);
        try std.testing.expectEqualStrings(first ++ step, con.out.items);
        try std.testing.expectEqualStrings(expired, con.err.items);
    }
    // Shorter than what was left of the start's limit (900 + 30): the link's own deadline wins, 5 + 10 + 30 = 45.
    {
        var con = gp.Console.init(a, null);
        var script = gt.Script{ .steps = &.{ begun("900", "5"), poll(link_cd34 ++ "10}}"), poll("{\"status\":\"pending\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
        try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), script.net(), &con, "1.2.3"));
        try std.testing.expectEqual(@as(u64, 45), script.slept);
        try std.testing.expectEqualStrings(first ++ step, con.out.items);
        try std.testing.expectEqualStrings(expired, con.err.items);
    }
    // A link of 0 seconds, or a negative one, leaves the 30 seconds of grace: 5 + 0 + 30 = 35.
    inline for (.{ "0}}", "-50}}" }) |tail| {
        var con = gp.Console.init(a, null);
        var script = gt.Script{ .steps = &.{ begun("900", "5"), poll(link_cd34 ++ tail), poll("{\"status\":\"pending\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
        try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), script.net(), &con, "1.2.3"));
        try std.testing.expectEqual(@as(u64, 35), script.slept);
        try std.testing.expectEqualStrings(first ++ step, con.out.items);
    }
    // A second, different link (a new code) is printed too, and its own expires_in sets the deadline again: 10 + 20 + 30 = 60.
    {
        var con = gp.Console.init(a, null);
        var script = gt.Script{ .steps = &.{
            begun("900", "5"),
            poll(link_cd34 ++ "600}}"),
            poll("{\"status\":\"pending\",\"link\":{\"verification_uri\":\"https://example.test/link\",\"user_code\":\"EF-56\",\"expires_in\":20}}"),
            poll("{\"status\":\"pending\"}"),
        }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
        try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), script.net(), &con, "1.2.3"));
        try std.testing.expectEqual(@as(u64, 60), script.slept);
        try std.testing.expectEqualStrings(first ++ step ++ "Now link your GitHub account: open https://example.test/link and enter EF-56\n", con.out.items);
    }
    // The link step, then GitHub's approval: the token is stored and the login ends as any other.
    {
        var con = gp.Console.init(a, null);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realpathAlloc(a, ".");
        var script = gt.Script{ .steps = &.{
            begun("900", "5"),
            poll(link_cd34 ++ "600}}"),
            poll("{\"status\":\"pending\"}"),
            poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"handle\":\"ada\"}"),
            me_step(me_ada),
        }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
        try std.testing.expectEqual(@as(u8, 0), try login(loginSession(a, dir), script.net(), &con, "1.2.3"));
        try std.testing.expect(script.mismatch == null);
        try std.testing.expectEqualStrings(first ++ step ++ "Logged in to beta as ada; your namespace is ada.\n", con.out.items);
        try std.testing.expectEqualStrings("", con.err.items);
        try std.testing.expectEqualStrings("mopm_tok", (try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")).?.token);
    }
}

test "each denial reason of the login service and of the link prints its own message; GitHub's reasons and unknown ones print 'the login was denied'" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const Case = struct { body: []const u8, err: []const u8 };
    const cases = [_]Case{
        .{ .body = "{\"status\":\"denied\",\"reason\":\"login_denied\"}", .err = "mopm: the login was denied at the login service\n" },
        .{ .body = "{\"status\":\"denied\",\"reason\":\"login_unavailable\"}", .err = "mopm: the login service could not finish the login after it was approved; run 'mopm login' again\n" },
        .{ .body = "{\"status\":\"denied\",\"reason\":\"github_linked_elsewhere\"}", .err = "mopm: that GitHub account is already linked to another person; run 'mopm login' again and link a GitHub account of your own\n" },
        // GitHub's own reasons keep the message every release prints, as a GitHub sign-in always did.
        .{ .body = "{\"status\":\"denied\",\"reason\":\"github_denied\"}", .err = "mopm: the login was denied\n" },
        .{ .body = "{\"status\":\"denied\",\"reason\":\"two_factor_required\"}", .err = "mopm: the login was denied\n" },
        .{ .body = "{\"status\":\"denied\",\"reason\":\"update_required\"}", .err = "mopm: the login was denied\n" },
        .{ .body = "{\"status\":\"denied\"}", .err = "mopm: the login was denied\n" },
    };
    inline for (cases) |c| {
        // After the link step as at the first poll: the reason alone decides the message.
        inline for (.{ false, true }) |after_link| {
            var con = gp.Console.init(a, null);
            const steps: []const gt.Script.Step = if (after_link) &.{ begun("900", "3"), poll(link_cd34 ++ "600}}"), poll(c.body) } else &.{ begun("900", "3"), poll(c.body) };
            var script = gt.Script{ .steps = steps, .seen = std.ArrayList(gt.Script.Seen).init(a) };
            try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, dir), script.net(), &con, "1.2.3"));
            try std.testing.expect(script.mismatch == null);
            // The login ends at the denial: no pause after it, no other request.
            try std.testing.expectEqual(@as(u64, if (after_link) 6 else 3), script.slept);
            try std.testing.expectEqual(steps.len, script.seen.items.len);
            try std.testing.expectEqualStrings(c.err, con.err.items);
            try std.testing.expect((try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")) == null);
        }
    }
}

test "against a registry that ignores sign_in, login is GitHub's flow, unchanged: the same polls, pauses, words and stored token" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    // GitHub's answers: a start of 600 seconds, pending with no link, then approved.
    var con = gp.Console.init(a, null);
    var script = gt.Script{ .steps = &.{
        .{ .method = .POST, .suffix = v2.StartDeviceLogin.path_template, .status = 200, .body = "{\"device_code\":\"dc\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":600,\"interval\":5}" },
        poll("{\"status\":\"pending\"}"),
        poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"token_kind\":\"session\",\"handle\":\"ada\"}"),
        me_step(me_ada),
    }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 0), try login(loginSession(a, dir), script.net(), &con, "1.2.3"));
    try std.testing.expect(script.mismatch == null);
    try std.testing.expectEqual(@as(usize, 4), script.seen.items.len);
    try std.testing.expectEqual(@as(u64, 10), script.slept);
    try std.testing.expectEqualStrings("To log in to beta, open https://github.com/login/device and enter the code WDJB-MJHT\nLogged in to beta as ada; your namespace is ada.\n", con.out.items);
    try std.testing.expectEqualStrings("", con.err.items);
    try std.testing.expectEqualStrings("mopm_tok", (try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")).?.token);
    // A pending GitHub flow that never ends keeps the start's limit, 600 + 30 seconds, and prints no link step.
    var pcon = gp.Console.init(a, null);
    var pending = gt.Script{ .steps = &.{ begun("600", "5"), poll("{\"status\":\"pending\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 1), try login(loginSession(a, "unused"), pending.net(), &pcon, "1.2.3"));
    try std.testing.expectEqual(@as(u64, 630), pending.slept);
    try std.testing.expectEqualStrings("To log in to beta, open https://example.test/device and enter the code AB-12\n", pcon.out.items);
    try std.testing.expectEqualStrings("mopm: the login expired; run 'mopm login' again\n", pcon.err.items);
}

/// One approved login against `me`, with a fresh credentials directory; returns the console and the stored entry.
const LoginRun = struct { con: gp.Console, entry: credentials.Entry, code: u8, script: gt.Script };

fn approvedLogin(a: Allocator, dir: []const u8, me: gt.Script.Step) !LoginRun {
    var run: LoginRun = undefined;
    run.con = gp.Console.init(a, null);
    const steps = try a.dupe(gt.Script.Step, &.{
        begun("900", "1"),
        poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"handle\":\"Ada\"}"),
        me,
    });
    run.script = gt.Script{ .steps = steps, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    run.code = try login(loginSession(a, dir), run.script.net(), &run.con, "1.2.3");
    run.entry = (try credentials.load(a, dir, "http://127.0.0.1:1/api/v1")).?;
    return run;
}

test "login stores the user namespace equal to the handle in lower case when the account holds two user namespaces and an organization" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const r = try approvedLogin(a, dir, me_step(
        \\{"github_id":7,"handle":"Ada","namespaces":[{"namespace":"old-ada","kind":"user","role":"owner","packages":[]},{"namespace":"acme","kind":"org","role":"owner","packages":["acme/tool"]},{"namespace":"ada","kind":"user","role":"owner","packages":[]}]}
    ));
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("ada", r.entry.namespace.?);
    try std.testing.expectEqualStrings("Ada", r.entry.handle);
    try std.testing.expect(std.mem.endsWith(u8, r.con.out.items, "Logged in to beta as Ada; your namespace is ada.\n"));
    try std.testing.expectEqualStrings("", r.con.err.items);
}

test "login stores the first user namespace when none equals the handle, and never an organization namespace" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const r = try approvedLogin(a, dir, me_step(
        \\{"github_id":7,"handle":"Ada","namespaces":[{"namespace":"acme","kind":"org","role":"owner","packages":[]},{"namespace":"old-ada","kind":"user","role":"owner","packages":[]}]}
    ));
    try std.testing.expectEqualStrings("old-ada", r.entry.namespace.?);
    try std.testing.expect(std.mem.endsWith(u8, r.con.out.items, "Logged in to beta as Ada; your namespace is old-ada.\n"));
}

test "login stores no namespace and says so when the account has only organization namespaces" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const r = try approvedLogin(a, dir, me_step(
        \\{"github_id":7,"handle":"Ada","namespaces":[{"namespace":"acme","kind":"org","role":"member","packages":[]}]}
    ));
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(r.entry.namespace == null);
    try std.testing.expect(std.mem.endsWith(u8, r.con.out.items, "Logged in to beta as Ada.\n"));
}

test "login with an unavailable_namespace stores none and says why on standard output" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const r = try approvedLogin(a, dir, me_step(
        \\{"github_id":7,"handle":"Ada","namespaces":[],"unavailable_namespace":"Ada"}
    ));
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(r.entry.namespace == null);
    try std.testing.expectEqualStrings("mopm_tok", r.entry.token);
    try std.testing.expectEqualStrings("To log in to beta, open https://example.test/device and enter the code AB-12\nLogged in to beta as Ada. Your GitHub login 'Ada' is not a namespace on beta (another account holds it, it is reserved, or it is not a valid namespace); publish in an organization's namespace.\n", r.con.out.items);
    try std.testing.expectEqualStrings("", r.con.err.items);
}

test "login whose /me is refused or unreadable still stores the token, with no namespace, and warns on standard error" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const warning = "mopm: could not read your namespace from beta; 'mopm whoami' shows it\n";
    const refused = try approvedLogin(a, dir, .{ .method = .GET, .suffix = "/me", .status = 500 });
    try std.testing.expectEqual(@as(u8, 0), refused.code);
    try std.testing.expectEqualStrings("mopm_tok", refused.entry.token);
    try std.testing.expect(refused.entry.namespace == null);
    try std.testing.expectEqualStrings(warning, refused.con.err.items);
    try std.testing.expect(std.mem.endsWith(u8, refused.con.out.items, "Logged in to beta as Ada.\n"));

    const garbled = try approvedLogin(a, dir, me_step("not json"));
    try std.testing.expectEqual(@as(u8, 0), garbled.code);
    try std.testing.expect(garbled.entry.namespace == null);
    try std.testing.expectEqualStrings(warning, garbled.con.err.items);

    const broken = try approvedLogin(a, dir, .{ .method = .GET, .suffix = "/me", .status = 0, .err = error.ConnectionRefused });
    try std.testing.expectEqual(@as(u8, 0), broken.code);
    try std.testing.expectEqualStrings("mopm_tok", broken.entry.token);
    try std.testing.expectEqualStrings(warning, broken.con.err.items);
}

test "login asks for no /me when the config names no API version 2" {
    var st = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer st.deinit();
    const a = st.allocator();
    var con = gp.Console.init(a, null);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");
    var session = loginSession(a, dir);
    session.config.api_v2_url = "";
    var script = gt.Script{ .steps = &.{ begun("900", "1"), poll("{\"status\":\"approved\",\"token\":\"mopm_tok\",\"handle\":\"ada\"}") }, .seen = std.ArrayList(gt.Script.Seen).init(a) };
    try std.testing.expectEqual(@as(u8, 0), try login(session, script.net(), &con, "1.2.3"));
    try std.testing.expectEqual(@as(usize, 2), script.seen.items.len);
    try std.testing.expect(std.mem.endsWith(u8, con.out.items, "Logged in to beta as ada.\n"));
    try std.testing.expectEqualStrings("", con.err.items);
}
