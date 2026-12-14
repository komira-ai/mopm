//! End to end: runs the built `web-login` Lambda `bootstrap` against a fake Lambda runtime API, a fake DynamoDB, a fake
//! Secrets Manager and a GitHub stand-in, all one server on loopback, and sends it API Gateway v2 (payload format 2.0)
//! events one at a time, holding each response it posts back.
//!
//! The bootstrap's HTTPS calls to GitHub reach the stand-in through `tls_front` (`mopm_testing`, in $TLS_FRONT): the test
//! starts the bootstrap with `--github-origin https://127.0.0.1:<port>`, the front's address, and the front passes the
//! decrypted bytes to this server. The front's certificate is for 127.0.0.1 and is issued by the test CA below, which
//! `SSL_CERT_FILE` names as the system's only root: the bootstrap's client checks it as it checks GitHub's own.
//!
//! What it proves: the binary starts as a custom runtime with only `AWS_LAMBDA_FUNCTION_NAME` of its own configuration;
//! reads the stage's settings (DynamoDB GetItem of `stage_settings` in `mopm-e2e-config`) and the secrets
//! `mopm/e2e/edge-origin` and `mopm/e2e/github-oauth` (Secrets Manager) through the AWS SDK; builds its HTTPS client from
//! the system's roots (the farm has none); without the flag, sends a start to GitHub itself; with it, sends a start to the
//! stand-in and stores the login (PutItem into `mopm-e2e-web_logins`), and on the callback takes the login (one conditional
//! UpdateItem), exchanges the code with the client secret and the PKCE verifier, reads `GET /user` with the token, and
//! writes the `users`, `namespaces` and `tokens` rows and the revocation of the browser's earlier session, in that order,
//! before it answers with the session cookie. A callback whose state does not match, a callback replayed, and an account
//! without two-factor authentication are refused with the codes the site shows. What it catches: a binary that does not
//! start (a missing symbol, the wrong glibc, no roots), a change of the runtime protocol, of the SDK's wire or of GitHub's
//! requests, a row written differently or in another order, a secret in a response or a log line, and a changed answer.
//!
//! The build gives it the executables in $BOOTSTRAP and $TLS_FRONT. No network but loopback; no timer: it waits for each
//! response post (or for the bootstrap to end, or for a call the server does not expect).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const start_path = "/api/v2/auth/web/start";
const callback_path = "/api/v2/auth/web/callback";

/// The item `stage_settings` of `mopm-e2e-config`, as DynamoDB's GetItem answers it.
const settings_answer =
    \\{"Item":{"key":{"S":"stage_settings"},"redirect_uri":{"S":"https://mopm.test/api/v2/auth/web/callback"},
    \\"site_origin":{"S":"https://mopm.test"},"require_2fa":{"BOOL":true},"e2b_template_id":{"S":"tpl-e2e"},
    \\"e2b_domain":{"S":"e2b.test"},"sandbox_timeout_s":{"N":"1800"}}}
;

const edge_value = "e2e-edge-origin-value";
const edge_answer = "{\"Name\":\"mopm/e2e/edge-origin\",\"SecretString\":\"" ++ edge_value ++ "\"}";

const client_id = "Ov23liE2eClient00";
const client_secret = "e2e-client-secret-value";
const oauth_answer =
    "{\"Name\":\"mopm/e2e/github-oauth\",\"SecretString\":\"{\\\"client_id\\\":\\\"" ++ client_id ++
    "\\\",\\\"client_secret\\\":\\\"" ++ client_secret ++ "\\\"}\"}";

/// The stage's redirect URI, form-encoded as the authorize URL and the token request carry it.
const redirect_uri_form = "https%3A%2F%2Fmopm.test%2Fapi%2Fv2%2Fauth%2Fweb%2Fcallback";
/// What the function must send GitHub's authorize page, after the origin, as far as it is fixed (the state and the
/// challenge are random).
const authorize_prefix = "/login/oauth/authorize?client_id=" ++ client_id ++ "&redirect_uri=" ++ redirect_uri_form ++ "&scope=read%3Auser&state=";
const cookie_prefix = "\"cookies\":[\"__Host-mopm_login=";
const cookie_suffix = "; Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=600\"]";
const clear_login_cookie = "__Host-mopm_login=; Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=0";

/// The code GitHub hands the browser, and the token it gives for it.
const code = "e2e-code-value";
const access_token = "gho_e2eAccessTokenValue0001";
const token_answer = "{\"access_token\":\"" ++ access_token ++ "\",\"token_type\":\"bearer\",\"scope\":\"read:user\"}";
/// The account `GET /user` answers: the one of service/lambda/fn_web_login/tests/fixtures/device_login_rows.json.
const user_with_2fa = "{\"id\":4242,\"login\":\"Alice-Dev\",\"two_factor_authentication\":true}";
const user_without_2fa = "{\"id\":4242,\"login\":\"Alice-Dev\",\"two_factor_authentication\":false}";
/// A session the browser holds from an earlier sign-in: a successful callback revokes it.
const old_session = "mopm_" ++ "a" ** 40;

/// The cold start's calls, in order, before the first poll of the runtime API.
const cold_start_calls = "DynamoDB GetItem mopm-e2e-config\nSecrets mopm/e2e/edge-origin\nSecrets mopm/e2e/github-oauth\n";

const condition_failed =
    \\{"__type":"com.amazonaws.dynamodb.v20120810#ConditionalCheckFailedException","message":"The conditional request failed"}
;

