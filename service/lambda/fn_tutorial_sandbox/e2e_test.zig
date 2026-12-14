//! End to end: runs the built tutorial-sandbox Lambda `bootstrap` against one loopback HTTP/1.1 server
//! that plays the Lambda runtime API, the AWS endpoint (DynamoDB and Secrets Manager, JSON protocol) and
//! an E2B stand-in, sends it four API Gateway v2 (payload format 2.0) events and holds what it posts back,
//! what it prints and every call it makes, byte for byte.
//!
//! The bootstrap's HTTPS call to E2B reaches the stand-in through `tls_front` (`mopm_testing`, in
//! $TLS_FRONT): the test starts the bootstrap with `--e2b-api-url https://127.0.0.1:<port>`, the front's
//! address, and the front passes the decrypted bytes to this server. The front's certificate is for
//! 127.0.0.1 and is issued by the test CA `tests/fixtures/e2e_root.pem`, which `SSL_CERT_FILE` names as
//! the system's only root: the bootstrap's client checks it as it checks E2B's own.
//!
//! What it proves: the binary starts as a custom runtime; its cold start reads the stage settings item
//! from the `mopm-beta-config` table, the edge-origin secret and the e2b secret (absent then, which must
//! not stop it), in that order and nothing else; the AWS SDK clients it builds honour
//! `--aws-endpoint-url`; the first two events are refused by the gate (no session cookie, then an
//! Authorization header) before any DynamoDB tokens/users call or any E2B call; a signed-in request
//! (session cookie, Origin, Sec-Fetch-Site, the session's CSRF value) reads the session row and its
//! account, touches the row, reads the e2b secret again (now present), sends E2B's create call with the
//! key in `x-api-key` and the exact body, and answers 201 with the exact body, E2B's null domain being
//! the stage's; a second signed-in request, which E2B answers 429, sends the create call with the key
//! kept (no second read) and answers 503 `tutorial_unavailable` with `retry-after: 30`; and exactly one
//! JSON log line per request reaches stdout. What it catches: a change to the cold-start reads or their
//! order, to the gate order, to the session reads, to E2B's request or its address, to the 201 body, to
//! the error envelope text or headers, to the log line shape, a key read that is not retried or not
//! kept, a secret-less start that no longer starts, a binary that reads configuration from anywhere but
//! its flags, or one that does not start (missing symbol, wrong glibc, no roots).
//!
//! The build gives it the executables in $BOOTSTRAP and $TLS_FRONT. No network but loopback, port 0. No
//! timeout or elapsed time decides the outcome: the test waits for a progress event (the last response, a
//! failure, or the child's stdout reaching end of file), then kills the child. The one wall-clock value is
//! the 201's `expires_at`, the function's own reading plus the stage's 1800 s: the test holds it between
//! its reading before it handed the event over and its reading when E2B's request arrived, plus 1800 s,
//! an order of events, not a time limit. That check assumes the wall clock does not step backwards
//! between the two readings.

const std = @import("std");

const gpa = std.heap.page_allocator;

/// An API Gateway v2 event: a POST of the sandbox route with the given cookies (JSON strings, no brackets; none when
/// empty) and header members (JSON, no braces). Its `requestContext.requestId` is the invocation's id, as API Gateway's
/// id and Lambda's are both the request's here; the function answers and logs API Gateway's.
fn eventFor(comptime id: []const u8, comptime cookies: []const u8, comptime headers: []const u8) []const u8 {
    return "{\"version\":\"2.0\",\"routeKey\":\"POST /api/v2/tutorial/sandbox\"," ++
        "\"rawPath\":\"/api/v2/tutorial/sandbox\",\"rawQueryString\":\"\"," ++
        (if (cookies.len == 0) "" else "\"cookies\":[" ++ cookies ++ "],") ++
        "\"headers\":{" ++ headers ++ "}," ++
        "\"requestContext\":{\"accountId\":\"example\",\"apiId\":\"api\",\"domainName\":\"api.example\",\"domainPrefix\":\"api\"," ++
        "\"http\":{\"method\":\"POST\",\"path\":\"/api/v2/tutorial/sandbox\",\"protocol\":\"HTTP/1.1\",\"sourceIp\":\"0.0.0.0\",\"userAgent\":\"test\"}," ++
        "\"requestId\":\"" ++ id ++ "\",\"routeKey\":\"POST /api/v2/tutorial/sandbox\",\"stage\":\"$default\"," ++
        "\"time\":\"01/Dec/2026:00:00:00 +0000\",\"timeEpoch\":1796083200000}," ++
        "\"isBase64Encoded\":false}";
}

