# fn_notifier

The stage's notifier (`docs/design/central-login-and-notifications.md`, sections 4.1 and 4.2). Each of the stage's eight CloudWatch
alarms sends its `ALARM` and `OK` transitions to the SNS topic `mopm-<stage>-alarms`; the API sends account events (a member added to
or removed from a namespace, an API token created) to the SQS queue `mopm-<stage>-notify`. This function takes the messages of both
and publishes them to the environment's notification service. The library holds everything; `src/main.rs` calls
`fn_notifier::runtime::main` with its arguments and nothing else (the executable is `fn_notifier`, `bootstrap` in the deployment
package).

**A stage without a `central` block is not hooked in.** The function reads the stage's `stage_settings` item at cold start and, when
it has no `central_*` attributes, takes every message (SNS or SQS) and answers it with success: it reads no secret, writes no row, sends no
dead letter and makes no HTTPS call. The alarms themselves are unchanged in CloudWatch whatever the notifier does.

## What it publishes

| alarm (`mopm-<stage>-...`) | kind | severity |
|---|---|---|
| `native-mirror-failed` | `native_mirror_failed` | error |
| `validate-dlq-depth`, `index-dlq-depth`, `group-dlq-depth` | `dead_letters` | error |
| `group-invariant` | `group_invariant` | critical |
| `group-pending-rows` | `group_pending_rows` | warning |
| `group-oldest-active` | `group_stalled` | warning |
| `group-stalled` | `group_stalled` | error |