/// A test CA (EC P-256), the only root the function trusts: the same certificate as service/lambda/aws/tests/fixtures/ca.pem,
/// which issued the TLS front's certificate for 127.0.0.1.
const ca_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBkDCCATagAwIBAgIUZ7Iw9vJth7uNDy0gG5x69KiP3MowCgYIKoZIzj0EAwIw
    \\JTEjMCEGA1UEAwwabW9wbV9hd3MgdGVzdCBDQSAodHJ1c3RlZCkwIBcNMjYxMTIw
    \\MDYwNTU4WhgPMjEyNjEwMjcwNjA1NThaMCUxIzAhBgNVBAMMGm1vcG1fYXdzIHRl
    \\c3QgQ0EgKHRydXN0ZWQpMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqM9flkpN
    \\U0quSYc/G7Z7PtCKIwUfFbXO1xgyaXZShpTCS5+Ic8Ry6qRqdLqHvNYEHLoCudg/
    \\t7X1W/eTnbrutqNCMEAwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYw
    \\HQYDVR0OBBYEFA97prBeIvXwLGGnIVDfS8TFROCyMAoGCCqGSM49BAMCA0gAMEUC
    \\IQD8D3pp5F9xK4izr7fFv4ZmOsR0zUhSVDAA0akzXvgVNQIgXIpUEmooeJJfbsdO
    \\GXE5niGCIBmGZK5eBQMaiK1MjuM=
    \\-----END CERTIFICATE-----
    \\
;

/// One call the server answered for the bootstrap (not the runtime API's): `what` is `DynamoDB <operation> <table>`,
/// `Secrets <secret id>` or `GitHub <method> <path>`; `head` is the request's head and `body` its body.
const Call = struct { what: []const u8, head: []const u8, body: []const u8 };

/// A `web_logins` row the bootstrap stored: the PutItem's `Item`, and whether a consume took it.
const Login = struct { item: Value, consumed: bool = false };

/// One bootstrap and its server. Connection threads hold it after the test is done with it, so it is never freed: each
/// thread ends on its own once the bootstrap is gone.
const Run = struct {
    gpa: Allocator,
    mu: std.Thread.Mutex = .{},
    /// Signalled on each change the test waits for: a response posted, an unexpected call, the bootstrap's exit.
    changed: std.Thread.Condition = .{},
    /// The event the next poll of the runtime API takes, and its request id.
    pending: ?[]const u8 = null,
    pending_id: []const u8 = "",
    sent: usize = 0,
    /// The response bodies posted, in order: the n-th is `req-<n>`'s.
    responses: std.ArrayListUnmanaged([]const u8) = .{},
    calls: std.ArrayListUnmanaged(Call) = .{},
    logins: std.StringHashMapUnmanaged(Login) = .{},
    /// `GET /user`'s answer.
    user_answer: []const u8,
    other: ?[]const u8 = null,
    exited: bool = false,
    closing: bool = false,
    /// `end` ran: the bootstrap is reaped and the front stopped.
    ended: bool = false,
    stdout: std.ArrayListUnmanaged(u8) = .{},
    stderr: std.ArrayListUnmanaged(u8) = .{},
    child: std.process.Child = undefined,
    front: ?std.process.Child = null,
    watchers: [2]std.Thread = undefined,
    tmp: std.testing.TmpDir = undefined,
    /// `https://127.0.0.1:<port>`: the front's address, when the bootstrap was given `--github-origin`.
    origin: []const u8 = "https://github.com",
};

fn drainInto(run: *Run, file: std.fs.File, into: *std.ArrayListUnmanaged(u8)) void {
    var tmp: [1024]u8 = undefined;
    while (true) {
        const n = file.read(&tmp) catch break;
        if (n == 0) break;
        run.mu.lock();
        into.appendSlice(run.gpa, tmp[0..n]) catch {};
        run.mu.unlock();
    }
}

/// Drains the bootstrap's stdout until EOF, which is the process ending, then wakes the test, so that it fails at once on a
/// bootstrap that dies instead of waiting on a clock.
fn watchStdout(run: *Run, file: std.fs.File) void {
    drainInto(run, file, &run.stdout);
    run.mu.lock();
    run.exited = true;
    run.changed.broadcast();
    run.mu.unlock();
}

fn watchStderr(run: *Run, file: std.fs.File) void {
    drainInto(run, file, &run.stderr);
}

fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(l[0..colon], name)) return std.mem.trim(u8, l[colon + 1 ..], " ");
    }
    return null;
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn reply(run: *Run, stream: std.net.Stream, status: []const u8, content_type: []const u8, body: []const u8) !void {
    const out = try std.fmt.allocPrint(run.gpa, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, content_type, body.len, body });
    try stream.writeAll(out);
}

fn unexpected(run: *Run, stream: std.net.Stream, what: []const u8) !void {
    run.mu.lock();
    if (run.other == null) run.other = what;
    run.changed.broadcast();
    run.mu.unlock();
    try stream.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
}

/// Holds a request open until the peer goes away (the test kills the bootstrap).
fn hold(stream: std.net.Stream) void {
    var drain: [256]u8 = undefined;
    while ((stream.read(&drain) catch 0) != 0) {}
}

fn field(v: ?Value, key: []const u8) ?Value {
    const o = v orelse return null;
    return switch (o) {
        .object => |m| m.get(key),
        else => null,
    };
}

fn str(v: ?Value) ?[]const u8 {
    const s = v orelse return null;
    return switch (s) {
        .string => |x| x,
        else => null,
    };
}

/// A DynamoDB attribute of `item`: `{"<name>":{"<kind>":"<value>"}}`.
fn attr(item: ?Value, name: []const u8, kind: []const u8) ?[]const u8 {
    return str(field(field(item, name), kind));
}

/// Whether two JSON values are the same, members of an object in any order.
fn jsonEql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .object => |ao| {
            if (ao.count() != b.object.count()) return false;
            var it = ao.iterator();
            while (it.next()) |e| {
                const bv = b.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEql(e.value_ptr.*, bv)) return false;
            }
            return true;
        },
        .array => |aa| {
            if (aa.items.len != b.array.items.len) return false;
            for (aa.items, b.array.items) |x, y| {
                if (!jsonEql(x, y)) return false;
            }
            return true;
        },
        .string => |x| return std.mem.eql(u8, x, b.string),
        .number_string => |x| return std.mem.eql(u8, x, b.number_string),
        .integer => |x| return x == b.integer,
        .float => |x| return x == b.float,
        .bool => |x| return x == b.bool,
        .null => return true,
    }
}