/// The browser's session: its cookie, and the CSRF value of that token (`mopm_core::csrf::csrf_value`), which the site
/// sends in `X-Mopm-CSRF`. The row below is keyed by the token's SHA-256.
const session_cookie = "\"__Host-mopm_session=mopm_aeaqcaibaeaqcaibaeaqcaibaeaqcaibaeaqcaib\"";
const csrf = "xuAO3YCRSWXChUFi-Ro24qR01ucbsCFFPVBoM1_kkYs";
const token_hash = "400481e7d23917f69b2e9754916d3cd6ae51706a03e824651a92a1aa45f11d0d";

/// A POST from the site itself: the edge value, the site's origin (the settings' `site_origin`), and the CSRF value.
const signed_in_headers = "\"host\":\"api.example\",\"x-mopm-edge\":\"edge-e2e-value\",\"origin\":\"https://beta.mopm.dev\"," ++
    "\"sec-fetch-site\":\"same-origin\",\"x-mopm-csrf\":\"" ++ csrf ++ "\"";

const Invocation = struct {
    id: []const u8,
    event: []const u8,
    status: i64,
    /// The answer's body. For the 201 it is the body up to `expires_at`'s value, and `body_tail` the rest.
    body: []const u8,
    body_tail: ?[]const u8 = null,
    /// The `retry-after` header, the answer's fourth; null when there are three.
    retry_after: ?[]const u8 = null,
};

const created = 2;

