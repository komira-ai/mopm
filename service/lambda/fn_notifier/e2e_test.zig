//! End to end: runs the built notifier Lambda `bootstrap` against one loopback server that plays the Lambda runtime API
//! and the AWS endpoint (DynamoDB, Secrets Manager and SQS, JSON protocols), on two stages, and holds every response it
//! posts back and every AWS call it makes, in order and byte for byte, each against the event it belongs to.
//!
//! - A stage whose settings item has no `central` block, one SNS event of an alarm's `ALARM` transition. What it proves:
//!   the binary starts as a custom runtime, reads its stage's stage_settings item once, takes the event and answers it
//!   with success, and publishes nothing: it reads no secret, writes no episode row and makes no other call.
//! - A stage with `central` (the API stack's item with the six `central_*` attributes), seven events. What it proves:
//!   the cold start reads the settings, then the key's secret `mopm/<stage>/app-credential-key`, then the dead-letter
//!   queue's URL, and builds its HTTPS client from the given roots, all before it takes the first event; an `OK` with
//!   no live episode reads the episode row (strongly consistent) and publishes nothing; an `INSUFFICIENT_DATA` is taken
//!   with no call; a record of another stage's alarm, an account event of an unknown kind, an SQS record with no body
//!   and an event with no `Records` each go to the dead-letter queue at once, and the `SendMessage` carries the queue's
//!   URL and the event with just that record, keys sorted, compact; an `api_token_created` whose account has no
//!   `users` row and a `namespace_member_added` whose member and other owner are not linked read the owners (`Query`)
//!   and each account but the actor (`GetItem`, ascending) and publish nothing. Every event is answered with success.
//!
//! What it catches: a stage without `central` that starts calling anything; a cold start that reads more, less, in
//! another order, or late; a changed request of any call; a dead letter that changes its body or its queue; a record
//! refused in the wrong way (failed instead of dead-lettered, or the reverse); a binary that does not start (missing
//! symbol, wrong glibc, no roots).
//!
//! What it does not reach: the service-token request, the app credential and the publish. The stage's settings accept
//! only `https://` URLs with no port for the login service and the notification service, and the HTTPS client dials
//! that host on port 443 through the system's resolver, so no event here reaches either service: each event is one
//! that publishes nothing. The credential's header, claims and signature, and the request bodies, are held by the
//! unit tests (`src/credential_tests.rs`, `src/tokens_tests.rs`, `src/handler_tests.rs`,
//! `src/account_handler_tests.rs`).
//!
//! The build gives it the executable in $BOOTSTRAP. The function gets an explicit environment and nothing inherited. No
//! network but loopback, port 0. No clock decides the outcome: the test waits for a progress event (the last response,
//! a call or post it did not expect, or the bootstrap's stdout reaching end of file), then kills the child.

const std = @import("std");

/// One AWS call the function must make. Calls are made in the order of their script.
const Call = struct {
    /// The request's `X-Amz-Target`.
    target: []const u8,
    /// The request body, byte for byte.
    body: []const u8,
    /// When it is made: 0 during the cold start (before the first event is taken), n while the n-th event is handled.
    during: u32,
    content_type: []const u8,
    /// The answer's body (status 200).
    answer: []const u8,
};

/// One run of the bootstrap: its function name, the events it is given in order, and every call it must make.
const Script = struct {
    function: []const u8,
    events: []const []const u8,
    calls: []const Call,
};

const dynamo_json = "application/x-amz-json-1.0";
const sqs_json = "application/x-amz-json-1.0";
const secrets_json = "application/x-amz-json-1.1";

fn dynamo(comptime during: u32, comptime op: []const u8, comptime body: []const u8, comptime answer: []const u8) Call {
    return .{ .target = "DynamoDB_20120810." ++ op, .body = body, .during = during, .content_type = dynamo_json, .answer = answer };
}