fn parse(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

/// The answer to a DynamoDB call. `web_logins` keeps its rows: a consume (the conditional UpdateItem) answers the row as
/// written, with `consumed_at`, once, while it is not expired; after that, or for an unknown row, the condition fails.
fn dynamo(run: *Run, stream: std.net.Stream, op: []const u8, table: []const u8, req: Value) !void {
    const json10 = "application/x-amz-json-1.0";
    const is = std.mem.eql;
    if (is(u8, op, "GetItem") and is(u8, table, "mopm-e2e-config")) return reply(run, stream, "200 OK", json10, settings_answer);
    // No account is stored before: the sign-in makes it.
    if (is(u8, op, "GetItem") and is(u8, table, "mopm-e2e-users")) return reply(run, stream, "200 OK", json10, "{}");
    if (is(u8, op, "PutItem") and is(u8, table, "mopm-e2e-web_logins")) {
        const id = attr(field(req, "Item"), "id", "S") orelse return unexpected(run, stream, "a web_logins row without an id");
        run.mu.lock();
        defer run.mu.unlock();
        try run.logins.put(run.gpa, id, .{ .item = field(req, "Item").? });
        return reply(run, stream, "200 OK", json10, "{}");
    }
    if (is(u8, op, "UpdateItem") and is(u8, table, "mopm-e2e-web_logins")) {
        const id = attr(field(req, "Key"), "id", "S") orelse return unexpected(run, stream, "a consume without an id");
        const values = field(req, "ExpressionAttributeValues");
        const at = attr(values, ":at", "S") orelse return unexpected(run, stream, "a consume without :at");
        const now = try std.fmt.parseInt(i64, attr(values, ":now", "N") orelse "", 10);
        run.mu.lock();
        defer run.mu.unlock();
        const row = run.logins.getPtr(id) orelse return reply(run, stream, "400 Bad Request", json10, condition_failed);
        const expires = try std.fmt.parseInt(i64, attr(row.item, "expires_at", "N") orelse "", 10);
        if (row.consumed or expires <= now) return reply(run, stream, "400 Bad Request", json10, condition_failed);
        row.consumed = true;
        var item = try row.item.object.clone();
        var consumed_at = std.json.ObjectMap.init(run.gpa);
        try consumed_at.put("S", .{ .string = at });
        try item.put("consumed_at", .{ .object = consumed_at });
        const body = try std.json.stringifyAlloc(run.gpa, .{ .Attributes = Value{ .object = item } }, .{});
        return reply(run, stream, "200 OK", json10, body);
    }
    // The rows of a sign-in, and the revocation of the browser's earlier session: written, and kept in `calls`.
    if (is(u8, op, "PutItem") and (is(u8, table, "mopm-e2e-users") or is(u8, table, "mopm-e2e-namespaces") or is(u8, table, "mopm-e2e-tokens")))
        return reply(run, stream, "200 OK", json10, "{}");
    if (is(u8, op, "UpdateItem") and is(u8, table, "mopm-e2e-tokens")) return reply(run, stream, "200 OK", json10, "{}");
    return unexpected(run, stream, try std.fmt.allocPrint(run.gpa, "DynamoDB {s} {s}", .{ op, table }));
}

/// GitHub's two calls, as the stand-in answers them: the token for the code, and the account for the token.
fn github(run: *Run, stream: std.net.Stream, method: []const u8, path: []const u8) !void {
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/login/oauth/access_token"))
        return reply(run, stream, "200 OK", "application/json; charset=utf-8", token_answer);
    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/user"))
        return reply(run, stream, "200 OK", "application/json; charset=utf-8", run.user_answer);
    return unexpected(run, stream, try std.fmt.allocPrint(run.gpa, "GitHub {s} {s}", .{ method, path }));
}

fn record(run: *Run, what: []const u8, head: []const u8, body: []const u8) !void {
    run.mu.lock();
    defer run.mu.unlock();
    try run.calls.append(run.gpa, .{ .what = what, .head = head, .body = body });
}

fn serve(run: *Run, stream: std.net.Stream) !void {
    const gpa = run.gpa;
    var buf = std.ArrayList(u8).init(gpa);
    while (true) {
        var head_end: usize = 0;
        while (true) {
            if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |i| {
                head_end = i + 4;
                break;
            }
            var tmp: [4096]u8 = undefined;
            const n = try stream.read(&tmp);
            if (n == 0) return;
            try buf.appendSlice(tmp[0..n]);
        }
        const head = try gpa.dupe(u8, buf.items[0..head_end]);
        const cl: usize = if (headerValue(head, "content-length")) |v| try std.fmt.parseInt(usize, v, 10) else 0;
        while (buf.items.len < head_end + cl) {
            var tmp: [4096]u8 = undefined;
            const n = try stream.read(&tmp);
            if (n == 0) return;
            try buf.appendSlice(tmp[0..n]);
        }
        const body = try gpa.dupe(u8, buf.items[head_end .. head_end + cl]);
        try buf.replaceRange(0, head_end + cl, &.{});

        var rl = std.mem.splitScalar(u8, head[0..std.mem.indexOf(u8, head, "\r\n").?], ' ');
        const method = rl.next().?;
        const path = rl.next().?;
        const target = headerValue(head, "x-amz-target") orelse "";
        const runtime = "/2018-06-01/runtime/invocation/";

        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, runtime ++ "next")) {
            run.mu.lock();
            while (run.pending == null and !run.closing) run.changed.wait(&run.mu);
            if (run.closing) {
                run.mu.unlock();
                return hold(stream);
            }
            const event = run.pending.?;
            const id = run.pending_id;
            run.pending = null;
            run.mu.unlock();
            const out = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Lambda-Runtime-Aws-Request-Id: {s}\r\n" ++
                "Lambda-Runtime-Deadline-Ms: 32503680000000\r\n" ++
                "Lambda-Runtime-Invoked-Function-Arn: arn:aws:lambda:us-east-1:" ++ "0" ** 12 ++ ":function:mopm-e2e-web-login\r\n" ++
                "Lambda-Runtime-Trace-Id: Root=1-00000000-000000000000000000000000\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}", .{ id, event.len, event });
            try stream.writeAll(out);
        } else if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, runtime) and std.mem.endsWith(u8, path, "/response")) {
            run.mu.lock();
            const expected = try std.fmt.allocPrint(gpa, "{s}req-{d}/response", .{ runtime, run.responses.items.len + 1 });
            if (std.mem.eql(u8, path, expected)) {
                try run.responses.append(gpa, body);
                run.changed.broadcast();
                run.mu.unlock();
                try stream.writeAll("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\n\r\n");
            } else {
                run.mu.unlock();
                try unexpected(run, stream, try std.fmt.allocPrint(gpa, "a response to {s}", .{path}));
            }
        } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/") and std.mem.startsWith(u8, target, "DynamoDB_20120810.")) {
            const req = try parse(gpa, body);
            const op = target["DynamoDB_20120810.".len..];
            const table = str(field(req, "TableName")) orelse "";
            try record(run, try std.fmt.allocPrint(gpa, "DynamoDB {s} {s}", .{ op, table }), head, body);
            try dynamo(run, stream, op, table, req);
        } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/") and std.mem.eql(u8, target, "secretsmanager.GetSecretValue")) {
            const id = str(field(try parse(gpa, body), "SecretId")) orelse "";
            try record(run, try std.fmt.allocPrint(gpa, "Secrets {s}", .{id}), head, body);
            if (std.mem.eql(u8, id, "mopm/e2e/edge-origin")) {
                try reply(run, stream, "200 OK", "application/x-amz-json-1.1", edge_answer);
            } else if (std.mem.eql(u8, id, "mopm/e2e/github-oauth")) {
                try reply(run, stream, "200 OK", "application/x-amz-json-1.1", oauth_answer);
            } else {
                try unexpected(run, stream, try std.fmt.allocPrint(gpa, "GetSecretValue: {s}", .{body}));
            }
        } else if (std.mem.eql(u8, path, "/login/oauth/access_token") or std.mem.eql(u8, path, "/user")) {
            try record(run, try std.fmt.allocPrint(gpa, "GitHub {s} {s}", .{ method, path }), head, body);
            try github(run, stream, method, path);
        } else {
            try unexpected(run, stream, try std.fmt.allocPrint(gpa, "{s} {s} {s}", .{ method, path, target }));
        }
    }
}