const invocations = [_]Invocation{
    .{
        .id = "req-e2e-1",
        .event = eventFor("req-e2e-1", "", "\"host\":\"api.example\",\"x-mopm-edge\":\"edge-e2e-value\""),
        .status = 401,
        .body =
        \\{"error":{"code":"session_required","message":"You are not signed in to the website.","hint":"Sign in with GitHub, then try again."}}
        ,
    },
    .{
        .id = "req-e2e-2",
        .event = eventFor("req-e2e-2", "", "\"host\":\"api.example\",\"x-mopm-edge\":\"edge-e2e-value\",\"authorization\":\"Bearer x\""),
        .status = 400,
        .body =
        \\{"error":{"code":"invalid_request","message":"The request is not valid: the website's routes take no Authorization header.","hint":"Check the request against the API documentation; update mopm if it is old."}}
        ,
    },
    .{
        .id = "req-e2e-3",
        .event = eventFor("req-e2e-3", session_cookie, signed_in_headers),
        .status = 201,
        .body =
        \\{"access_token":"e2e-envd-access-token","domain":"e2b.app","envd_version":"0.2.4","expires_at":"
        ,
        .body_tail =
        \\","sandbox_id":"ie2e0sandbox0000001"}
        ,
    },
    .{
        .id = "req-e2e-4",
        .event = eventFor("req-e2e-4", session_cookie, signed_in_headers),
        .status = 503,
        .body =
        \\{"error":{"code":"tutorial_unavailable","message":"The sandbox service did not answer.","hint":"Wait 30 seconds and try again; the Retry-After header says how long."}}
        ,
        .retry_after = "30",
    },
};

/// The calls the bootstrap makes, in order, as the server labels them: the cold start, then the two signed-in requests.
/// The first signed-in request reads the e2b secret again, as the cold start found none; the second does not.
const expected_calls = [_][]const u8{
    "dynamodb GetItem mopm-beta-config stage_settings",
    "secretsmanager GetSecretValue mopm/beta/edge-origin",
    "secretsmanager GetSecretValue mopm/beta/e2b",
    "dynamodb GetItem mopm-beta-tokens " ++ token_hash,
    "dynamodb GetItem mopm-beta-users 42",
    "dynamodb UpdateItem mopm-beta-tokens " ++ token_hash,
    "secretsmanager GetSecretValue mopm/beta/e2b",
    "e2b POST /v2/sandboxes",
    "dynamodb GetItem mopm-beta-tokens " ++ token_hash,
    "dynamodb GetItem mopm-beta-users 42",
    "dynamodb UpdateItem mopm-beta-tokens " ++ token_hash,
    "e2b POST /v2/sandboxes",
};

const expected_stdout =
    \\{"event":"tutorial_sandbox","outcome":"refused","reason":"session_required","request_id":"req-e2e-1"}
    \\{"event":"tutorial_sandbox","outcome":"refused","reason":"invalid_request","request_id":"req-e2e-2"}
    \\{"event":"tutorial_sandbox","github_id":42,"outcome":"created","request_id":"req-e2e-3","sandbox_id":"ie2e0sandbox0000001"}
    \\{"event":"tutorial_sandbox","outcome":"unavailable","reason":"e2b_status_429","request_id":"req-e2e-4"}
    \\
;

const stage_settings_item =
    \\{"Item":{"key":{"S":"stage_settings"},"redirect_uri":{"S":"https://beta.mopm.dev/api/v2/auth/web/callback"},
    \\"site_origin":{"S":"https://beta.mopm.dev"},"require_2fa":{"BOOL":true},"e2b_template_id":{"S":"mopm-tutorial-beta"},
    \\"e2b_domain":{"S":"e2b.app"},"sandbox_timeout_s":{"N":"1800"}}}
;

/// The stage's `sandbox_timeout_s` above: `expires_at` is the send time plus this.
const sandbox_timeout_s = 1800;

/// The session row of the cookie above: a session of account 42 that ends in 2100 and was never used, so each request
/// touches it.
const token_item =
    \\{"Item":{"all_current":{"BOOL":false},"created_at":{"S":"2026-11-18T11:06:40.000Z"},"expires_at":{"N":"4102444800"},
    \\"expires_at_iso":{"S":"2100-01-01T00:00:00.000Z"},"fresh_until":{"S":"2026-11-18T11:06:40.000Z"},"github_id":{"S":"42"},
    \\"github_id_num":{"N":"42"},"id":{"S":"tok-1"},"kind":{"S":"session"},"name":{"S":"web login"},"packages":{"L":[]},
    \\"prefix":{"S":"mopm_aeaqca"},"scopes":{"L":[]},
    \\"token_hash":{"S":"400481e7d23917f69b2e9754916d3cd6ae51706a03e824651a92a1aa45f11d0d"}}}
;

const user_item =
    \\{"Item":{"created_at":{"S":"2026-11-18T11:06:40.000Z"},"github_id":{"S":"42"},"github_id_num":{"N":"42"},"handle":{"S":"alice"},
    \\"last_login_at":{"S":"2026-11-18T11:06:40.000Z"},"two_factor":{"BOOL":true}}}
;

const edge_origin_secret =
    \\{"Name":"mopm/beta/edge-origin","SecretString":"edge-e2e-value"}
;

const e2b_secret_missing =
    \\{"__type":"ResourceNotFoundException","message":"Secrets Manager can't find the specified secret."}
;

/// The e2b secret once the operator has written it.
const e2b_key = "e2b_e2e_team_key_0123456789";
const e2b_secret = "{\"Name\":\"mopm/beta/e2b\",\"SecretString\":\"{\\\"api_key\\\":\\\"" ++ e2b_key ++ "\\\"}\"}";

/// E2B's answer to the first create call: a sandbox whose `domain` is null, so the answer names the stage's.
const e2b_created =
    \\{"sandboxID":"ie2e0sandbox0000001","templateID":"mopm-tutorial-beta","clientID":"6532622b","alias":"mopm-tutorial-beta",
    \\"envdVersion":"0.2.4","envdAccessToken":"e2e-envd-access-token","domain":null}
;

/// E2B's answer to the second: its concurrency limit.
const e2b_too_many =
    \\{"code":429,"message":"Rate limit exceeded, please try again later."}
;

/// The create call's body for the request `id`: the design note's, keys sorted as the function writes them.
fn createBody(comptime id: []const u8) []const u8 {
    return "{\"allow_internet_access\":false,\"autoPause\":false,\"metadata\":{\"mopm_request\":\"" ++ id ++
        "\",\"mopm_stage\":\"beta\"},\"network\":{\"allowPublicTraffic\":false},\"templateID\":\"mopm-tutorial-beta\",\"timeout\":1800}";
}

const expected_create_bodies = [_][]const u8{ createBody("req-e2e-3"), createBody("req-e2e-4") };

/// One create call as the stand-in received it.
const E2bCall = struct { head: []u8, body: []u8 };

const State = struct {
    mu: std.Thread.Mutex = .{},
    /// Runtime API polls of /next seen so far.
    nexts: usize = 0,
    /// Labels of the AWS and E2B calls, in arrival order.
    calls: std.ArrayList([]u8) = std.ArrayList([]u8).init(gpa),
    /// Reads of the e2b secret so far: the first (the cold start's) finds none.
    e2b_secret_reads: usize = 0,
    /// The create calls E2B's stand-in received, in order.
    creates: std.ArrayList(E2bCall) = std.ArrayList(E2bCall).init(gpa),
    /// This test's clock, in seconds, when it handed over the 201's event, and when E2B's first create call arrived.
    created_event_s: ?i64 = null,
    first_create_s: ?i64 = null,
    /// The bodies posted to /invocation/<id>/response, in order.
    responses: std.ArrayList([]u8) = std.ArrayList([]u8).init(gpa),
    /// The first thing that went wrong (an unexpected call, an error post, a malformed request).
    failure: ?[]const u8 = null,
    /// Everything the child printed on stdout.
    stdout: std.ArrayList(u8) = std.ArrayList(u8).init(gpa),
    /// Set (progress event) on the last response, on the first failure, or when stdout reached EOF.
    finished: std.Thread.ResetEvent = .{},
    /// Set when the child's stdout reached EOF: the process is gone or going.
    exited: bool = false,
};

/// Records the first failure and wakes the test, so it fails at once instead of waiting on a clock.
fn fail(state: *State, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch "out of memory while recording a failure";
    state.mu.lock();
    if (state.failure == null) state.failure = msg;
    state.mu.unlock();
    state.finished.set();
}

/// Collects the child's stdout until EOF (the process ending), then signals `finished`.
fn watchChild(state: *State, file: std.fs.File) void {
    var tmp: [1024]u8 = undefined;
    while (true) {
        const n = file.read(&tmp) catch break;
        if (n == 0) break;
        state.mu.lock();
        state.stdout.appendSlice(tmp[0..n]) catch {};
        state.mu.unlock();
    }
    state.mu.lock();
    state.exited = true;
    state.mu.unlock();
    state.finished.set();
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

/// Reads more bytes from the peer into `buf`; EndOfStream when it closed.
fn fill(buf: *std.ArrayList(u8), stream: std.net.Stream) !void {
    var tmp: [4096]u8 = undefined;
    const n = try stream.read(&tmp);
    if (n == 0) return error.EndOfStream;
    try buf.appendSlice(tmp[0..n]);
}

/// The index of the first `needle` at or after `from`, reading more as needed.
fn findFrom(buf: *std.ArrayList(u8), stream: std.net.Stream, from: usize, needle: []const u8) !usize {
    while (true) {
        if (std.mem.indexOfPos(u8, buf.items, from, needle)) |i| return i;
        try fill(buf, stream);
    }
}

const Request = struct {
    head: []u8,
    method: []const u8,
    path: []const u8,
    body: []u8,
};

/// Reads one request (Content-Length or chunked body) from the connection, removing its bytes from
/// `buf`. Null when the peer closed between requests.
fn readRequest(buf: *std.ArrayList(u8), stream: std.net.Stream) !?Request {
    const head_end = blk: {
        while (true) {
            if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |i| break :blk i + 4;
            fill(buf, stream) catch |e| {
                if (e == error.EndOfStream and buf.items.len == 0) return null;
                return e;
            };
        }
    };
    const head = try gpa.dupe(u8, buf.items[0..head_end]);
    var body = std.ArrayList(u8).init(gpa);
    var consumed: usize = undefined;

    if (headerValue(head, "expect")) |ex| {
        if (std.ascii.eqlIgnoreCase(ex, "100-continue")) try stream.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
    }

    const chunked = if (headerValue(head, "transfer-encoding")) |te| std.ascii.indexOfIgnoreCase(te, "chunked") != null else false;
    if (chunked) {
        var pos = head_end;
        while (true) {
            const line_end = try findFrom(buf, stream, pos, "\r\n");
            const size_line = buf.items[pos..line_end];
            const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
            const size = try std.fmt.parseInt(usize, std.mem.trim(u8, size_line[0..semi], " "), 16);
            pos = line_end + 2;
            if (size == 0) {
                // Skip trailer lines up to the empty line that ends the message.
                while (true) {
                    const e = try findFrom(buf, stream, pos, "\r\n");
                    const empty = e == pos;
                    pos = e + 2;
                    if (empty) break;
                }
                break;
            }
            while (buf.items.len < pos + size + 2) try fill(buf, stream);
            try body.appendSlice(buf.items[pos .. pos + size]);
            pos += size + 2;
        }
        consumed = pos;
    } else {
        const cl: usize = if (headerValue(head, "content-length")) |v| try std.fmt.parseInt(usize, v, 10) else 0;
        while (buf.items.len < head_end + cl) try fill(buf, stream);
        try body.appendSlice(buf.items[head_end .. head_end + cl]);
        consumed = head_end + cl;
    }
    try buf.replaceRange(0, consumed, &.{});

    const line = head[0..std.mem.indexOf(u8, head, "\r\n").?];
    var rl = std.mem.splitScalar(u8, line, ' ');
    const method = rl.next() orelse return error.BadRequestLine;
    const path = rl.next() orelse return error.BadRequestLine;
    return Request{ .head = head, .method = method, .path = path, .body = body.items };
}

fn reply(stream: std.net.Stream, status: []const u8, content_type: ?[]const u8, extra: []const u8, body: []const u8) !void {
    var out = std.ArrayList(u8).init(gpa);
    defer out.deinit();
    const w = out.writer();
    try w.print("HTTP/1.1 {s}\r\n", .{status});
    if (content_type) |ct| try w.print("Content-Type: {s}\r\n", .{ct});
    try w.print("{s}Content-Length: {d}\r\n\r\n", .{ extra, body.len });
    try out.appendSlice(body);
    try stream.writeAll(out.items);
}

/// The string at `path` below `v` (objects only), or null.
fn jsonStr(v: std.json.Value, path: []const []const u8) ?[]const u8 {
    var cur = v;
    for (path) |k| {
        if (cur != .object) return null;
        cur = cur.object.get(k) orelse return null;
    }
    return if (cur == .string) cur.string else null;
}

fn record(state: *State, label: []const u8) !void {
    const copy = try gpa.dupe(u8, label);
    state.mu.lock();
    defer state.mu.unlock();
    try state.calls.append(copy);
}

/// One AWS JSON-protocol call: only the reads and the touch the function is known to make are answered. Each is
/// labelled `<service> <operation> <table or secret> <key>`.
fn handleAws(state: *State, stream: std.net.Stream, target: []const u8, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch {
        fail(state, "AWS call {s} had a body that is not JSON: {s}", .{ target, body });
        return reply(stream, "500 Internal Server Error", "text/plain", "", "bad request");
    };
    const v = parsed.value;
    const dynamo = "application/x-amz-json-1.0";
    const table = jsonStr(v, &.{"TableName"}) orelse "";
    if (std.mem.eql(u8, target, "DynamoDB_20120810.GetItem")) {
        if (std.mem.eql(u8, table, "mopm-beta-config") and std.mem.eql(u8, jsonStr(v, &.{ "Key", "key", "S" }) orelse "", "stage_settings")) {
            try record(state, "dynamodb GetItem mopm-beta-config stage_settings");
            return reply(stream, "200 OK", dynamo, "", stage_settings_item);
        }
        if (std.mem.eql(u8, table, "mopm-beta-tokens") and std.mem.eql(u8, jsonStr(v, &.{ "Key", "token_hash", "S" }) orelse "", token_hash)) {
            try record(state, "dynamodb GetItem mopm-beta-tokens " ++ token_hash);
            return reply(stream, "200 OK", dynamo, "", token_item);
        }
        if (std.mem.eql(u8, table, "mopm-beta-users") and std.mem.eql(u8, jsonStr(v, &.{ "Key", "github_id", "S" }) orelse "", "42")) {
            try record(state, "dynamodb GetItem mopm-beta-users 42");
            return reply(stream, "200 OK", dynamo, "", user_item);
        }
    } else if (std.mem.eql(u8, target, "DynamoDB_20120810.UpdateItem")) {
        if (std.mem.eql(u8, table, "mopm-beta-tokens") and std.mem.eql(u8, jsonStr(v, &.{ "Key", "token_hash", "S" }) orelse "", token_hash)) {
            try record(state, "dynamodb UpdateItem mopm-beta-tokens " ++ token_hash);
            return reply(stream, "200 OK", dynamo, "", "{}");
        }
    } else if (std.mem.eql(u8, target, "secretsmanager.GetSecretValue")) {
        const id = jsonStr(v, &.{"SecretId"}) orelse "";
        const label = try std.fmt.allocPrint(gpa, "secretsmanager GetSecretValue {s}", .{id});
        if (std.mem.eql(u8, id, "mopm/beta/edge-origin")) {
            try record(state, label);
            return reply(stream, "200 OK", "application/x-amz-json-1.1", "", edge_origin_secret);
        }
        if (std.mem.eql(u8, id, "mopm/beta/e2b")) {
            try record(state, label);
            state.mu.lock();
            const first = state.e2b_secret_reads == 0;
            state.e2b_secret_reads += 1;
            state.mu.unlock();
            // The cold start's read finds no secret; the operator has written it by the next one.
            if (first) return reply(stream, "400 Bad Request", "application/x-amz-json-1.1", "", e2b_secret_missing);
            return reply(stream, "200 OK", "application/x-amz-json-1.1", "", e2b_secret);
        }
    }
    fail(state, "unexpected AWS call: target {s}, body {s}", .{ target, body });
    try reply(stream, "500 Internal Server Error", "text/plain", "", "unexpected");
}

/// E2B's create call, as its stand-in answers it: a sandbox the first time, its 429 the second. Anything more fails.
fn handleE2b(state: *State, stream: std.net.Stream, req: Request) !void {
    const now = std.time.timestamp();
    try record(state, "e2b POST /v2/sandboxes");
    state.mu.lock();
    const n = state.creates.items.len;
    if (n == 0) state.first_create_s = now;
    const appended = state.creates.append(.{ .head = req.head, .body = req.body });
    state.mu.unlock();
    try appended;
    return switch (n) {
        0 => reply(stream, "201 Created", "application/json", "", e2b_created),
        1 => reply(stream, "429 Too Many Requests", "application/json", "", e2b_too_many),
        else => {
            fail(state, "E2B was called {d} times: {s}", .{ n + 1, req.body });
            return reply(stream, "500 Internal Server Error", "text/plain", "", "unexpected");
        },
    };
}

fn handleRuntime(state: *State, stream: std.net.Stream, req: Request) !void {
    const prefix = "/2018-06-01/runtime/";
    const rest = req.path[prefix.len..];
    if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, rest, "invocation/next")) {
        state.mu.lock();
        const n = state.nexts;
        state.nexts += 1;
        if (n == created) state.created_event_s = std.time.timestamp();
        state.mu.unlock();
        if (n >= invocations.len) {
            // No more events: hold the poll open until the peer goes away (the test kills the child).
            var drain: [256]u8 = undefined;
            while ((stream.read(&drain) catch 0) != 0) {}
            return error.EndOfStream;
        }
        const inv = invocations[n];
        var out = std.ArrayList(u8).init(gpa);
        defer out.deinit();
        try out.writer().print(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
                "Lambda-Runtime-Aws-Request-Id: {s}\r\n" ++
                "Lambda-Runtime-Deadline-Ms: 32503680000000\r\n" ++
                "Lambda-Runtime-Invoked-Function-Arn: arn:aws:lambda:us-east-1:" ++ "0" ** 12 ++ ":function:mopm-beta-tutorial-sandbox\r\n" ++
                "Lambda-Runtime-Trace-Id: Root=1-" ++ "0" ** 8 ++ "-" ++ "0" ** 24 ++ "\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ inv.id, inv.event.len, inv.event },
        );
        return stream.writeAll(out.items);
    }
    if (std.mem.eql(u8, req.method, "POST") and std.mem.startsWith(u8, rest, "invocation/") and std.mem.endsWith(u8, rest, "/response")) {
        const id = rest["invocation/".len .. rest.len - "/response".len];
        state.mu.lock();
        const idx = state.responses.items.len;
        state.mu.unlock();
        if (idx >= invocations.len or !std.mem.eql(u8, id, invocations[idx].id)) {
            fail(state, "response posted for unexpected invocation id {s} (already {d} responses)", .{ id, idx });
            return reply(stream, "404 Not Found", null, "", "");
        }
        const copy = try gpa.dupe(u8, req.body);
        state.mu.lock();
        try state.responses.append(copy);
        const done = state.responses.items.len == invocations.len;
        state.mu.unlock();
        try reply(stream, "202 Accepted", null, "", "");
        if (done) state.finished.set();
        return;
    }
    // /init/error, /invocation/<id>/error, or anything else the runtime API should not see.
    fail(state, "unexpected runtime API call: {s} {s}: {s}", .{ req.method, req.path, req.body });
    try reply(stream, "404 Not Found", null, "", "");
}