/// `s` as a JSON string, quotes included: `"` and `\` escaped, as the SDK's serializer writes it. The texts here
/// have no control character.
fn jsonString(comptime s: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var out: []const u8 = "\"";
    inline for (s) |c| {
        if (c < 0x20) @compileError("a control character in a JSON text of this test");
        out = out ++ switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            else => &[_]u8{c},
        };
    }
    return out ++ "\"";
}

/// The cold start's read of the stage's settings item.
fn settingsRead(comptime stage: []const u8, comptime item: []const u8) Call {
    return dynamo(
        0,
        "GetItem",
        "{\"TableName\":\"mopm-" ++ stage ++ "-config\",\"Key\":{\"key\":{\"S\":\"stage_settings\"}},\"ConsistentRead\":true}",
        "{\"Item\":" ++ item ++ "}",
    );
}

// ---------------------------------------------------------------------------------------------------------------------
// The stage without `central`.

/// The stage_settings item as the API stack writes it for a stage without `central`
/// (service/lambda/web/tests/fixtures/stage_settings_item.json).
const settings_item =
    \\{"key":{"S":"stage_settings"},"redirect_uri":{"S":"https://beta.mopm.dev/api/v2/auth/web/callback"},
    \\"site_origin":{"S":"https://beta.mopm.dev"},"require_2fa":{"BOOL":false},"e2b_template_id":{"S":"tpl-abc_1"},
    \\"e2b_domain":{"S":"e2b.example"},"sandbox_timeout_s":{"N":"600"}}
;

const not_hooked_in = Script{
    .function = "mopm-t-notifier",
    .events = &.{
        \\{"Records":[{"EventSource":"aws:sns","EventVersion":"1.0","Sns":{"Type":"Notification","MessageId":"m-1",
        \\"Message":"{\"AlarmName\":\"mopm-t-group-dlq-depth\",\"NewStateValue\":\"ALARM\",\"StateChangeTime\":\"2026-12-05T10:15:30.123+0000\"}"}}]}
        ,
    },
    // The cold start's read of the settings item, and nothing for the event.
    .calls = &.{settingsRead("t", settings_item)},
};

// ---------------------------------------------------------------------------------------------------------------------
// The stage with `central`.

/// The stage_settings item as the API stack writes it for a stage with `central`
/// (service/lambda/web/tests/fixtures/stage_settings_item_central.json).
const central_settings_item =
    \\{"key":{"S":"stage_settings"},"redirect_uri":{"S":"https://beta.mopm.dev/api/v2/auth/web/callback"},
    \\"site_origin":{"S":"https://beta.mopm.dev"},"require_2fa":{"BOOL":false},"e2b_template_id":{"S":"tpl-abc_1"},
    \\"e2b_domain":{"S":"e2b.example"},"sandbox_timeout_s":{"N":"600"},
    \\"central_issuer_url":{"S":"https://login.example.com"},"central_notifications_url":{"S":"https://notify.example.com/v1"},
    \\"central_app_id":{"S":"app_mopm-beta"},"central_organization_id":{"S":"org_0123"},
    \\"central_notifications_app_id":{"S":"app_notifications"},"central_sign_in":{"S":"on"}}
;

/// The URL the fake SQS gives for the dead-letter queue; every `SendMessage` must name it.
const queue_url = "https://sqs.example.com/queue/mopm-c-notifier-dlq";

/// The key's secret: the unit tests' scalar (`src/test_support.rs`, `SCALAR`, 32 bytes of 7, a valid P-256 scalar),
/// base64url with no padding, as the secret holds it.
const key_secret = blk: {
    const scalar = [_]u8{7} ** 32;
    var out: [std.base64.url_safe_no_pad.Encoder.calcSize(scalar.len)]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &scalar);
    const final = out;
    break :blk &final;
};