fn connThread(run: *Run, stream: std.net.Stream) void {
    defer stream.close();
    serve(run, stream) catch {};
}

fn acceptLoop(run: *Run, server: *std.net.Server) void {
    while (true) {
        const c = server.accept() catch return;
        const t = std.Thread.spawn(.{}, connThread, .{ run, c.stream }) catch return;
        t.detach();
    }
}

const Options = struct {
    /// Start the bootstrap with `--github-origin`, the TLS front before this server.
    github_stand_in: bool,
    user_answer: []const u8 = user_with_2fa,
};

/// Starts the server, the front (with `github_stand_in`) and the bootstrap. Its memory, like its server, lives until the
/// test binary ends (see `Run`).
fn begin(opts: Options) !*Run {
    const tsa = try std.heap.page_allocator.create(std.heap.ThreadSafeAllocator);
    const arena = try std.heap.page_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    tsa.* = .{ .child_allocator = arena.allocator() };
    const a = tsa.allocator();
    const run = try a.create(Run);
    run.* = .{ .gpa = a, .user_answer = opts.user_answer };

    const exe = try std.process.getEnvVarOwned(a, "BOOTSTRAP");
    // The test CA is the function's only root certificate: SSL_CERT_FILE names it, and nothing else is read.
    run.tmp = std.testing.tmpDir(.{});
    {
        const f = try run.tmp.dir.createFile("ca.pem", .{});
        defer f.close();
        try f.writeAll(ca_pem);
    }
    const dir = try run.tmp.dir.realpathAlloc(a, ".");
    const ca_path = try std.fs.path.join(a, &.{ dir, "ca.pem" });
    const absent = try std.fs.path.join(a, &.{ dir, "absent" });

    const server = try a.create(std.net.Server);
    server.* = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    const port = server.listen_address.getPort();
    (try std.Thread.spawn(.{}, acceptLoop, .{ run, server })).detach();

    var argv = std.ArrayList([]const u8).init(a);
    try argv.append(exe);
    if (opts.github_stand_in) {
        const front_exe = try std.process.getEnvVarOwned(a, "TLS_FRONT");
        const to = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port});
        run.front = std.process.Child.init(try a.dupe([]const u8, &.{ front_exe, "--to", to }), a);
        const front = &run.front.?;
        front.stdin_behavior = .Pipe;
        front.stdout_behavior = .Pipe;
        front.stderr_behavior = .Inherit;
        try front.spawn();
        // Its one line on stdout: where it listens, once it does.
        const line = try front.stdout.?.reader().readUntilDelimiterAlloc(a, '\n', 64);
        run.origin = try std.fmt.allocPrint(a, "https://{s}", .{line});
        try argv.appendSlice(&.{ "--github-origin", run.origin });
    }

    // The function's whole environment: its name, the runtime API, the SDK's endpoint, credentials and region, no config
    // file, no instance metadata, and the roots. Nothing is inherited.
    const env = try a.create(std.process.EnvMap);
    env.* = std.process.EnvMap.init(a);
    try env.put("AWS_LAMBDA_RUNTIME_API", try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port}));
    try env.put("AWS_LAMBDA_FUNCTION_NAME", "mopm-e2e-web-login");
    try env.put("AWS_LAMBDA_FUNCTION_VERSION", "$LATEST");
    try env.put("AWS_LAMBDA_FUNCTION_MEMORY_SIZE", "128");
    try env.put("AWS_LAMBDA_LOG_GROUP_NAME", "/aws/lambda/mopm-e2e-web-login");
    try env.put("AWS_LAMBDA_LOG_STREAM_NAME", "stream");
    try env.put("AWS_REGION", "us-east-1");
    try env.put("AWS_ENDPOINT_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port}));
    try env.put("AWS_ACCESS_KEY_ID", "AKIDE2ETEST");
    try env.put("AWS_SECRET_ACCESS_KEY", "e2e-test-secret-access-key");
    try env.put("AWS_CONFIG_FILE", absent);
    try env.put("AWS_SHARED_CREDENTIALS_FILE", absent);
    try env.put("AWS_EC2_METADATA_DISABLED", "true");
    try env.put("HOME", dir);
    try env.put("SSL_CERT_FILE", ca_path);

    run.child = std.process.Child.init(argv.items, a);
    run.child.env_map = env;
    run.child.stdout_behavior = .Pipe;
    run.child.stderr_behavior = .Pipe;
    try run.child.spawn();
    run.watchers[0] = try std.Thread.spawn(.{}, watchStdout, .{ run, run.child.stdout.? });
    run.watchers[1] = try std.Thread.spawn(.{}, watchStderr, .{ run, run.child.stderr.? });
    return run;
}