fn serve(state: *State, stream: std.net.Stream) !void {
    var buf = std.ArrayList(u8).init(gpa);
    defer buf.deinit();
    while (true) {
        const req = (try readRequest(&buf, stream)) orelse return;
        if (std.mem.startsWith(u8, req.path, "/2018-06-01/runtime/")) {
            try handleRuntime(state, stream, req);
        } else if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/v2/sandboxes")) {
            try handleE2b(state, stream, req);
        } else if (std.mem.eql(u8, req.method, "POST") and std.mem.eql(u8, req.path, "/")) {
            const target = headerValue(req.head, "x-amz-target") orelse {
                fail(state, "POST / without x-amz-target: {s}", .{req.body});
                return reply(stream, "400 Bad Request", null, "", "");
            };
            try handleAws(state, stream, target, req.body);
        } else {
            fail(state, "unexpected request: {s} {s}", .{ req.method, req.path });
            try reply(stream, "404 Not Found", null, "", "");
        }
    }
}

fn connThread(state: *State, stream: std.net.Stream) void {
    defer stream.close();
    serve(state, stream) catch {};
}

fn acceptLoop(state: *State, server: *std.net.Server) void {
    while (true) {
        const c = server.accept() catch return;
        const t = std.Thread.spawn(.{}, connThread, .{ state, c.stream }) catch return;
        t.detach();
    }
}