/// The `SendMessage` of `dead_letter` (the message body) while the `during`-th event is handled.
fn sendMessage(comptime during: u32, comptime dead_letter: []const u8) Call {
    return .{
        .target = "AmazonSQS.SendMessage",
        .body = "{\"QueueUrl\":\"" ++ queue_url ++ "\",\"MessageBody\":" ++ jsonString(dead_letter) ++ "}",
        .during = during,
        .content_type = sqs_json,
        .answer = "{\"MessageId\":\"dl-" ++ std.fmt.comptimePrint("{d}", .{during}) ++ "\"}",
    };
}

/// The `GetItem` of the `users` row of `account` while the `during`-th event is handled.
fn userRead(comptime during: u32, comptime account: []const u8, comptime answer: []const u8) Call {
    return dynamo(
        during,
        "GetItem",
        "{\"TableName\":\"mopm-c-users\",\"Key\":{\"github_id\":{\"S\":\"" ++ account ++ "\"}},\"ConsistentRead\":true}",
        answer,
    );
}

/// One SQS record of the notify queue, as the event source mapping delivers it, carrying `body` (a JSON text,
/// already escaped as a JSON string's content).
fn sqsEvent(comptime id: []const u8, comptime body: []const u8) []const u8 {
    return "{\"Records\":[{\"messageId\":\"" ++ id ++ "\",\"receiptHandle\":\"h-" ++ id ++ "\",\"body\":\"" ++ body ++
        "\",\"eventSource\":\"aws:sqs\",\"eventSourceARN\":\"arn:aws:sqs:us-east-1:account:mopm-c-notify\",\"awsRegion\":\"us-east-1\"}]}";
}

