# fn_notifier

The stage's alarm notifier (`docs/design/central-login-and-notifications.md`, section 4.1). Each of the stage's eight CloudWatch
alarms sends its `ALARM` and `OK` transitions to the SNS topic `mopm-<stage>-alarms`; this function takes the topic's messages and
publishes them to the environment's notification service. The library holds everything; `src/main.rs` calls
`fn_notifier::runtime::main` and nothing else (the executable is `fn_notifier`, `bootstrap` in the deployment package).

**A stage without a `central` block is not hooked in.** The function reads the stage's `stage_settings` item at cold start and, when
it has no `central_*` attributes, takes every message and answers it with success: it reads no secret, writes no row, sends no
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
| a 5xx, no connection, or no whole answer in 10 seconds, from either call; a fault of the table | fails the event: Lambda delivers it again, and after its retries moves it to `mopm-<stage>-notifier-dlq` |
| a 401 from the publish | drops the token, gets a new one, sends once more; a second 401 is handled as the next row |
| any other 4xx from either call; a message that is not one of the stage's alarms | logs the reason and sends the record to `mopm-<stage>-notifier-dlq` at once (the body is the SNS event with that record) |

A cold start on a hooked-in stage stops by name when the key's secret is missing, empty or not a P-256 scalar, when the queue cannot be
found, or when the HTTPS client cannot be built. Each record's outcome is one log line (`tracing`, JSON lines); no token, credential or
key is logged.

## Modules

| module | what |
|---|---|
| `alarm` | the eight alarms, their kinds and fixed text; the CloudWatch message; the dedupe key |
| `episodes` | `Episodes`: the episode rows (`start`, `live`, `end`) on DynamoDB |
| `credential` | `AppKey`: the key from its secret, its key id, the signed credential |
| `tokens` | `ServiceTokens`: the service-token request and the held token |
| `publish` | `Notification` and `Publisher`: the publish and its one retry after a 401 |
| `call` | `Failure`: what a status or a missing answer means for the message; the 10-second timeout |
| `dead_letters` | `DeadLetters`: `SendMessage` to the notifier's queue |
| `handler` | `Notifier`: one SNS event, record by record, and each record's `Outcome` |
| `startup` | `cold_start`: the settings, then (with `central` only) the key, the queue and the HTTPS client |
| `clock`, `runtime` | the system clock; `AWS_LAMBDA_FUNCTION_NAME` (the one variable read), the SDK clients, `lambda_runtime::run` |

The function's role may `GetItem` the `stage_settings` item and `GetItem`, `PutItem` and `UpdateItem` the `alarm_episode#*` rows of
`config` (`tests/fixtures/role_grants.json`, which the stack's test also holds), read its key's secret, and `GetQueueUrl` and
`SendMessage` on its dead-letter queue.

## Tests

| where | what |
|---|---|
| `src/alarm_tests.rs` | the alarm table, the fixed text, the notification's body, the key and its length; the message read and each refusal |
| `src/credential_tests.rs` | the credential's header and claims byte for byte and its signature under the key; the key id; each refused key |
| `src/tokens_tests.rs` | the service-token request; reuse until 60 seconds before expiry; each failure of the route; a reply without a token |
| `src/handler_tests.rs` | section 4.1's behaviours and its failure table against scripted services, a fake DynamoDB with the role's grants and a fake SQS |
| `src/startup_tests.rs` | a stage without `central` takes each message and calls nothing; a hooked-in stage's start, and each missing piece by name |
| `tests/runtime_test.rs` | the process entry on a stage without `central`: two alarm events answered with success, and one call, the settings item |
| `tests/main_test.rs` | the executable run as a process with a malformed function name exits with a failure |
| `e2e_test.zig` | the release executable on a stage without `central`: one alarm event, the answer and the calls exactly |

Each file of `tests/` that sets the process's environment holds one test. Everything is on loopback with ports from the system; the
login service and the notification service are scripted in memory.