/// `seconds` since the epoch as `expires_at` writes it: RFC 3339 in UTC to the second. Fixed width, so two of them
/// compare as text in time order.
fn utcSecond(buf: *[20]u8, seconds: i64) ![]const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

/// The 201's body: the expected bytes around `expires_at`, whose value is the function's clock reading (taken after
/// this test handed over the event, before E2B's request arrived) plus the stage's timeout.
fn checkCreatedBody(inv: Invocation, body: []const u8, event_s: i64, create_s: i64) !void {
    const tail = inv.body_tail.?;
    const value_len = "2026-12-01T00:00:00Z".len;
    try std.testing.expectEqual(inv.body.len + value_len + tail.len, body.len);
    try std.testing.expectEqualStrings(inv.body, body[0..inv.body.len]);
    try std.testing.expectEqualStrings(tail, body[body.len - tail.len ..]);
    const expires_at = body[inv.body.len .. inv.body.len + value_len];
    var lo_buf: [20]u8 = undefined;
    var hi_buf: [20]u8 = undefined;
    const lo = try utcSecond(&lo_buf, event_s + sandbox_timeout_s);
    const hi = try utcSecond(&hi_buf, create_s + sandbox_timeout_s);
    if (std.mem.order(u8, lo, expires_at) == .gt or std.mem.order(u8, expires_at, hi) == .gt) {
        std.debug.print("expires_at {s} is not between {s} and {s}\n", .{ expires_at, lo, hi });
        return error.WrongExpiry;
    }
}