const hooked_in = Script{
    .function = "mopm-c-notifier",
    .events = &.{
        // 1. An OK of one of the stage's alarms, with no live episode.
        \\{"Records":[{"EventSource":"aws:sns","EventVersion":"1.0","Sns":{"Type":"Notification","MessageId":"m-1",
        \\"Message":"{\"AlarmName\":\"mopm-c-group-dlq-depth\",\"NewStateValue\":\"OK\",\"StateChangeTime\":\"2026-12-05T10:20:30.000+0000\"}"}}]}
        ,
        // 2. Two records: an INSUFFICIENT_DATA of one of the stage's alarms, then an ALARM of another stage's.
        \\{"Records":[{"EventSource":"aws:sns","EventVersion":"1.0","Sns":{"Type":"Notification","MessageId":"m-2",
        \\"Message":"{\"AlarmName\":\"mopm-c-group-stalled\",\"NewStateValue\":\"INSUFFICIENT_DATA\",\"StateChangeTime\":\"2026-12-05T10:25:30.000+0000\"}"}},
        \\{"EventSource":"aws:sns","EventVersion":"1.0","Sns":{"Type":"Notification","MessageId":"m-3",
        \\"Message":"{\"AlarmName\":\"mopm-u-group-dlq-depth\",\"NewStateValue\":\"ALARM\",\"StateChangeTime\":\"2026-12-05T10:15:30.123+0000\"}"}}]}
        ,
        // 3. A token created for an account with no users row.
        sqsEvent("q-1", "{\\\"kind\\\":\\\"api_token_created\\\",\\\"token_id\\\":\\\"tok_e2e\\\",\\\"github_id\\\":101}"),
        // 4. A member added by an owner; the namespace's other owner's login is removed.
        sqsEvent("q-2", "{\\\"kind\\\":\\\"namespace_member_added\\\",\\\"namespace\\\":\\\"acme\\\",\\\"member\\\":101,\\\"actor\\\":202,\\\"at\\\":\\\"2026-12-05T10:00:00.000Z\\\"}"),
        // 5. An account event of a kind the notifier does not know.
        sqsEvent("q-3", "{\\\"kind\\\":\\\"package_published\\\",\\\"namespace\\\":\\\"acme\\\"}"),
        // 6. An SQS record with no body.
        \\{"Records":[{"messageId":"q-4","eventSource":"aws:sqs"}]}
        ,
        // 7. An event with no Records.
        \\{"source":"aws.events","detail-type":"Scheduled Event"}
        ,
    },
    .calls = &.{
        // The cold start: the settings, the key, the dead-letter queue, in that order.
        settingsRead("c", central_settings_item),
        .{
            .target = "secretsmanager.GetSecretValue",
            .body = "{\"SecretId\":\"mopm/c/app-credential-key\"}",
            .during = 0,
            .content_type = secrets_json,
            .answer = "{\"Name\":\"mopm/c/app-credential-key\",\"SecretString\":\"" ++ key_secret ++ "\"}",
        },
        .{
            .target = "AmazonSQS.GetQueueUrl",
            .body = "{\"QueueName\":\"mopm-c-notifier-dlq\"}",
            .during = 0,
            .content_type = sqs_json,
            .answer = "{\"QueueUrl\":\"" ++ queue_url ++ "\"}",
        },
        // 1. The episode row, read strongly consistent: none.
        dynamo(
            1,
            "GetItem",
            "{\"TableName\":\"mopm-c-config\",\"Key\":{\"key\":{\"S\":\"alarm_episode#group-dlq-depth\"}},\"ConsistentRead\":true}",
            "{}",
        ),
        // 2. Nothing for the INSUFFICIENT_DATA; the other stage's record alone, as an event of its own, its keys sorted.
        sendMessage(2,
            \\{"Records":[{"EventSource":"aws:sns","EventVersion":"1.0","Sns":{"Message":"{\"AlarmName\":\"mopm-u-group-dlq-depth\",\"NewStateValue\":\"ALARM\",\"StateChangeTime\":\"2026-12-05T10:15:30.123+0000\"}","MessageId":"m-3","Type":"Notification"}}]}
        ),
        // 3. The account's row: none.
        userRead(3, "101", "{}"),
        // 4. The namespace's owners (one page): 202 (the actor) and 303; 404 was removed and 505 is a member.
        dynamo(
            4,
            "Query",
            "{\"TableName\":\"mopm-c-namespace_members\",\"ConsistentRead\":true,\"KeyConditionExpression\":\"#namespace = :namespace\"," ++
                "\"ExpressionAttributeNames\":{\"#namespace\":\"namespace\"},\"ExpressionAttributeValues\":{\":namespace\":{\"S\":\"acme\"}}}",
            "{\"Count\":4,\"ScannedCount\":4,\"Items\":[" ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"202\"},\"role\":{\"S\":\"owner\"}}," ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"303\"},\"role\":{\"S\":\"owner\"}}," ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"404\"},\"role\":{\"S\":\"removed\"}}," ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"505\"},\"role\":{\"S\":\"member\"}}]}",
        ),
        //    The member and the other owner, ascending, not the actor: the one has no row, the other's login is removed.
        userRead(4, "101", "{}"),
        userRead(4, "303", "{\"Item\":{\"github_id\":{\"S\":\"303\"},\"login\":{\"S\":\"https://login.example.com#u-303\"}," ++
            "\"login_removed_at\":{\"S\":\"2026-12-01T00:00:00.000Z\"}}}"),
        // 5. The unknown kind's record, its keys sorted.
        sendMessage(5,
            \\{"Records":[{"awsRegion":"us-east-1","body":"{\"kind\":\"package_published\",\"namespace\":\"acme\"}","eventSource":"aws:sqs","eventSourceARN":"arn:aws:sqs:us-east-1:account:mopm-c-notify","messageId":"q-3","receiptHandle":"h-q-3"}]}
        ),
        // 6. The record with no body, its keys sorted.
        sendMessage(6,
            \\{"Records":[{"eventSource":"aws:sqs","messageId":"q-4"}]}
        ),
        // 7. The whole event, its keys sorted.
        sendMessage(7,
            \\{"detail-type":"Scheduled Event","source":"aws.events"}
        ),
    },
};

