//! End-to-end tests of mopm's registry commands against mopm-fake-registry:
//! the Zig port of tests/registry_e2e/run.py (deleted with this port), and
//! the sign-in through the login service with the fake's central sign-in on.
//!
//! Run by Buck2 (//:registry_login): MOPM and MOPM_FAKE_REGISTRY are
//! the built programs. Each check prints `ok` or `FAIL`. The refusals are
//! checked as well as the successes, so each check can go red: a registry URL
//! that is not https or loopback http, a config.json that names one, a login
//! that is denied, a token that has expired.

const std = @import("std");
const h = @import("harness.zig");
const Allocator = std.mem.Allocator;

/// A registry whose config.json is `body`; every GET gets it. Served from a
/// thread that lives until the process ends.
const BadConfig = struct {
    server: std.net.Server,
    body: []const u8,

    fn serve(self: *BadConfig) void {
        while (true) {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();
            var buf: [8192]u8 = undefined;
            var http = std.http.Server.init(conn, &buf);
            var req = http.receiveHead() catch continue;
            req.respond(self.body, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }}, .keep_alive = false }) catch {};
        }
    }
};

/// Serves `body` as every answer from a loopback port; the base URL of that registry.
fn serveConfig(a: Allocator, body: []const u8) ![]const u8 {
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    const server = try addr.listen(.{ .reuse_address = true });
    const bad = try a.create(BadConfig);
    bad.* = .{ .server = server, .body = body };
    const thread = try std.Thread.spawn(.{}, BadConfig.serve, .{bad});
    thread.detach();
    return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
}

const Mopm = struct {
    a: Allocator,
    exe: []const u8,
    env: std.process.EnvMap,

    fn run(m: Mopm, args: []const []const u8) !Out {
        const argv = try m.a.alloc([]const u8, args.len + 1);
        argv[0] = m.exe;
        @memcpy(argv[1..], args);
        const r = try std.process.Child.run(.{ .allocator = m.a, .argv = argv, .env_map = &m.env, .max_output_bytes = 1 << 22 });
        return .{ .code = switch (r.term) {
            .Exited => |c| c,
            else => 255,
        }, .stdout = r.stdout, .stderr = r.stderr };
    }
};

const Out = struct { code: u8, stdout: []u8, stderr: []u8 };

