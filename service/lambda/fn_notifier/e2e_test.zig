//! End to end: runs the built notifier Lambda `bootstrap` against one loopback server that plays the Lambda runtime API
//! and the AWS endpoint (DynamoDB, Secrets Manager and SQS, JSON protocols), and in two of its runs a stand-in of the
//! login service and the notification service, on two stages, and holds every response it posts back and every call it
//! makes, in order and byte for byte, each against the event it belongs to (a `PutItem` or `UpdateItem` as JSON with
//! its members in any order, since the SDK writes a map of more than one member in an order of its own).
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
//! - The stage with `central` again, its login service and notification service played by a stand-in on this server:
//!   the bootstrap gets `--central-endpoint https://127.0.0.1:<port>`, the address of `tls_front` (`mopm_testing`, in
//!   $TLS_FRONT), which holds the test-only certificate for 127.0.0.1 issued by the test CA below and passes the
//!   decrypted bytes here. Two runs:
//!   - `publishes`: an `ALARM` opens its episode (`PutItem`), asks the login service for a service token and publishes
//!     the alarm with it; the `OK` reads the live episode, publishes its resolve with the same key and ends the episode
//!     (`UpdateItem`); a member added to a namespace reads the owners and the linked accounts and publishes one
//!     notification naming them.
//!   - `answers`, one event per answer of the services (`src/call.rs`, `src/publish.rs`): a 422 dead-letters the record
//!     at once and does not send it again; a 503 fails the event (an error post to the runtime API, so the source
//!     delivers it again) and sends no dead letter; a 401 drops the held token, gets a new one and sends once more,
//!     which a 201 ends; a second 401 dead-letters; a 404 of the login service dead-letters with nothing published.
//!   Each service-token request is `POST /v1/identity/service-token` with `content-type: application/json`, the app
//!   credential in `x-komira-app-credential` and the body `{"audience":...,"callerDeploymentId":...}` byte for byte;
//!   each credential is checked after the run (`e2e_checks.zig`): its header with the key id worked out from the test
//!   key, its claims byte for byte (ES256, `iss`, `sub` and `aud` the app id, `org` the nil UUID, 300 seconds), and its
//!   signature verified under the test key. Each publish is `POST /v1/v1/notifications` (the settings' path `/v1` kept,
//!   then the route), with `authorization: Bearer <the token the stand-in handed back>` and `content-type:
//!   application/json` and no other header but `host` and `content-length`, and the body byte for byte. The stand-in
//!   answers a lifetime of 60 seconds, which the notifier never reuses, so that each publish asks for its own token
//!   however long the run takes; the token held before the first 401 lives 300 seconds, so its drop is seen.
//!
//! What it catches: a stage without `central` that starts calling anything; a cold start that reads more, less, in
//! another order, or late; a changed request of any call; a dead letter that changes its body or its queue; a record
//! refused in the wrong way (failed instead of dead-lettered, or the reverse); a credential with another header, claim,
//! key id or signature; a service token not used as the bearer, or a 401 that is not answered with a new token and one
//! more send; a 5xx that is dead-lettered, or a 4xx that is retried; `--central-endpoint` not replacing the origin or not
//! keeping the path; a binary that does not start (missing symbol, wrong glibc, no roots).
//!
//! What it does not reach: a call that gets no answer in 10 seconds (`src/handler_tests.rs`,
//! `a_failed_resolve_keeps_the_episode_live_for_the_next_delivery`, and `src/tokens_tests.rs`) and the reuse of a token
//! until 60 seconds before it expires (`src/tokens_tests.rs`), which depend on a clock.
//!
//! `SSL_CERT_FILE` names the test CA as the system's roots: rustls-native-certs reads it in the unchanged Rust binary,
//! not the function's code, and nothing else does.
//!
//! The build gives it the executables in $BOOTSTRAP and $TLS_FRONT. The function gets an explicit environment and
//! nothing inherited. No network but loopback, port 0. No clock decides the outcome: the test waits for a progress event
//! (the last response, a call or post it did not expect, or the bootstrap's stdout reaching end of file), then kills the
//! child. The one wall-clock value held is each credential's `iat`, between the test's readings before the bootstrap
//! starts and after it is done: an order of events, not a time limit.