/// Ends the bootstrap and the front, and waits for the bootstrap's output to be read whole. Kill with the pid still
/// unreaped (child.wait reaps it after the joins).
fn end(run: *Run) void {
    if (run.ended) return;
    run.ended = true;
    run.mu.lock();
    run.closing = true;
    run.changed.broadcast();
    run.mu.unlock();
    std.posix.kill(run.child.id, std.posix.SIG.KILL) catch {};
    run.watchers[0].join();
    run.watchers[1].join();
    _ = run.child.wait() catch {};
    if (run.front) |*front| _ = front.kill() catch {};
    run.tmp.cleanup();
}

/// Hands the bootstrap one event, `GET <path>?<query>` with `cookies`, and returns the response it posts, parsed. Waits
/// for a progress event, not for a clock: the response post, an unexpected call, or the bootstrap ending.
fn invoke(run: *Run, path: []const u8, query: []const u8, cookies: []const []const u8) !Value {
    const a = run.gpa;
    var jar = std.ArrayList(u8).init(a);
    for (cookies, 0..) |c, i| try jar.writer().print("{s}\"{s}\"", .{ if (i == 0) "" else ",", c });
    run.mu.lock();
    defer run.mu.unlock();
    run.sent += 1;
    const id = try std.fmt.allocPrint(a, "req-{d}", .{run.sent});
    run.pending_id = id;
    run.pending = try std.fmt.allocPrint(a,
        \\{{"version":"2.0","routeKey":"GET {[path]s}","rawPath":"{[path]s}","rawQueryString":"{[query]s}","cookies":[{[jar]s}],
        \\"headers":{{"host":"api.mopm.test","x-mopm-edge":"{[edge]s}","sec-fetch-mode":"navigate","sec-fetch-dest":"document","sec-fetch-site":"none"}},
        \\"requestContext":{{"accountId":"example","apiId":"api","domainName":"api.mopm.test","domainPrefix":"api",
        \\"http":{{"method":"GET","path":"{[path]s}","protocol":"HTTP/1.1","sourceIp":"192.0.2.1","userAgent":"test"}},
        \\"requestId":"{[id]s}","routeKey":"GET {[path]s}","stage":"$default","time":"01/Dec/2026:00:00:00 +0000","timeEpoch":1796083200000}},
        \\"isBase64Encoded":false}}
    , .{ .path = path, .query = query, .jar = jar.items, .edge = edge_value, .id = id });
    run.changed.broadcast();
    while (run.responses.items.len < run.sent and run.other == null and !run.exited) run.changed.wait(&run.mu);
    if (run.other) |o| {
        std.debug.print("unexpected call: {s}\n", .{o});
        return error.UnexpectedCall;
    }
    if (run.responses.items.len < run.sent) {
        std.debug.print("bootstrap posted no response to {s} (exited: {}); its output:\n{s}\n{s}\n", .{ id, run.exited, run.stdout.items, run.stderr.items });
        return error.NoResponse;
    }
    return parse(a, run.responses.items[run.sent - 1]);
}

/// The `what` of each call since `mark` (an index into `calls`), joined by newlines.
fn callsSince(run: *Run, mark: usize) ![]const u8 {
    run.mu.lock();
    defer run.mu.unlock();
    var out = std.ArrayList(u8).init(run.gpa);
    for (run.calls.items[mark..]) |c| try out.writer().print("{s}\n", .{c.what});
    return out.items;
}

fn callCount(run: *Run) usize {
    run.mu.lock();
    defer run.mu.unlock();
    return run.calls.items.len;
}

/// The first call named `what` since `mark`.
fn callNamed(run: *Run, mark: usize, what: []const u8) !Call {
    run.mu.lock();
    defer run.mu.unlock();
    for (run.calls.items[mark..]) |c| if (std.mem.eql(u8, c.what, what)) return c;
    std.debug.print("no call {s}\n", .{what});
    return error.NoSuchCall;
}