/// The code after "enter the code " in `line`, or null.
fn codeIn(line: []const u8) ?[]const u8 {
    const marker = "enter the code ";
    const at = std.mem.indexOf(u8, line, marker) orelse return null;
    const rest = line[at + marker.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \r\n") orelse rest.len;
    return rest[0..end];
}

/// Starts `mopm login <flags>`, reads its first line and returns the child
/// and that line.
fn startLogin(a: Allocator, m: Mopm, flags: []const []const u8) !struct { child: std.process.Child, first: []u8 } {
    const argv = try a.alloc([]const u8, flags.len + 2);
    argv[0] = m.exe;
    argv[1] = "login";
    @memcpy(argv[2..], flags);
    var child = std.process.Child.init(argv, a);
    child.env_map = &m.env;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    const first = try h.readLine(a, child.stdout.?);
    return .{ .child = child, .first = first };
}

/// The rest of the child's output; its exit status.
fn finishLogin(a: Allocator, child: *std.process.Child) !struct { code: u8, stdout: []u8, stderr: []u8 } {
    const out = try child.stdout.?.reader().readAllAlloc(a, 1 << 20);
    const err = try child.stderr.?.reader().readAllAlloc(a, 1 << 20);
    const term = try child.wait();
    return .{ .code = switch (term) {
        .Exited => |c| c,
        else => 255,
    }, .stdout = out, .stderr = err };
}

test "mopm login, whoami and logout against the fake registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rep = h.Report{};
    const mopm_exe = try h.toolPath(a, "MOPM");
    const fake_exe = try h.toolPath(a, "MOPM_FAKE_REGISTRY");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try h.tmpPath(a, &tmp);
    const conf = try h.join(a, &.{ work, "conf" });

    h.stage = "starting the fake registry";
    var fake = try h.Fake.start(a, fake_exe, try h.join(a, &.{ work, "fake" }));
    defer fake.close();
    const m = Mopm{ .a = a, .exe = mopm_exe, .env = try h.environ(a) };
    const flags = [_][]const u8{ "--registry", fake.base, "--config-dir", conf };
    const api = try fake.api(a);
    const whoami_args = [_][]const u8{ "whoami", "--registry", fake.base, "--config-dir", conf };
    const logout_args = [_][]const u8{ "logout", "--registry", fake.base, "--config-dir", conf };

    var r = try m.run(&.{ "whoami", "--registry", "http://example.com", "--config-dir", conf });
    rep.check("a plain-http registry that is not loopback is refused", r.code == 1 and h.contains(r.stderr, "plain http only to 127.0.0.1"), r.stderr);
    r = try m.run(&.{ "whoami", "--registry", "staging", "--config-dir", conf });
    rep.check("an unknown registry name is refused", r.code == 1 and h.contains(r.stderr, "a registry is prod, gamma, beta, or a URL"), r.stderr);

    {
        const url = try serveConfig(a,
            \\{"index_version":1,"index_versions":[1,2],"stage":"beta","api_url":"http://registry.example/api/v1","api_v2_url":"https://registry.example/api/v2","channel_url":"https://conda.example/","min_cli_version":"0.0.1"}
        );
        r = try m.run(&.{ "whoami", "--registry", url, "--config-dir", conf });
        rep.check("a config.json that names a non-loopback http URL is refused", r.code == 1 and h.contains(r.stderr, "plain http only to a loopback host"), r.stderr);
    }

    // A registry that serves index version 1 only has no namespaced packages: refused, naming it.
    for ([_][]const u8{
        \\{"index_version":1,"stage":"beta","api_url":"https://registry.example/api/v1","channel_url":"https://conda.example/","min_cli_version":"0.0.1"}
        ,
        \\{"index_version":1,"index_versions":[1],"stage":"beta","api_url":"https://registry.example/api/v1","channel_url":"https://conda.example/","min_cli_version":"0.0.1"}
        ,
    }) |body| {
        const url = try serveConfig(a, body);
        r = try m.run(&.{ "whoami", "--registry", url, "--config-dir", conf });
        const want = try std.fmt.allocPrint(a, "{s}: the registry at {s} serves no namespaced packages (index version 2); it is older than this mopm\n", .{ url, url });
        rep.check("a registry whose config.json lacks index version 2 is refused, naming the registry", r.code == 1 and h.contains(r.stderr, want), r.stderr);
    }

    r = try m.run(&whoami_args);
    rep.check("whoami before login says so", r.code == 1 and h.contains(r.stderr, "not logged in to beta; run 'mopm login'"), r.stderr);

    // Login, approved on the fake's approval page.
    var token: []const u8 = "";
    var path: []const u8 = "";
    {
        var login = try startLogin(a, m, &flags);
        const code = codeIn(login.first);
        rep.check("login prints a code to enter", code != null, login.first);
        if (code) |cd| {
            const body = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"e2e-user\"}}", .{cd});
            _ = try fake.control(a, "/device", body);
        }
        const rest = try finishLogin(a, &login.child);
        const out = try std.mem.concat(a, u8, &.{ login.first, "\n", rest.stdout });
        rep.check("an approved login succeeds", rest.code == 0 and h.contains(out, "Logged in to beta as e2e-user; your namespace is e2e-user.\n"), rest.stderr);
        // The stage has no central sign-in, so the sign_in the client sends is ignored: GitHub's page, and no link step.
        const github_page = try std.fmt.allocPrint(a, "open {s}/device and enter the code ", .{fake.base});
        rep.check("with central sign-in off the login is GitHub's flow, with no link step", h.contains(login.first, github_page) and !h.contains(out, "Now link"), out);
        path = try h.join(a, &.{ conf, "credentials.json" });
        const exists = if (std.fs.cwd().access(path, .{})) true else |_| false;
        rep.check("the token file exists", exists, path);
        if (exists) {
            const st = try std.fs.cwd().statFile(path);
            rep.check("the token file is mode 0600", st.mode & 0o777 == 0o600, "wrong mode");
            const creds = try h.parseJson(a, try h.readFile(a, path));
            const entry = creds.object.get(api).?;
            token = h.jsonString(entry, "token") orelse "";
            rep.check("the token is a token", std.mem.startsWith(u8, token, "mopm_"), token);
            rep.check("the token is never printed", !h.contains(out, token) and !h.contains(rest.stderr, token), "printed");
            const ns = h.jsonString(entry, "namespace") orelse "";
            rep.check("the login stores the user namespace", std.mem.eql(u8, ns, "e2e-user"), ns);
        }
    }

    r = try m.run(&whoami_args);
    rep.check("whoami names the account", r.code == 0 and hasWhoami(r.stdout), r.stdout);
    rep.check("whoami lists the user namespace with its kind and role", r.code == 0 and h.contains(r.stdout, "namespaces:\n  - namespace: e2e-user\n    kind: user\n    role: owner\n"), r.stdout);

    // A session lives 30 days: past that the registry refuses it, and mopm
    // prints the contract's message, hint and request id.
    _ = try fake.control(a, "/clock", "{\"advance_seconds\":2678400}");
    r = try m.run(&whoami_args);
    rep.check("an expired token is reported with hint and request id", r.code == 1 and h.contains(r.stderr, "The token expired at") and
        h.contains(r.stderr, "hint: Create a new token.") and h.contains(r.stderr, "request id: fake-"), r.stderr);

    r = try m.run(&logout_args);
    {
        const creds = try h.parseJson(a, try h.readFile(a, path));
        rep.check("logout removes the token", r.code == 0 and h.contains(r.stdout, "Logged out of beta.") and creds.object.get(api) == null, r.stdout);
    }
    r = try m.run(&logout_args);
    rep.check("a second logout says there is nothing to remove", r.code == 0 and h.contains(r.stdout, "Not logged in to beta."), r.stdout);

    // Login, denied.
    {
        var login = try startLogin(a, m, &flags);
        if (codeIn(login.first)) |cd| {
            const body = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"deny\"}}", .{cd});
            _ = try fake.control(a, "/device", body);
        }
        const rest = try finishLogin(a, &login.child);
        rep.check("a denied login fails and says so", rest.code == 1 and h.contains(rest.stderr, "the login was denied"), rest.stderr);
    }

    try rep.finish();
}