const std = @import("std");
const checks = @import("e2e_checks.zig");

/// One AWS call the function must make. Calls are made in the order of their script.
const Call = struct {
    /// The request's `X-Amz-Target`.
    target: []const u8,
    /// The request body, byte for byte.
    body: []const u8,
    /// When it is made: 0 during the cold start (before the first event is taken), n while the n-th event is handled.
    during: u32,
    content_type: []const u8,
    /// The answer's body.
    answer: []const u8,
    /// The answer's status line.
    status: []const u8 = "200 OK",
    /// Compare the body as JSON, members in any order, instead of byte for byte: for the SDK's requests that carry a map
    /// of more than one member (`Item`, `ExpressionAttributeNames`), which it writes in an order that changes from one
    /// process to the next.
    json: bool = false,
    /// A call to the stand-in (`POST <path>` as its target): its headers but `host` and `content-length`, each
    /// `name: value` with the name in lower case, sorted and joined by newlines, exactly. A token request's
    /// `x-komira-app-credential` is left out here and kept, to be checked after the run (`checks.checkCredential`).
    headers: ?[]const u8 = null,
};

/// An event the function must answer with an error, and the error's message.
const Failing = struct { event: u32, message: []const u8 };

/// One run of the bootstrap: its function name, the events it is given in order, and every call it must make.
const Script = struct {
    function: []const u8,
    events: []const []const u8,
    calls: []const Call,
    /// Start the TLS front before this test's server and pass `--central-endpoint https://<its address>`, so that the
    /// login service and the notification service are the stand-in.
    central_endpoint: bool = false,
    /// The events answered with an error; every other one is answered with success.
    failing: []const Failing = &.{},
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
// The stage with `central`, its login service and notification service played by the stand-in.
//
// The bootstrap gets `--central-endpoint https://127.0.0.1:<front>`: the settings' `central_issuer_url`
// (`https://login.example.com`) becomes that origin, and `central_notifications_url` (`https://notify.example.com/v1`)
// that origin with its path `/v1`, to which the publish adds `/v1/notifications`.

const token_route = "POST /v1/identity/service-token";
const publish_route = "POST /v1/v1/notifications";

/// The service-token request's body: the stage's app as the caller, the notifications app as the audience (keys sorted).
const token_request_body = "{\"audience\":\"app_notifications\",\"callerDeploymentId\":\"app_mopm-beta\"}";

/// The service-token request while the `during`-th event is handled, answered with `token` living `lifetime` seconds.
/// Its credential is checked after the run. The stand-in mostly answers a lifetime of 60, which the notifier never
/// reuses (it keeps a token while `now + 60 < exp`), so each publish asks for its own token whatever the time the run
/// takes; reuse is held by `src/tokens_tests.rs`.
fn tokenRequest(comptime during: u32, comptime token: []const u8, comptime lifetime: []const u8) Call {
    return .{
        .target = token_route,
        .body = token_request_body,
        .during = during,
        .content_type = "application/json",
        .answer = "{\"token\":\"" ++ token ++ "\",\"audience\":\"app_notifications\",\"actingOrgId\":\"org_0123\",\"expiresInSeconds\":" ++ lifetime ++ "}",
        .headers = "content-type: application/json",
    };
}

/// The service-token request answered `status` with no token.
fn tokenRefused(comptime during: u32, comptime status: []const u8) Call {
    return .{
        .target = token_route,
        .body = token_request_body,
        .during = during,
        .content_type = "application/json",
        .answer = "{\"error\":\"not_found\"}",
        .status = status,
        .headers = "content-type: application/json",
    };
}

/// The publish of `body` with the service token `token`, answered `status`.
fn publish(comptime during: u32, comptime token: []const u8, comptime body: []const u8, comptime status: []const u8) Call {
    return .{
        .target = publish_route,
        .body = body,
        .during = during,
        .content_type = "application/json",
        .answer = "{}",
        .status = status,
        .headers = "authorization: Bearer " ++ token ++ "\ncontent-type: application/json",
    };
}

/// The `PutItem` that opens the episode `episode` of `alarm`, unless one is live.
fn openEpisode(comptime during: u32, comptime alarm: []const u8, comptime episode: []const u8) Call {
    return .{
        .target = "DynamoDB_20120810.PutItem",
        .body = "{\"TableName\":\"mopm-c-config\",\"Item\":{\"key\":{\"S\":\"alarm_episode#" ++ alarm ++ "\"},\"episode\":{\"N\":\"" ++
            episode ++ "\"},\"live\":{\"BOOL\":true}},\"ConditionExpression\":\"attribute_not_exists(#live)\"," ++
            "\"ExpressionAttributeNames\":{\"#live\":\"live\"}}",
        .during = during,
        .content_type = dynamo_json,
        .answer = "{}",
        .json = true,
    };
}

/// An SNS event of one record: `alarm` (the full name) changed to `state` at `time`.
fn snsEvent(comptime id: []const u8, comptime alarm: []const u8, comptime state: []const u8, comptime time: []const u8) []const u8 {
    return "{\"Records\":[" ++ snsRecord(id, alarm, state, time) ++ "]}";
}

/// The record of [`snsEvent`], its keys sorted: also the dead letter's record.
fn snsRecord(comptime id: []const u8, comptime alarm: []const u8, comptime state: []const u8, comptime time: []const u8) []const u8 {
    return "{\"EventSource\":\"aws:sns\",\"EventVersion\":\"1.0\",\"Sns\":{\"Message\":\"{\\\"AlarmName\\\":\\\"" ++ alarm ++
        "\\\",\\\"NewStateValue\\\":\\\"" ++ state ++ "\\\",\\\"StateChangeTime\\\":\\\"" ++ time ++
        "\\\"}\",\"MessageId\":\"" ++ id ++ "\",\"Type\":\"Notification\"}}";
}

/// The SQS record of [`sqsEvent`] carrying `body`, its keys sorted: the dead letter's record.
fn sqsRecord(comptime id: []const u8, comptime body: []const u8) []const u8 {
    return "{\"awsRegion\":\"us-east-1\",\"body\":\"" ++ body ++ "\",\"eventSource\":\"aws:sqs\"," ++
        "\"eventSourceARN\":\"arn:aws:sqs:us-east-1:account:mopm-c-notify\",\"messageId\":\"" ++ id ++ "\",\"receiptHandle\":\"h-" ++ id ++ "\"}";
}

/// `mopm-c-group-dlq-depth` went to `ALARM` at this time: its episode, in microseconds.
const group_alarm_at = "2026-12-05T10:15:30.123+0000";
const group_episode = "1796465730123000";

/// The publish body of the group dead-letter alarm's episode (`src/handler_tests.rs`, `notification`), keys sorted.
fn groupNotification(comptime resolve: []const u8) []const u8 {
    return "{\"body\":\"A message of the group queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.\"," ++
        "\"dedupeKey\":\"dead_letters:group-dlq-depth:" ++ group_episode ++ "\",\"kind\":\"dead_letters\",\"resolve\":" ++ resolve ++
        ",\"severity\":\"error\",\"sourceRef\":\"mopm-c-group-dlq-depth\",\"title\":\"A group message is in the dead-letter queue\"}";
}

/// The live row of that episode, as DynamoDB answers it.
const group_live_row = "{\"Item\":{\"key\":{\"S\":\"alarm_episode#group-dlq-depth\"},\"episode\":{\"N\":\"" ++ group_episode ++
    "\"},\"live\":{\"BOOL\":true}}}";

/// A `users` row linked to the person `https://login.example.com#u-<account>`.
fn linkedUser(comptime account: []const u8) []const u8 {
    return "{\"Item\":{\"github_id\":{\"S\":\"" ++ account ++ "\"},\"login\":{\"S\":\"https://login.example.com#u-" ++ account ++ "\"}}}";
}

const member_added = "{\\\"kind\\\":\\\"namespace_member_added\\\",\\\"namespace\\\":\\\"acme\\\",\\\"member\\\":101,\\\"actor\\\":202,\\\"at\\\":\\\"2026-12-05T10:00:00.000Z\\\"}";

fn tokenCreated(comptime token_id: []const u8) []const u8 {
    return "{\\\"kind\\\":\\\"api_token_created\\\",\\\"token_id\\\":\\\"" ++ token_id ++ "\\\",\\\"github_id\\\":101}";
}

/// The publish body of an `api_token_created` of account 101, linked to `u-101` (`src/account_handler_tests.rs`).
fn tokenCreatedNotification(comptime token_id: []const u8) []const u8 {
    return "{\"body\":\"A new mopm API token was created for your account. If you did not create it, revoke it.\"," ++
        "\"dedupeKey\":\"api_token_created:" ++ token_id ++ "\",\"kind\":\"api_token_created\"," ++
        "\"recipients\":[{\"iss\":\"https://login.example.com\",\"sub\":\"u-101\"}],\"resolve\":false,\"severity\":\"info\"," ++
        "\"sourceRef\":\"" ++ token_id ++ "\",\"title\":\"An API token was created for your account\"}";
}

/// The cold start of the stage with `central`: the settings, the key, the dead-letter queue.
const central_cold_start = [_]Call{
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
};

const publishes = Script{
    .function = "mopm-c-notifier",
    .central_endpoint = true,
    .events = &.{
        // 1. The group dead-letter alarm goes to ALARM.
        snsEvent("m-1", "mopm-c-group-dlq-depth", "ALARM", group_alarm_at),
        // 2. It goes back to OK.
        snsEvent("m-2", "mopm-c-group-dlq-depth", "OK", "2026-12-05T10:20:30.000+0000"),
        // 3. A member added by an owner: the member and the other owner are linked.
        sqsEvent("q-1", member_added),
    },
    .calls = &(central_cold_start ++ [_]Call{
        // 1. The episode opened, a token asked for with the app credential, the alarm published with it.
        openEpisode(1, "group-dlq-depth", group_episode),
        tokenRequest(1, "svc-p1", "60"),
        publish(1, "svc-p1", groupNotification("false"), "201 Created"),
        // 2. The live episode read; its resolve published with the same key; the episode ended.
        dynamo(
            2,
            "GetItem",
            "{\"TableName\":\"mopm-c-config\",\"Key\":{\"key\":{\"S\":\"alarm_episode#group-dlq-depth\"}},\"ConsistentRead\":true}",
            group_live_row,
        ),
        tokenRequest(2, "svc-p2", "60"),
        publish(2, "svc-p2", groupNotification("true"), "200 OK"),
        .{
            .target = "DynamoDB_20120810.UpdateItem",
            .body = "{\"TableName\":\"mopm-c-config\",\"Key\":{\"key\":{\"S\":\"alarm_episode#group-dlq-depth\"}}," ++
                "\"UpdateExpression\":\"SET #ended = :episode REMOVE #live\"," ++
                "\"ConditionExpression\":\"attribute_exists(#live) AND #episode = :episode\"," ++
                "\"ExpressionAttributeNames\":{\"#ended\":\"ended\",\"#live\":\"live\",\"#episode\":\"episode\"}," ++
                "\"ExpressionAttributeValues\":{\":episode\":{\"N\":\"" ++ group_episode ++ "\"}}}",
            .during = 2,
            .content_type = dynamo_json,
            .answer = "{}",
            .json = true,
        },
        // 3. The owners (202, the actor, and 303), the member and the other owner, ascending; one publish naming both.
        dynamo(
            3,
            "Query",
            "{\"TableName\":\"mopm-c-namespace_members\",\"ConsistentRead\":true,\"KeyConditionExpression\":\"#namespace = :namespace\"," ++
                "\"ExpressionAttributeNames\":{\"#namespace\":\"namespace\"},\"ExpressionAttributeValues\":{\":namespace\":{\"S\":\"acme\"}}}",
            "{\"Count\":2,\"ScannedCount\":2,\"Items\":[" ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"202\"},\"role\":{\"S\":\"owner\"}}," ++
                "{\"namespace\":{\"S\":\"acme\"},\"member\":{\"S\":\"303\"},\"role\":{\"S\":\"owner\"}}]}",
        ),
        userRead(3, "101", linkedUser("101")),
        userRead(3, "303", linkedUser("303")),
        tokenRequest(3, "svc-p3", "60"),
        publish(
            3,
            "svc-p3",
            "{\"body\":\"An owner of a mopm organization namespace added a member to it. You are that member or another owner of the namespace.\"," ++
                "\"dedupeKey\":\"namespace_member_added:acme:101:2026-12-05T10:00:00.000Z\",\"kind\":\"namespace_member_added\"," ++
                "\"recipients\":[{\"iss\":\"https://login.example.com\",\"sub\":\"u-101\"},{\"iss\":\"https://login.example.com\",\"sub\":\"u-303\"}]," ++
                "\"resolve\":false,\"severity\":\"info\",\"sourceRef\":\"acme\",\"title\":\"A member was added to a namespace\"}",
            "201 Created",
        ),
    }),
};

const answers = Script{
    .function = "mopm-c-notifier",
    .central_endpoint = true,
    .events = &.{
        // 1. The group dead-letter alarm, which the notification service answers 422.
        snsEvent("m-1", "mopm-c-group-dlq-depth", "ALARM", group_alarm_at),
        // 2. The index dead-letter alarm, which it answers 503.
        snsEvent("m-2", "mopm-c-index-dlq-depth", "ALARM", "2026-12-05T10:20:30.000+0000"),
        // 3. A token created, which it answers 401, then 201.
        sqsEvent("q-1", tokenCreated("tok_e2e_1")),
        // 4. Another, which it answers 401 twice.
        sqsEvent("q-2", tokenCreated("tok_e2e_2")),
        // 5. The stalled alarm, whose token the login service answers 404.
        snsEvent("m-3", "mopm-c-group-stalled", "ALARM", "2026-12-05T10:25:30.000+0000"),
    },
    .failing = &.{.{ .event = 2, .message = "the notification service answered 503" }},
    .calls = &(central_cold_start ++ [_]Call{
        // 1. A 4xx other than 401: the record goes to the dead-letter queue at once, and is not sent again.
        openEpisode(1, "group-dlq-depth", group_episode),
        tokenRequest(1, "svc-a1", "60"),
        publish(1, "svc-a1", groupNotification("false"), "422 Unprocessable Entity"),
        sendMessage(1, "{\"Records\":[" ++ snsRecord("m-1", "mopm-c-group-dlq-depth", "ALARM", group_alarm_at) ++ "]}"),
        // 2. A 5xx: the event fails (SNS delivers it again); no dead letter, no second send.
        openEpisode(2, "index-dlq-depth", "1796466030000000"),
        tokenRequest(2, "svc-a2", "60"),
        publish(
            2,
            "svc-a2",
            "{\"body\":\"A message of the index queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.\"," ++
                "\"dedupeKey\":\"dead_letters:index-dlq-depth:1796466030000000\",\"kind\":\"dead_letters\",\"resolve\":false," ++
                "\"severity\":\"error\",\"sourceRef\":\"mopm-c-index-dlq-depth\",\"title\":\"An index message is in the dead-letter queue\"}",
            "503 Service Unavailable",
        ),
        // 3. A 401: the held token (one the notifier would still reuse, 300 seconds) is dropped, a new one asked for,
        //    and the notification sent once more with it.
        userRead(3, "101", linkedUser("101")),
        tokenRequest(3, "svc-a3", "300"),
        publish(3, "svc-a3", tokenCreatedNotification("tok_e2e_1"), "401 Unauthorized"),
        tokenRequest(3, "svc-a4", "60"),
        publish(3, "svc-a4", tokenCreatedNotification("tok_e2e_1"), "201 Created"),
        // 4. A second 401 is a 4xx like any other: the record goes to the dead-letter queue.
        userRead(4, "101", linkedUser("101")),
        tokenRequest(4, "svc-a5", "60"),
        publish(4, "svc-a5", tokenCreatedNotification("tok_e2e_2"), "401 Unauthorized"),
        tokenRequest(4, "svc-a6", "60"),
        publish(4, "svc-a6", tokenCreatedNotification("tok_e2e_2"), "401 Unauthorized"),
        sendMessage(4, "{\"Records\":[" ++ sqsRecord("q-2", tokenCreated("tok_e2e_2")) ++ "]}"),
        // 5. A 4xx from the login service: the record goes to the dead-letter queue at once; nothing is published.
        openEpisode(5, "group-stalled", "1796466330000000"),
        tokenRefused(5, "404 Not Found"),
        sendMessage(5, "{\"Records\":[" ++ snsRecord("m-3", "mopm-c-group-stalled", "ALARM", "2026-12-05T10:25:30.000+0000") ++ "]}"),
    }),
};

// ---------------------------------------------------------------------------------------------------------------------
// The fake: the Lambda runtime API and the AWS endpoint on one loopback server, the stand-in behind the TLS front.

/// A test CA (EC P-256), the only root the function trusts (`SSL_CERT_FILE`): the same certificate as
/// service/lambda/aws/tests/fixtures/ca.pem. The build's workers have no system roots, and a stage with `central`
/// builds its HTTPS client from them at cold start. It issued the certificate of the TLS front, the one server here
/// the function connects to over HTTPS.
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
    /// The `x-komira-app-credential` of each service-token request, in order.
    credentials: std.ArrayList([]u8),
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

/// Whether `body` is the body `call` wants: byte for byte, or as JSON when the call says so.
fn bodyMatches(gpa: std.mem.Allocator, call: Call, body: []const u8) bool {
    if (!call.json) return std.mem.eql(u8, call.body, body);
    const want = std.json.parseFromSlice(std.json.Value, gpa, call.body, .{}) catch return false;
    defer want.deinit();
    const got = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch return false;
    defer got.deinit();
    return checks.jsonEqual(want.value, got.value);
}

/// One call the script holds, by `target` (an AWS call's `X-Amz-Target`, or the stand-in's `POST <path>` with its
/// request's `head`): answered when it is the script's next call, made during the event the script says, with the
/// body (and a stand-in call's headers) as the script says; anything else fails the test. A token request's
/// credential is kept for `checks.checkCredential`.
fn scriptedCall(state: *State, stream: std.net.Stream, target: []const u8, head: ?[]const u8, body: []const u8) !void {
    var credential: ?[]const u8 = null;
    const headers: ?[]u8 = if (head) |h| try checks.standInHeaders(state.gpa, h, &credential) else null;
    const credential_copy: ?[]u8 = if (credential) |c| try state.gpa.dupe(u8, c) else null;
    state.mu.lock();
    const i = state.calls_made;
    const calls = state.script.calls;
    if (i < calls.len and std.mem.eql(u8, calls[i].target, target) and bodyMatches(state.gpa, calls[i], body) and
        calls[i].during == state.nexts and
        (calls[i].headers == null) == (headers == null) and
        (headers == null or std.mem.eql(u8, calls[i].headers.?, headers.?)) and
        (std.mem.eql(u8, target, token_route)) == (credential != null))
    {
        state.calls_made += 1;
        var kept: std.mem.Allocator.Error!void = {};
        if (credential_copy) |c| kept = state.credentials.append(c);
        state.mu.unlock();
        try kept;
        return reply(stream, state.gpa, calls[i].status, calls[i].content_type, calls[i].answer);
    }
    const what = if (i < calls.len)
        try std.fmt.allocPrint(state.gpa, "call {d}, during event {d}: {s} {s}\n  headers: {?s} (credential: {})\n  wanted, during event {d}: {s} {s}\n  headers: {?s}", .{
            i, state.nexts, target, body, headers, credential != null, calls[i].during, calls[i].target, calls[i].body, calls[i].headers,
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

/// A post to the runtime API: an invocation's response or error is kept, and the last one ends the wait; an error post
/// of the start, or anything else, fails the test.
fn runtimePost(state: *State, stream: std.net.Stream, path: []const u8, body: []u8) !void {
    state.mu.lock();
    const invocation = std.mem.startsWith(u8, path, "/2018-06-01/runtime/invocation/");
    if (invocation and (std.mem.endsWith(u8, path, "/response") or std.mem.endsWith(u8, path, "/error"))) {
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
            try scriptedCall(state, stream, headerValue(head, "x-amz-target").?, null, body);
        } else if (std.mem.eql(u8, method, "POST") and std.mem.startsWith(u8, path, "/v1/")) {
            // The login service's and the notification service's routes, reached through the TLS front.
            const target = try std.fmt.allocPrint(state.gpa, "POST {s}", .{path});
            defer state.gpa.free(target);
            try scriptedCall(state, stream, target, head, body);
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
        .credentials = std.ArrayList([]u8).init(gpa),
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

    // With the stand-in: the TLS front before this server, through which the login service's and the notification
    // service's calls reach it. Its one line on stdout is where it listens, once it does; it stops when its stdin closes
    // or it is killed.
    var argv = std.ArrayList([]const u8).init(a);
    try argv.append(exe);
    var front: ?std.process.Child = null;
    defer if (front) |*f| {
        _ = f.kill() catch {};
    };
    if (script.central_endpoint) {
        const front_exe = try std.process.getEnvVarOwned(a, "TLS_FRONT");
        front = std.process.Child.init(try a.dupe([]const u8, &.{ front_exe, "--to", host }), a);
        front.?.stdin_behavior = .Pipe;
        front.?.stdout_behavior = .Pipe;
        front.?.stderr_behavior = .Inherit;
        try front.?.spawn();
        const front_addr = try front.?.stdout.?.reader().readUntilDelimiterAlloc(a, '\n', 64);
        try argv.appendSlice(&.{ "--central-endpoint", try std.fmt.allocPrint(a, "https://{s}", .{front_addr}) });
    }

    // This test's clock before the bootstrap starts and after it is done: each credential's `iat`, the function's own
    // reading, comes between them. An order of events, not a time limit.
    const started_s = std.time.timestamp();
    var child = std.process.Child.init(argv.items, a);
    child.env_map = &env;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const watcher = try std.Thread.spawn(.{}, watchChild, .{ state, child.stdout.? });

    // Wait for a progress event, not for a clock: the last response post, anything unexpected, or the bootstrap
    // ending. Kill with the pid still unreaped (child.wait reaps it after the join).
    state.finished.wait();
    const done_s = std.time.timestamp();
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
        const failing: ?Failing = for (script.failing) |f| {
            if (f.event == n) break f;
        } else null;
        if (failing) |f| {
            const want = try std.fmt.allocPrint(a, "/2018-06-01/runtime/invocation/inv-{d}/error", .{n});
            try std.testing.expectEqualStrings(want, path);
            try checks.checkError(a, body, f.message);
        } else {
            const want = try std.fmt.allocPrint(a, "/2018-06-01/runtime/invocation/inv-{d}/response", .{n});
            try std.testing.expectEqualStrings(want, path);
            try std.testing.expectEqualStrings(expected_response, body);
        }
    }
    if (state.calls_made != script.calls.len) {
        const next = script.calls[state.calls_made];
        std.debug.print("{d} of {d} calls made; the next, during event {d}: {s} {s}\n", .{
            state.calls_made, script.calls.len, next.during, next.target, next.body,
        });
        return error.MissingCall;
    }
    var token_requests: usize = 0;
    for (script.calls) |c| {
        if (std.mem.eql(u8, c.target, token_route)) token_requests += 1;
    }
    try std.testing.expectEqual(token_requests, state.credentials.items.len);
    for (state.credentials.items) |c| try checks.checkCredential(a, c, started_s, done_s);
}

test "bootstrap takes an alarm event on a stage without central and reads nothing but its settings" {
    try run(&not_hooked_in);
}

test "bootstrap on a stage with central reads its key and queue at start, reads episodes and recipients, and dead-letters refused records" {
    try run(&hooked_in);
}

test "bootstrap with --central-endpoint asks the login service for a token with its signed credential and publishes an alarm, its resolve and an account event with it" {
    try run(&publishes);
}

test "bootstrap with --central-endpoint dead-letters a 422, fails the event on a 503, sends once more after a 401, dead-letters a second 401 and a 404 of the login service" {
    try run(&answers);
}