A publish is `POST {central_notifications_url}/v1/notifications` with `kind`, `severity`, a fixed `title` and `body` per alarm
(`src/alarm.rs`; nothing of the alarm's message is copied), `sourceRef` the alarm's CloudWatch name, `dedupeKey`
`<kind>:<alarm>:<episode>` (`<alarm>` without `mopm-<stage>-`, `<episode>` the time of the `ALARM` transition in microseconds) and
`resolve`. No `link`, no `recipients`.

- **`ALARM`**: writes `alarm_episode#<alarm>` in `mopm-<stage>-config` (`episode`, `live`), on the condition that the alarm has no live
  row, so a repeated `ALARM` keeps the first episode; then publishes the live episode's key.
- **`OK`**: reads the live episode; with none it publishes nothing. Otherwise it publishes `resolve: true` with the same key, then
  ends the row (removes `live`, records `ended`). Rows are never deleted.
- **Any other state** is taken and nothing is done.

## Account events

The queue is a standard SQS queue taken by an event source mapping with batch size 1, so a failed invocation fails one message. A
record with `eventSource` `aws:sqs` and a string `body` is one account event, a JSON object (`src/account.rs`); a record with an `Sns`
member is an alarm; any other record goes to the dead-letter queue at once. Members the function does not read are ignored.

| `kind` | message members | title | `sourceRef` | `dedupeKey` |
|---|---|---|---|---|
| `namespace_member_added` | `namespace`, `member`, `actor`, `at` | A member was added to a namespace | the namespace | `namespace_member_added:<namespace>:<member>:<at>` |
| `namespace_member_removed` | `namespace`, `member`, `actor`, `at` | A member was removed from a namespace | the namespace | `namespace_member_removed:<namespace>:<member>:<at>` |
| `api_token_created` | `token_id`, `github_id` | An API token was created for your account | the token's id | `api_token_created:<token_id>` |

`member`, `actor` and `github_id` are GitHub account ids (numbers). All three kinds are `info`, with a fixed `title` and `body`
(nothing of the message is copied but the `sourceRef` and the key), `resolve` false and no `link`. The publish names its
`recipients` as `{iss, sub}` pairs, in ascending account-id order:

- a member kind: the `member` account and every owner of the namespace at publish time (a `Query` of the namespace's partition of
  `mopm-<stage>-namespace_members`, every page, rows whose `role` is `owner`), less the `actor`;
- `api_token_created`: the `github_id` account.

Each account becomes a person through its `mopm-<stage>-users` row (`GetItem`, key `github_id` as a string): the `login` attribute
(`<iss>#<sub>`, split at the first `#`) when the row has no `login_removed_at`. An account with no row, no `login` or a removed one is
skipped. With no person left nothing is published (the outcome is `NoRecipients`). Both reads are strongly consistent. Failures follow
the table below: a 5xx, no answer or a fault of either table fails the invocation (after 3 receives the queue moves the message to
`mopm-<stage>-notifier-dlq`); a body that is not JSON, an unknown `kind` or a missing member of its kind, and any other 4xx, send the
record to the dead-letter queue at once (the body is `{"Records":[record]}`).

## Service tokens

The function signs its app credential, an ES256 token whose `iss`, `sub` and `aud` are `central_app_id` (`sub_kind` `service`,
`org` the nil UUID, 300 seconds, `kid` the base64url SHA-256 of the public key's `x || y`), with the P-256 scalar in the secret
`mopm/<stage>/app-credential-key` (base64url, no padding). It sends it in `x-komira-app-credential` to
`POST {central_issuer_url}/v1/identity/service-token` with `{"callerDeploymentId": central_app_id, "audience":
central_notifications_app_id}`, and reuses the token it gets while `now + 60 < exp` (`exp` is the clock's reading when it asked, plus
`expiresInSeconds`).

## Failure

| what fails | the function |
|---|---|
| a 5xx, no connection, or no whole answer in 10 seconds, from either call; a fault of a table | fails the event: Lambda delivers it again, and after its retries moves it to `mopm-<stage>-notifier-dlq` |
| a 401 from the publish | drops the token, gets a new one, sends once more; a second 401 is handled as the next row |
| any other 4xx from either call; a message that is not one of the stage's alarms or account events | logs the reason and sends the record to `mopm-<stage>-notifier-dlq` at once (the body is the event with that record) |

A cold start on a hooked-in stage stops by name when the key's secret is missing, empty or not a P-256 scalar, when the queue cannot be
found, or when the HTTPS client cannot be built. Each record's outcome is one log line (`tracing`, JSON lines); no token, credential or
key is logged.

## The flag

Lambda passes no argument, and then the login service and the notification service are where the stage's settings say. One
optional flag is for the end-to-end test only:

- `--central-endpoint https://<host>[:<port>]` replaces the origin (scheme, host and port) of both `central_issuer_url` and
  `central_notifications_url` with the one given, and keeps their paths. Only `e2e_test.zig` passes it, to reach its stand-in of
  both services on loopback; nothing passes it on Lambda. The HTTPS client still checks that origin's certificate against the
  system's roots. The stage's settings keep refusing a port in the `central_*` URLs and gain no key: this flag is the only way to
  a port, and no environment variable does the same.

A value that is not `https://` followed by a host and an optional port, with nothing after them, any other argument, the flag
without a value, or the flag twice stops the start: the log line names it and the process exits with a failure before it reads
its name or makes any call.

## Modules

| module | what |
|---|---|
| `alarm` | the eight alarms, their kinds and fixed text; the CloudWatch message; the dedupe key |
| `account` | the three account events, their fixed text; the queue's message; the key and the request body |
| `recipients` | `Recipients`: the owners of a namespace and the person an account is linked to, on DynamoDB |
| `episodes` | `Episodes`: the episode rows (`start`, `live`, `end`) on DynamoDB |
| `credential` | `AppKey`: the key from its secret, its key id, the signed credential |
| `tokens` | `ServiceTokens`: the service-token request and the held token |
| `publish` | `Notification` (an alarm's body) and `Publisher`: the publish of any body and its one retry after a 401 |
| `call` | `Failure`: what a status or a missing answer means for the message; the 10-second timeout |
| `dead_letters` | `DeadLetters`: `SendMessage` to the notifier's queue |
| `handler` | `Notifier`: one SNS or SQS event, record by record, and each record's `Outcome` |
| `args` | the command line: none on Lambda; `--central-endpoint` in the end-to-end test |
| `startup` | `cold_start`: the settings, then (with `central` only) the key, the queue and the HTTPS client; the flag's origin |
| `clock`, `runtime` | the system clock; `AWS_LAMBDA_FUNCTION_NAME` (the one variable read), the SDK clients, `lambda_runtime::run` |

The function's role may `GetItem` the `stage_settings` item and `GetItem`, `PutItem` and `UpdateItem` the `alarm_episode#*` rows of
`config`, `Query` `namespace_members` and `GetItem` `users` (`tests/fixtures/role_grants.json`, which the stack's test also holds),
read its key's secret, take the notify queue's messages, and `GetQueueUrl` and
`SendMessage` on its dead-letter queue.

## Tests

| where | what |
|---|---|
| `src/alarm_tests.rs` | the alarm table, the fixed text, the notification's body, the key and its length; the message read and each refusal |
| `src/credential_tests.rs` | the credential's header and claims byte for byte and its signature under the key; the key id; each refused key |
| `src/tokens_tests.rs` | the service-token request; reuse until 60 seconds before expiry; each failure of the route; a reply without a token |
| `src/account_tests.rs` | the three kinds and their fixed text; the message read, its keys, and each refusal of it |
| `src/account_handler_tests.rs` | section 4.2's behaviours: each kind's exact publish, who is told and who is not, no linked recipient, and the failure table |
| `src/handler_tests.rs` | section 4.1's behaviours and its failure table against scripted services, a fake DynamoDB with the role's grants and a fake SQS |
| `src/args_tests.rs` | the command line: no flag, an https origin, each value that is not one, anything else refused, each refusal's message; the origin replaced and the path kept |
| `src/startup_tests.rs` | a stage without `central` takes each SNS or SQS message and calls nothing; a hooked-in stage reads the stage's own `namespace_members` and `users`; a hooked-in stage's start, and each missing piece by name; both services moved to the flag's origin with their paths, or left where the settings say |
| `tests/runtime_test.rs` | the process entry on a stage without `central`: two alarm events answered with success, and one call, the settings item |
| `tests/main_test.rs` | the executable run as a process with a malformed function name, or with a command line it does not take, exits with a failure and logs why, and calls nothing |
| `e2e_test.zig`, `e2e_checks.zig` | the release executable on a stage without `central` (one alarm event) and on a stage with `central` (its cold start, an `OK` with no live episode, account events with no linked recipient, and four refused records dead-lettered); then, with `--central-endpoint` and a stand-in of the login service and the notification service behind `mopm_testing`'s TLS front, an alarm, its resolve and an account event published, and each answer of the services (422, 503, 401 then 201, 401 twice, a 404 of the login service): each answer, every call in order and byte for byte, and each app credential's header, claims and signature |

Each file of `tests/` that sets the process's environment holds one test. Everything is on loopback with ports from the system; the
login service and the notification service are scripted in memory in the unit tests and played by `e2e_test.zig`'s stand-in in the
end-to-end test. The end-to-end test sets `SSL_CERT_FILE` in the executable's environment to the test CA: the HTTPS library
(rustls-native-certs) reads it in place of the system's roots, and the function's own code reads no such variable.