/// Checks one posted API Gateway response: status, exactly its headers, the body string, no cookies.
fn checkResponse(state: *State, inv: Invocation, posted: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, posted, .{}) catch |e| {
        std.debug.print("response for {s} is not JSON ({s}): {s}\n", .{ inv.id, @errorName(e), posted });
        return error.BadResponse;
    };
    const root = parsed.value;
    if (root != .object) return error.BadResponse;
    const status = root.object.get("statusCode") orelse return error.BadResponse;
    if (status != .integer) return error.BadResponse;
    try std.testing.expectEqual(inv.status, status.integer);

    const headers = root.object.get("headers") orelse return error.BadResponse;
    if (headers != .object) return error.BadResponse;
    try std.testing.expectEqual(@as(usize, if (inv.retry_after == null) 3 else 4), headers.object.count());
    try std.testing.expectEqualStrings(inv.id, jsonStr(headers, &.{"x-mopm-request-id"}) orelse "<absent>");
    try std.testing.expectEqualStrings("no-store", jsonStr(headers, &.{"cache-control"}) orelse "<absent>");
    try std.testing.expectEqualStrings("application/json", jsonStr(headers, &.{"content-type"}) orelse "<absent>");
    if (inv.retry_after) |ra| try std.testing.expectEqualStrings(ra, jsonStr(headers, &.{"retry-after"}) orelse "<absent>");

    const body = jsonStr(root, &.{"body"}) orelse "<absent>";
    if (inv.body_tail == null) {
        try std.testing.expectEqualStrings(inv.body, body);
    } else {
        try checkCreatedBody(inv, body, state.created_event_s.?, state.first_create_s.?);
    }

    // The cookies list, when present, is empty.
    if (root.object.get("cookies")) |c| {
        if (c != .array) return error.BadResponse;
        try std.testing.expectEqual(@as(usize, 0), c.array.items.len);
    }
}