// ---------------------------------------------------------------------------------------------------------------------
// The fake: the Lambda runtime API and the AWS endpoint on one loopback server.

/// A test CA (EC P-256), the only root the function trusts (`SSL_CERT_FILE`): the same certificate as
/// service/lambda/aws/tests/fixtures/ca.pem. The build's workers have no system roots, and a stage with `central`
/// builds its HTTPS client from them at cold start. Nothing here connects to a server it signed.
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

/// What the function must answer each event: success, with no value.
const expected_response = "null";

const State = struct {
    mu: std.Thread.Mutex = .{},
    /// Thread-safe: the connection threads allocate too.
    gpa: std.mem.Allocator,
    script: *const Script,
    /// The `next` polls seen: the event being handled is the last one served.
    nexts: u32 = 0,
    /// How many calls of the script were made, each as the script says.
    calls_made: usize = 0,
    /// The responses posted, path and body, in order.
    paths: std.ArrayList([]u8),
    bodies: std.ArrayList([]u8),
    /// The first call or post the script does not allow, described.
    other: ?[]u8 = null,
    /// What the bootstrap wrote to stdout (its log lines), shown when the test fails.
    output: std.ArrayList(u8),
    /// Set (progress event) when the last response was posted, at anything unexpected, or when stdout ends.
    finished: std.Thread.ResetEvent = .{},
    /// Set when the bootstrap's stdout reached EOF: the process is gone or going.
    exited: bool = false,
};

/// Keeps the bootstrap's stdout until EOF, which is the process ending, then signals `finished` so the test fails at
/// once on a bootstrap that dies instead of waiting on a clock.
fn watchChild(state: *State, file: std.fs.File) void {
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = file.read(&tmp) catch break;
        if (n == 0) break;
        state.mu.lock();
        state.output.appendSlice(tmp[0..n]) catch {};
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

fn reply(stream: std.net.Stream, gpa: std.mem.Allocator, status: []const u8, content_type: []const u8, body: []const u8) !void {
    const out = try std.fmt.allocPrint(
        gpa,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nx-amzn-RequestId: fake-request\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ status, content_type, body.len, body },
    );
    defer gpa.free(out);
    try stream.writeAll(out);
}

/// Records the first thing the script does not allow (with the lock held) and ends the wait.
fn refuseLocked(state: *State, what: []u8) void {
    if (state.other == null) state.other = what;
    state.finished.set();
}

/// One AWS JSON call: answers it when it is the script's next call, made during the event the script says, with the
/// body byte for byte; anything else fails the test.
fn awsCall(state: *State, stream: std.net.Stream, target: []const u8, body: []const u8) !void {
    state.mu.lock();
    const i = state.calls_made;
    const calls = state.script.calls;
    if (i < calls.len and std.mem.eql(u8, calls[i].target, target) and std.mem.eql(u8, calls[i].body, body) and
        calls[i].during == state.nexts)
    {
        state.calls_made += 1;
        state.mu.unlock();
        return reply(stream, state.gpa, "200 OK", calls[i].content_type, calls[i].answer);
    }
    const what = if (i < calls.len)
        try std.fmt.allocPrint(state.gpa, "call {d}, during event {d}: {s} {s}\n  wanted, during event {d}: {s} {s}", .{
            i, state.nexts, target, body, calls[i].during, calls[i].target, calls[i].body,
        })
    else
        try std.fmt.allocPrint(state.gpa, "call {d} (past the script), during event {d}: {s} {s}", .{ i, state.nexts, target, body });
    refuseLocked(state, what);
    state.mu.unlock();
    try stream.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
}