/// The code after "and enter " at the end of the link step's line, or null.
fn linkCodeIn(line: []const u8) ?[]const u8 {
    const prefix = "Now link your GitHub account: open ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const marker = " and enter ";
    const at = std.mem.lastIndexOf(u8, line, marker) orelse return null;
    const code = std.mem.trimRight(u8, line[at + marker.len ..], "\r");
    return if (code.len == 0) null else code;
}

/// Answers the person's decision on the login service's approval page for the code of `first`.
fn decidePerson(a: Allocator, fake: *h.Fake, first: []const u8, decision: []const u8, person: []const u8) !void {
    const cd = codeIn(first) orelse return;
    const body = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"{s}\",\"person\":\"{s}\"}}", .{ cd, decision, person });
    _ = try fake.control(a, "/device", body);
}

test "mopm login through the login service: the link step, a linked person, and each denial reason, against the fake registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var rep = h.Report{};
    const mopm_exe = try h.toolPath(a, "MOPM");
    const fake_exe = try h.toolPath(a, "MOPM_FAKE_REGISTRY");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const work = try h.tmpPath(a, &tmp);
    const conf = try h.join(a, &.{ work, "conf" });

    h.stage = "starting the fake registry";
    var fake = try h.Fake.start(a, fake_exe, try h.join(a, &.{ work, "fake" }));
    defer fake.close();
    const m = Mopm{ .a = a, .exe = mopm_exe, .env = try h.environ(a) };
    const flags = [_][]const u8{ "--registry", fake.base, "--config-dir", conf };
    _ = try fake.control(a, "/central", "{\"sign_in\":true}");
    const service_page = try std.fmt.allocPrint(a, "open {s}/login-service/device and enter the code ", .{fake.base});

    // A person with no link: the login service's page, then the link step on GitHub's page, then the login.
    {
        var login = try startLogin(a, m, &flags);
        rep.check("the login starts on the login service's page", h.contains(login.first, service_page), login.first);
        try decidePerson(a, &fake, login.first, "approve", "person-1");
        const second = try h.readLine(a, login.child.stdout.?);
        const want = try std.fmt.allocPrint(a, "Now link your GitHub account: open {s}/device and enter ", .{fake.base});
        rep.check("an unlinked person is shown the link step", std.mem.startsWith(u8, second, want), second);
        if (linkCodeIn(second)) |cd| {
            const body = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"linked-user\"}}", .{cd});
            _ = try fake.control(a, "/device", body);
        }
        const rest = try finishLogin(a, &login.child);
        rep.check("the link step ends in a login as the linked GitHub account", rest.code == 0 and h.contains(rest.stdout, "Logged in to beta as linked-user; your namespace is linked-user.\n"), rest.stderr);
    }

    // The same person again: linked, so no link step.
    {
        var login = try startLogin(a, m, &flags);
        try decidePerson(a, &fake, login.first, "approve", "person-1");
        const rest = try finishLogin(a, &login.child);
        rep.check("a linked person logs in with no link step", rest.code == 0 and !h.contains(rest.stdout, "Now link") and
            h.contains(rest.stdout, "Logged in to beta as linked-user; your namespace is linked-user.\n"), rest.stdout);
    }

    // Denied at the login service.
    {
        var login = try startLogin(a, m, &flags);
        try decidePerson(a, &fake, login.first, "deny", "person-1");
        const rest = try finishLogin(a, &login.child);
        rep.check("login_denied says the login was denied at the login service", rest.code == 1 and
            std.mem.eql(u8, rest.stderr, "mopm: the login was denied at the login service\n"), rest.stderr);
    }

    // The login service fails after the approval is redeemed.
    {
        _ = try fake.control(a, "/login_service", "{\"fail_after_redemption\":true}");
        var login = try startLogin(a, m, &flags);
        try decidePerson(a, &fake, login.first, "approve", "person-1");
        const rest = try finishLogin(a, &login.child);
        _ = try fake.control(a, "/login_service", "{\"fail_after_redemption\":false}");
        rep.check("login_unavailable says to run mopm login again", rest.code == 1 and
            std.mem.eql(u8, rest.stderr, "mopm: the login service could not finish the login after it was approved; run 'mopm login' again\n"), rest.stderr);
    }

    // Another person links a GitHub account that is linked already.
    {
        var login = try startLogin(a, m, &flags);
        try decidePerson(a, &fake, login.first, "approve", "person-2");
        const second = try h.readLine(a, login.child.stdout.?);
        if (linkCodeIn(second)) |cd| {
            const body = try std.fmt.allocPrint(a, "{{\"user_code\":\"{s}\",\"decision\":\"approve\",\"handle\":\"linked-user\"}}", .{cd});
            _ = try fake.control(a, "/device", body);
        }
        const rest = try finishLogin(a, &login.child);
        rep.check("github_linked_elsewhere says the GitHub account is linked to another person", rest.code == 1 and
            std.mem.eql(u8, rest.stderr, "mopm: that GitHub account is already linked to another person; run 'mopm login' again and link a GitHub account of your own\n"), rest.stderr);
    }

    try rep.finish();
}

/// The generic rendering of GET /me names the account: a line `handle: e2e-user` and a line `github_id: <digits>`.
fn hasWhoami(text: []const u8) bool {
    if (!h.hasLine(text, "handle: e2e-user")) return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const pre = "github_id: ";
        if (!std.mem.startsWith(u8, line, pre)) continue;
        const digits = line[pre.len..];
        if (digits.len == 0) continue;
        var all_digits = true;
        for (digits) |ch| {
            if (ch < '0' or ch > '9') all_digits = false;
        }
        if (all_digits) return true;
    }
    return false;
}