/// The value of query parameter `name` in `url` (the state and the challenge are base64url, so never percent-encoded).
fn queryParam(url: []const u8, name: []const u8) ?[]const u8 {
    const q = url[(std.mem.indexOfScalar(u8, url, '?') orelse return null) + 1 ..];
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

fn sha256Hex(a: Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn expectStatus(resp: Value, status: i64) !void {
    const got = field(resp, "statusCode") orelse return error.NoStatus;
    try std.testing.expect(got == .integer);
    try std.testing.expectEqual(status, got.integer);
}

fn header(resp: Value, name: []const u8) ![]const u8 {
    return str(field(field(resp, "headers"), name)) orelse {
        std.debug.print("no header {s}\n", .{name});
        return error.NoHeader;
    };
}

fn cookiesOf(resp: Value) ![]const Value {
    const c = field(resp, "cookies") orelse return &.{};
    try std.testing.expect(c == .array);
    return c.array.items;
}

/// A refused callback: a 303 to the site's tutorial page with `code`, the login cookie cleared, and no session.
fn expectRefused(resp: Value, failure: []const u8) !void {
    try expectStatus(resp, 303);
    const location = try std.fmt.allocPrint(std.testing.allocator, "https://mopm.test/tutorial?error={s}", .{failure});
    defer std.testing.allocator.free(location);
    try std.testing.expectEqualStrings(location, try header(resp, "location"));
    try std.testing.expectEqualStrings("no-referrer", try header(resp, "referrer-policy"));
    const cookies = try cookiesOf(resp);
    try std.testing.expectEqual(@as(usize, 1), cookies.len);
    try std.testing.expectEqualStrings(clear_login_cookie, str(cookies[0]) orelse "");
}

/// What a start hands the browser, and the row it stored.
const Started = struct { txn: []const u8, state: []const u8, verifier: []const u8 };

/// Sends a start, checks the redirect to the stand-in, the login cookie and the stored row (its id, state hash and PKCE
/// verifier are those of what the browser got), and returns them.
fn startLogin(run: *Run) !Started {
    const a = run.gpa;
    const mark = callCount(run);
    const resp = try invoke(run, start_path, "return_to=%2Ftutorial%2Fhello", &.{});
    // The start's one call, after the cold start's when this is the run's first event (the mark may precede them).
    const put_only = "DynamoDB PutItem mopm-e2e-web_logins\n";
    const calls = try callsSince(run, mark);
    if (!std.mem.eql(u8, calls, put_only) and !std.mem.eql(u8, calls, cold_start_calls ++ put_only)) {
        std.debug.print("calls of the start: {s}\n", .{calls});
        return error.StartCalls;
    }
    try expectStatus(resp, 302);
    const location = try header(resp, "location");
    const prefix = try std.mem.concat(a, u8, &.{ run.origin, authorize_prefix });
    try std.testing.expect(std.mem.startsWith(u8, location, prefix));
    const state = queryParam(location, "state") orelse return error.NoState;
    const challenge = queryParam(location, "code_challenge") orelse return error.NoChallenge;
    try std.testing.expectEqualStrings("S256", queryParam(location, "code_challenge_method") orelse "");
    try std.testing.expectEqualStrings("select_account", queryParam(location, "prompt") orelse "");

    const cookies = try cookiesOf(resp);
    try std.testing.expectEqual(@as(usize, 1), cookies.len);
    const cookie = str(cookies[0]) orelse "";
    const name = "__Host-mopm_login=";
    const attrs = "; Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=600";
    try std.testing.expect(std.mem.startsWith(u8, cookie, name) and std.mem.endsWith(u8, cookie, attrs));
    const txn = cookie[name.len .. cookie.len - attrs.len];

    const put = try parse(a, (try callNamed(run, mark, "DynamoDB PutItem mopm-e2e-web_logins")).body);
    const item = field(put, "Item");
    try std.testing.expectEqualStrings(try sha256Hex(a, txn), attr(item, "id", "S") orelse "");
    try std.testing.expectEqualStrings(try sha256Hex(a, state), attr(item, "state_hash", "S") orelse "");
    try std.testing.expectEqualStrings("/tutorial/hello", attr(item, "return_to", "S") orelse "");
    const verifier = attr(item, "code_verifier", "S") orelse return error.NoVerifier;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    var encoded: [43]u8 = undefined;
    try std.testing.expectEqualStrings(std.base64.url_safe_no_pad.Encoder.encode(&encoded, &digest), challenge);
    return .{ .txn = txn, .state = state, .verifier = verifier };
}

/// The function's log lines whose `fields.message` is `message`, by `fields` (the runtime's span beside them is not ours).
fn logFields(run: *Run, message: []const u8) ![]const Value {
    var out = std.ArrayList(Value).init(run.gpa);
    var lines = std.mem.splitScalar(u8, run.stdout.items, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        const v = parse(run.gpa, l) catch continue;
        if (std.mem.eql(u8, str(field(field(v, "fields"), "message")) orelse "", message)) try out.append(field(v, "fields").?);
    }
    return out.items;
}

fn expectLog(run: *Run, message: []const u8, expected: []const []const u8) !void {
    const got = try logFields(run, message);
    try std.testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        if (!jsonEql(try parse(run.gpa, e), g)) {
            std.debug.print("log line {s}, expected {s}\n", .{ try std.json.stringifyAlloc(run.gpa, g, .{}), e });
            return error.LogLine;
        }
    }
}

/// None of `logged` (what one response hands the browser: its state, its login cookie, its session) is in anything the
/// bootstrap wrote; none of `kept` (what the browser never gets) is there or in any response the bootstrap posted.
fn expectNoLeak(run: *Run, logged: []const []const u8, kept: []const []const u8) !void {
    for ([_][]const []const u8{ logged, kept }) |list| {
        for (list) |s| {
            if (contains(run.stdout.items, s) or contains(run.stderr.items, s)) {
                std.debug.print("the bootstrap wrote {s}\n", .{s});
                return error.Leak;
            }
        }
    }
    for (kept) |s| {
        for (run.responses.items) |r| {
            if (contains(r, s)) {
                std.debug.print("a response holds {s}\n", .{s});
                return error.Leak;
            }
        }
    }
}

test "bootstrap starts from settings and secrets, and answers one start event with the redirect to GitHub" {
    const run = try begin(.{ .github_stand_in = false });
    defer end(run);
    _ = try invoke(run, start_path, "return_to=%2Ftutorial%2Fhello", &.{});
    end(run);
    const posted = run.responses.items;
    try std.testing.expectEqual(@as(usize, 1), posted.len);
    const body = posted[0];
    try std.testing.expectEqualStrings(
        cold_start_calls ++ "DynamoDB PutItem mopm-e2e-web_logins\n",
        try callsSince(run, 0),
    );
    try std.testing.expect(contains(body, "\"statusCode\":302"));
    try std.testing.expect(contains(body, "\"location\":\"https://github.com" ++ authorize_prefix));
    try std.testing.expect(contains(body, cookie_prefix));
    try std.testing.expect(contains(body, cookie_suffix));
    try std.testing.expect(!contains(body, client_secret));
    // The login transaction was stored in the stage's web_logins table, with the return_to the request named.
    const put = (try callNamed(run, 0, "DynamoDB PutItem mopm-e2e-web_logins")).body;
    try std.testing.expect(contains(put, "\"TableName\":\"mopm-e2e-web_logins\""));
    try std.testing.expect(contains(put, "/tutorial/hello"));
}

test "with --github-origin, a callback exchanges the code, reads GET /user, writes the rows in order and sets the session; a replay is refused" {
    const run = try begin(.{ .github_stand_in = true });
    defer end(run);
    const a = run.gpa;
    const login = try startLogin(run);

    const mark = callCount(run);
    const query = try std.fmt.allocPrint(a, "code={s}&state={s}", .{ code, login.state });
    const login_cookie = try std.fmt.allocPrint(a, "__Host-mopm_login={s}", .{login.txn});
    const cookies: []const []const u8 = &.{ login_cookie, "__Host-mopm_session=" ++ old_session };
    const resp = try invoke(run, callback_path, query, cookies);
    try std.testing.expectEqualStrings(
        "DynamoDB UpdateItem mopm-e2e-web_logins\nGitHub POST /login/oauth/access_token\nGitHub GET /user\n" ++
            "DynamoDB GetItem mopm-e2e-users\nDynamoDB PutItem mopm-e2e-users\nDynamoDB PutItem mopm-e2e-namespaces\n" ++
            "DynamoDB UpdateItem mopm-e2e-tokens\nDynamoDB PutItem mopm-e2e-tokens\n",
        try callsSince(run, mark),
    );

    // The login is taken by its id, once.
    const consume = try parse(a, (try callNamed(run, mark, "DynamoDB UpdateItem mopm-e2e-web_logins")).body);
    try std.testing.expectEqualStrings(try sha256Hex(a, login.txn), attr(field(consume, "Key"), "id", "S") orelse "");

    // The token exchange: the app's id and secret, the code, the stage's redirect URI and the login's verifier.
    const exchange = try callNamed(run, mark, "GitHub POST /login/oauth/access_token");
    const form = try std.fmt.allocPrint(a, "client_id={s}&client_secret={s}&code={s}&redirect_uri={s}&code_verifier={s}", .{ client_id, client_secret, code, redirect_uri_form, login.verifier });
    try std.testing.expectEqualStrings(form, exchange.body);
    try std.testing.expectEqualStrings("application/json", headerValue(exchange.head, "accept") orelse "");
    try std.testing.expectEqualStrings("application/x-www-form-urlencoded", headerValue(exchange.head, "content-type") orelse "");
    try std.testing.expectEqualStrings("mopm-registry", headerValue(exchange.head, "user-agent") orelse "");
    // The account, read with the token GitHub gave.
    const user = try callNamed(run, mark, "GitHub GET /user");
    try std.testing.expectEqualStrings("Bearer " ++ access_token, headerValue(user.head, "authorization") orelse "");
    try std.testing.expectEqualStrings("application/vnd.github+json", headerValue(user.head, "accept") orelse "");
    try std.testing.expectEqualStrings("mopm-registry", headerValue(user.head, "user-agent") orelse "");
    try std.testing.expectEqualStrings("", user.body);

    // The users and namespaces rows are device_login_rows.json's, at the time of this sign-in.
    const users = field(try parse(a, (try callNamed(run, mark, "DynamoDB PutItem mopm-e2e-users")).body), "Item") orelse return error.NoItem;
    const now = attr(users, "created_at", "S") orelse return error.NoTime;
    try std.testing.expectEqual(@as(usize, 24), now.len);
    try std.testing.expect(std.mem.endsWith(u8, now, "Z"));
    const users_row = try std.fmt.allocPrint(a,
        \\{{"github_id":{{"S":"4242"}},"github_id_num":{{"N":"4242"}},"handle":{{"S":"Alice-Dev"}},"created_at":{{"S":"{0s}"}},"last_login_at":{{"S":"{0s}"}},"two_factor":{{"BOOL":true}}}}
    , .{now});
    try std.testing.expect(jsonEql(try parse(a, users_row), users));
    const namespaces = field(try parse(a, (try callNamed(run, mark, "DynamoDB PutItem mopm-e2e-namespaces")).body), "Item") orelse return error.NoItem;
    const namespace_row = try std.fmt.allocPrint(a,
        \\{{"namespace":{{"S":"alice-dev"}},"kind":{{"S":"user"}},"github_id":{{"S":"4242"}},"github_id_num":{{"N":"4242"}},"created_at":{{"S":"{0s}"}}}}
    , .{now});
    try std.testing.expect(jsonEql(try parse(a, namespace_row), namespaces));

    // The browser's earlier session is revoked, by its hash, at that time.
    const revoke = try parse(a, (try callNamed(run, mark, "DynamoDB UpdateItem mopm-e2e-tokens")).body);
    try std.testing.expectEqualStrings(try sha256Hex(a, old_session), attr(field(revoke, "Key"), "token_hash", "S") orelse "");
    try std.testing.expectEqualStrings(now, attr(field(revoke, "ExpressionAttributeValues"), ":at", "S") orelse "");

    // The answer: to the return_to, the login cookie cleared, and a new session, whose row is the one stored.
    try expectStatus(resp, 303);
    try std.testing.expectEqualStrings("https://mopm.test/tutorial/hello", try header(resp, "location"));
    try std.testing.expectEqualStrings("no-referrer", try header(resp, "referrer-policy"));
    const set = try cookiesOf(resp);
    try std.testing.expectEqual(@as(usize, 2), set.len);
    try std.testing.expectEqualStrings(clear_login_cookie, str(set[0]) orelse "");
    const session_cookie = str(set[1]) orelse "";
    const session_name = "__Host-mopm_session=";
    const session_attrs = "; Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=604800";
    try std.testing.expect(std.mem.startsWith(u8, session_cookie, session_name) and std.mem.endsWith(u8, session_cookie, session_attrs));
    const session = session_cookie[session_name.len .. session_cookie.len - session_attrs.len];
    try std.testing.expectEqual(@as(usize, 45), session.len);
    try std.testing.expect(std.mem.startsWith(u8, session, "mopm_"));
    const token = field(try parse(a, (try callNamed(run, mark, "DynamoDB PutItem mopm-e2e-tokens")).body), "Item");
    try std.testing.expectEqualStrings(try sha256Hex(a, session), attr(token, "token_hash", "S") orelse "");
    try std.testing.expectEqualStrings(session[0..11], attr(token, "prefix", "S") orelse "");
    try std.testing.expectEqualStrings("session", attr(token, "kind", "S") orelse "");
    try std.testing.expectEqualStrings("web login", attr(token, "name", "S") orelse "");
    try std.testing.expectEqualStrings("4242", attr(token, "github_id", "S") orelse "");
    try std.testing.expectEqualStrings("4242", attr(token, "github_id_num", "N") orelse "");
    try std.testing.expectEqualStrings(now, attr(token, "created_at", "S") orelse "");
    try std.testing.expect(field(token, "revoked_at") == null);

    // The same callback again: the login was taken, so nothing else is called, and the browser is told to start over.
    const again = callCount(run);
    try expectRefused(try invoke(run, callback_path, query, cookies), "login_expired");
    try std.testing.expectEqualStrings("DynamoDB UpdateItem mopm-e2e-web_logins\n", try callsSince(run, again));

    end(run);
    try expectLog(run, "web login callback", &.{
        \\{"message":"web login callback","request_id":"req-2","outcome":"signed_in","github_id":4242}
        ,
        \\{"message":"web login callback","request_id":"req-3","outcome":"login_expired","reason":"no live login transaction"}
    });
    try expectNoLeak(run, &.{ login.state, login.txn, session }, &.{ client_secret, access_token, code, login.verifier, old_session, edge_value });
}

test "with --github-origin, a callback whose state does not match is refused before GitHub is called, and the login is spent" {
    const run = try begin(.{ .github_stand_in = true });
    defer end(run);
    const a = run.gpa;
    const login = try startLogin(run);
    // Another state of the same shape: its last character changed.
    const wrong = try a.dupe(u8, login.state);
    wrong[wrong.len - 1] = if (wrong[wrong.len - 1] == 'A') 'B' else 'A';
    const cookies: []const []const u8 = &.{try std.fmt.allocPrint(a, "__Host-mopm_login={s}", .{login.txn})};

    const mark = callCount(run);
    try expectRefused(try invoke(run, callback_path, try std.fmt.allocPrint(a, "code={s}&state={s}", .{ code, wrong }), cookies), "login_expired");
    try std.testing.expectEqualStrings("DynamoDB UpdateItem mopm-e2e-web_logins\n", try callsSince(run, mark));

    // The right state after a wrong one: the login was spent by the wrong one, so this is refused too.
    const next = callCount(run);
    try expectRefused(try invoke(run, callback_path, try std.fmt.allocPrint(a, "code={s}&state={s}", .{ code, login.state }), cookies), "login_expired");
    try std.testing.expectEqualStrings("DynamoDB UpdateItem mopm-e2e-web_logins\n", try callsSince(run, next));

    end(run);
    try expectLog(run, "web login callback", &.{
        \\{"message":"web login callback","request_id":"req-2","outcome":"login_expired","reason":"state does not match the login transaction"}
        ,
        \\{"message":"web login callback","request_id":"req-3","outcome":"login_expired","reason":"no live login transaction"}
    });
    try expectNoLeak(run, &.{ login.state, login.txn }, &.{ client_secret, code, wrong, login.verifier, edge_value });
}

test "with --github-origin, an account without two-factor authentication is refused after GET /user and nothing is stored for it" {
    const run = try begin(.{ .github_stand_in = true, .user_answer = user_without_2fa });
    defer end(run);
    const a = run.gpa;
    const login = try startLogin(run);

    const mark = callCount(run);
    const cookies: []const []const u8 = &.{try std.fmt.allocPrint(a, "__Host-mopm_login={s}", .{login.txn})};
    try expectRefused(try invoke(run, callback_path, try std.fmt.allocPrint(a, "code={s}&state={s}", .{ code, login.state }), cookies), "two_factor_required");
    try std.testing.expectEqualStrings(
        "DynamoDB UpdateItem mopm-e2e-web_logins\nGitHub POST /login/oauth/access_token\nGitHub GET /user\n",
        try callsSince(run, mark),
    );

    end(run);
    try expectLog(run, "web login callback", &.{
        \\{"message":"web login callback","request_id":"req-2","outcome":"two_factor_required","reason":"two-factor authentication is off on the account","github_id":4242}
    });
    try expectNoLeak(run, &.{ login.state, login.txn }, &.{ client_secret, access_token, code, login.verifier, edge_value });
}