/// A `next` poll: the script's next event, or, past the last one, a poll held open until the peer goes away (the test
/// kills the bootstrap).
fn nextEvent(state: *State, stream: std.net.Stream) !void {
    state.mu.lock();
    state.nexts += 1;
    const n = state.nexts;
    state.mu.unlock();
    const events = state.script.events;
    if (n > events.len) {
        var drain: [256]u8 = undefined;
        while ((stream.read(&drain) catch 0) != 0) {}
        return;
    }
    const event = events[n - 1];
    var out = std.ArrayList(u8).init(state.gpa);
    defer out.deinit();
    try out.writer().print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ++
            "Lambda-Runtime-Aws-Request-Id: inv-{d}\r\n" ++
            "Lambda-Runtime-Deadline-Ms: 32503680000000\r\n" ++
            "Lambda-Runtime-Invoked-Function-Arn: arn:aws:lambda:us-east-1:" ++ "0" ** 12 ++ ":function:{s}\r\n" ++
            "Lambda-Runtime-Trace-Id: Root=1-00000000-000000000000000000000000\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{ n, state.script.function, event.len, event },
    );
    try stream.writeAll(out.items);
}

/// A post to the runtime API: a response is kept, and the last one ends the wait; an error post (of an invocation or
/// of the start) fails the test.
fn runtimePost(state: *State, stream: std.net.Stream, path: []const u8, body: []u8) !void {
    state.mu.lock();
    if (std.mem.endsWith(u8, path, "/response")) {
        try state.paths.append(try state.gpa.dupe(u8, path));
        try state.bodies.append(body);
        if (state.bodies.items.len == state.script.events.len) state.finished.set();
    } else {
        refuseLocked(state, try std.fmt.allocPrint(state.gpa, "POST {s}: {s}", .{ path, body }));
    }
    state.mu.unlock();
    try stream.writeAll("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\n\r\n");
}