/// Checks each create call E2B's stand-in received: the key in `x-api-key` alone, JSON, and the exact body.
fn checkCreates(state: *State) !void {
    try std.testing.expectEqual(expected_create_bodies.len, state.creates.items.len);
    for (expected_create_bodies, state.creates.items) |want, got| {
        try std.testing.expectEqualStrings(e2b_key, headerValue(got.head, "x-api-key") orelse "<absent>");
        try std.testing.expectEqualStrings("application/json", headerValue(got.head, "content-type") orelse "<absent>");
        try std.testing.expect(headerValue(got.head, "authorization") == null);
        try std.testing.expectEqualStrings(want, got.body);
    }
}

test "the function refuses two requests at the gate, creates a sandbox for a signed-in one, and answers E2B's 429 with 503" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const a = arena_state.allocator();
    const exe = try std.process.getEnvVarOwned(a, "BOOTSTRAP");
    const front_exe = try std.process.getEnvVarOwned(a, "TLS_FRONT");

    var state = State{};
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var server = try addr.listen(.{});
    defer server.deinit();
    const port = server.listen_address.getPort();
    const accept = try std.Thread.spawn(.{}, acceptLoop, .{ &state, &server });
    accept.detach();

    // The TLS front before this server: E2B's create call reaches the stand-in through it. Its one line on stdout is
    // where it listens, once it does; it stops when its stdin closes or it is killed.
    const to = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port});
    var front = std.process.Child.init(try a.dupe([]const u8, &.{ front_exe, "--to", to }), a);
    front.stdin_behavior = .Pipe;
    front.stdout_behavior = .Pipe;
    front.stderr_behavior = .Inherit;
    try front.spawn();
    defer _ = front.kill() catch {};
    const front_addr = try front.stdout.?.reader().readUntilDelimiterAlloc(a, '\n', 64);
    const e2b_api = try std.fmt.allocPrint(a, "https://{s}", .{front_addr});

    var env = std.process.EnvMap.init(a);
    try env.put("AWS_LAMBDA_RUNTIME_API", try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port}));
    try env.put("AWS_LAMBDA_FUNCTION_NAME", "mopm-beta-tutorial-sandbox");
    try env.put("AWS_LAMBDA_FUNCTION_MEMORY_SIZE", "256");
    try env.put("AWS_LAMBDA_FUNCTION_VERSION", "$LATEST");
    try env.put("AWS_LAMBDA_LOG_STREAM_NAME", "e2e");
    try env.put("AWS_LAMBDA_LOG_GROUP_NAME", "e2e");
    try env.put("AWS_REGION", "us-east-1");
    try env.put("AWS_ACCESS_KEY_ID", "AKIDEXAMPLE");
    try env.put("AWS_SECRET_ACCESS_KEY", "e2e-secret-access-key");
    // The build's workers have no system root certificates, and the function builds its HTTPS client (E2B's) at cold
    // start from the system's roots. rustls-native-certs reads SSL_CERT_FILE in place of the system's: the test CA,
    // which issued the front's certificate for 127.0.0.1, is the one root the function trusts.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("roots.pem", @embedFile("tests/fixtures/e2e_root.pem"));
    try env.put("SSL_CERT_FILE", try tmp.dir.realpathAlloc(a, "roots.pem"));

    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    var child = std.process.Child.init(try a.dupe([]const u8, &.{ exe, "--aws-endpoint-url", endpoint, "--e2b-api-url", e2b_api }), a);
    child.env_map = &env;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const watcher = try std.Thread.spawn(.{}, watchChild, .{ &state, child.stdout.? });

    // Wait for a progress event, not for a clock: the last response, a failure, or the child ending.
    // Kill with the pid still unreaped (child.wait reaps it after the join); the join returns once the
    // pipe reached EOF, so every line the child printed is in state.stdout.
    state.finished.wait();
    std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
    watcher.join();
    // How the process ended: its own exit (code or signal) when it died first, else the kill above. Zig reports a
    // failed exec of the child here, as the error of `wait`, not from `spawn`.
    var wait_error: ?anyerror = null;
    const term: ?std.process.Child.Term = child.wait() catch |e| blk: {
        wait_error = e;
        break :blk null;
    };

    state.mu.lock();
    defer state.mu.unlock();
    if (state.failure) |f| {
        std.debug.print("{s}\ncalls so far: {d}; stdout so far:\n{s}\n", .{ f, state.calls.items.len, state.stdout.items });
        return error.UnexpectedCall;
    }
    if (state.responses.items.len < invocations.len) {
        std.debug.print(
            "function posted {d} of {d} responses (child exited: {}, ended: {any}, wait error: {any}); calls: {d}; stdout:\n{s}\n",
            .{ state.responses.items.len, invocations.len, state.exited, term, wait_error, state.calls.items.len, state.stdout.items },
        );
        return error.MissingResponse;
    }

    // Every call: exactly these, in this order.
    var calls_ok = state.calls.items.len == expected_calls.len;
    if (calls_ok) {
        for (expected_calls, state.calls.items) |want, got| {
            if (!std.mem.eql(u8, want, got)) calls_ok = false;
        }
    }
    if (!calls_ok) {
        std.debug.print("the calls differ from the expected ones; got {d}:\n", .{state.calls.items.len});
        for (state.calls.items) |c| std.debug.print("  {s}\n", .{c});
        return error.WrongCalls;
    }

    try checkCreates(&state);
    for (invocations, state.responses.items) |inv, posted| try checkResponse(&state, inv, posted);

    try std.testing.expectEqualStrings(expected_stdout, state.stdout.items);
}