fn serve(state: *State, stream: std.net.Stream) !void {
    var buf = std.ArrayList(u8).init(state.gpa);
    defer buf.deinit();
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
        const head = try state.gpa.dupe(u8, buf.items[0..head_end]);
        defer state.gpa.free(head);
        const cl: usize = if (headerValue(head, "content-length")) |v| try std.fmt.parseInt(usize, v, 10) else 0;
        while (buf.items.len < head_end + cl) {
            var tmp: [4096]u8 = undefined;
            const n = try stream.read(&tmp);
            if (n == 0) return;
            try buf.appendSlice(tmp[0..n]);
        }
        const body = try state.gpa.dupe(u8, buf.items[head_end .. head_end + cl]);
        try buf.replaceRange(0, head_end + cl, &.{});

        var rl = std.mem.splitScalar(u8, head[0 .. std.mem.indexOf(u8, head, "\r\n").?], ' ');
        const method = rl.next().?;
        const path = rl.next().?;

        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/2018-06-01/runtime/invocation/next")) {
            state.gpa.free(body);
            try nextEvent(state, stream);
        } else if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, "/2018-06-01/")) {
            try runtimePost(state, stream, path, body);
        } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/") and headerValue(head, "x-amz-target") != null) {
            try awsCall(state, stream, headerValue(head, "x-amz-target").?, body);
        } else {
            state.mu.lock();
            refuseLocked(state, try std.fmt.allocPrint(state.gpa, "{s} {s}", .{ method, path }));
            state.mu.unlock();
            try stream.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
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

/// Runs the bootstrap through `script` and holds what it did to it: no call or post outside the script, every call of
/// the script made, and each event answered with success at its own invocation's path.
fn run(script: *const Script) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const exe = try std.process.getEnvVarOwned(a, "BOOTSTRAP");

    const gpa = std.heap.page_allocator;
    // On the heap and never freed: a detached connection thread (the held `next` poll) may still touch it after this
    // run returns, and the next test's frame must not be what it touches.
    const state = try gpa.create(State);
    state.* = State{
        .gpa = gpa,
        .script = script,
        .paths = std.ArrayList([]u8).init(gpa),
        .bodies = std.ArrayList([]u8).init(gpa),
        .output = std.ArrayList(u8).init(gpa),
    };
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var server = try addr.listen(.{});
    // Shut down before closing, so the accept thread wakes and ends with this test.
    defer {
        std.posix.shutdown(server.stream.handle, .both) catch {};
        server.deinit();
    }
    const port = server.listen_address.getPort();
    const accept = try std.Thread.spawn(.{}, acceptLoop, .{ state, &server });
    accept.detach();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile("roots.pem", ca_pem);
    const home = try tmp.dir.realpathAlloc(a, ".");

    // The function's whole environment: Lambda's variables, the SDK's endpoint, credentials and region, no config
    // file, no instance metadata, and the roots. Nothing is inherited.
    const host = try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port});
    var env = std.process.EnvMap.init(a);
    try env.put("AWS_LAMBDA_RUNTIME_API", host);
    try env.put("AWS_LAMBDA_FUNCTION_NAME", script.function);
    try env.put("AWS_LAMBDA_FUNCTION_VERSION", "$LATEST");
    try env.put("AWS_LAMBDA_FUNCTION_MEMORY_SIZE", "128");
    try env.put("AWS_LAMBDA_LOG_GROUP_NAME", try std.fmt.allocPrint(a, "/aws/lambda/{s}", .{script.function}));
    try env.put("AWS_LAMBDA_LOG_STREAM_NAME", "stream");
    try env.put("AWS_REGION", "us-east-1");
    try env.put("AWS_ACCESS_KEY_ID", "AKIDFAKE");
    try env.put("AWS_SECRET_ACCESS_KEY", "fakesecret");
    try env.put("AWS_ENDPOINT_URL", try std.fmt.allocPrint(a, "http://{s}", .{host}));
    try env.put("AWS_EC2_METADATA_DISABLED", "true");
    try env.put("HOME", home);
    try env.put("AWS_CONFIG_FILE", try std.fs.path.join(a, &.{ home, "no-config" }));
    try env.put("AWS_SHARED_CREDENTIALS_FILE", try std.fs.path.join(a, &.{ home, "no-credentials" }));
    try env.put("SSL_CERT_FILE", try std.fs.path.join(a, &.{ home, "roots.pem" }));

    var child = std.process.Child.init(&.{exe}, a);
    child.env_map = &env;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const watcher = try std.Thread.spawn(.{}, watchChild, .{ state, child.stdout.? });

    // Wait for a progress event, not for a clock: the last response post, anything unexpected, or the bootstrap
    // ending. Kill with the pid still unreaped (child.wait reaps it after the join).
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
    errdefer std.debug.print("the bootstrap's output:\n{s}\n", .{state.output.items});
    if (state.other) |o| {
        std.debug.print("unexpected: {s}\n", .{o});
        return error.Unexpected;
    }
    if (state.bodies.items.len != script.events.len) {
        std.debug.print("{d} of {d} events answered (exited: {}, ended: {any}, wait error: {any})\n", .{
            state.bodies.items.len, script.events.len, state.exited, term, wait_error,
        });
        return error.NoResponse;
    }
    for (state.paths.items, state.bodies.items, 1..) |path, body, n| {
        const want = try std.fmt.allocPrint(a, "/2018-06-01/runtime/invocation/inv-{d}/response", .{n});
        try std.testing.expectEqualStrings(want, path);
        try std.testing.expectEqualStrings(expected_response, body);
    }
    if (state.calls_made != script.calls.len) {
        const next = script.calls[state.calls_made];
        std.debug.print("{d} of {d} calls made; the next, during event {d}: {s} {s}\n", .{
            state.calls_made, script.calls.len, next.during, next.target, next.body,
        });
        return error.MissingCall;
    }
}

test "bootstrap takes an alarm event on a stage without central and reads nothing but its settings" {
    try run(&not_hooked_in);
}

test "bootstrap on a stage with central reads its key and queue at start, reads episodes and recipients, and dead-letters refused records" {
    try run(&hooked_in);
}
