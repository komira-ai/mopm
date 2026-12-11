# mopm in Mojo (superseded): the inventory of the website's Rust functions

Status: **superseded; the port this page planned is stopped.** The four functions of the website, `web-session`,
`web-login`, `tutorial-sandbox` and `notifier`, stay in Rust: the Rust crates, the Cargo workspace (`Cargo.toml`) and the
function zips stay, and the `mopm` command line stays Zig. Only the inventory on this page is still accurate: what the
Rust functions do ("The inventory", section 2.2, section 3.1), their external contracts (sections 1.1 and 5.1) and
their tests (section 5.3), with the appendix that says how the numbers were measured. "The inventory", section 2.2 and
the appendix are kept as they were written; sections 1.1, 5.1 and 5.3 are kept less the sentences that only planned the
port. Where kept text speaks of the port (a Mojo home, a disposition, "the port of this page" and its line count, what
the Mojo would do), or cites a step (K or L), a decision (D) or an open question, that belongs to the stopped port and
no longer applies; where the Rust that no function reaches goes is not decided by this page. Section 4 keeps what step
L0 built. Every other section is one line saying it no longer applies. The page is kept, with its section numbers,
because other pages link to it.

What exists today from the port is step L0: the Mojo toolchain in `toolchains/BUCK` and the package
`service/mojo/mopm_web` (section 4). Whether they stay is a separate decision. Whether the registry API
(`service/api`, TypeScript) moves to Mojo is not decided: [mojo-registry-api.md](mojo-registry-api.md) is a proposal.

## The inventory

All of this repository's Rust is one Cargo workspace (`Cargo.toml`), 12 crates and 44,503 lines of `.rs`, which is the
1,581,676 bytes GitHub's language count names Rust (`git ls-files '*.rs' | xargs cat | wc -c`). There is no Rust anywhere
else in the tree (`git ls-files '*.rs' | grep -v -e '^service/lambda/' -e '^tools/lambda/'`: none). The production lines
are measured with the command of the appendix, at the commit this page was written on.

| Crate | What it is | Kind | Ships in | Production lines | All lines | Mojo home |
|---|---|---|---|---:|---:|---|
| `service/lambda/fn_web_session` | `GET /api/v2/auth/web/session`, `POST /api/v2/auth/web/logout` | function | `web-session` | 287 | 2,072 | `mopm_fn_web_session` (step L6) |
| `service/lambda/fn_web_login` | the site's GitHub sign-in: `GET /api/v2/auth/web/start` and `/callback` | function | `web-login` | 1,108 | 4,670 | `mopm_fn_web_login` (L8) |
| `service/lambda/fn_tutorial_sandbox` | `POST /api/v2/tutorial/sandbox`: an E2B sandbox for the site's tutorial | function | `tutorial-sandbox` | 665 | 2,570 | `mopm_fn_tutorial_sandbox` (L10) |
| `service/lambda/fn_notifier` | alarm and account notices to the login service's notification service (SNS and SQS events) | function | `notifier` | 1,661 | 4,329 | `mopm_fn_notifier` (L12) |
| `service/lambda/e2b` (`mopm_e2b`) | E2B's create-sandbox call | library | `tutorial-sandbox` | 262 | 882 | folded into `mopm_fn_tutorial_sandbox` (L10) |
| `service/lambda/web` (`mopm_web`) | API Gateway adapter, cookies, edge and CSRF checks, the session, the error envelope, the stage settings | library | all four | 1,228 | 3,669 | `mopm_web` (L5) |
| `service/lambda/aws` (`mopm_aws`) | the DynamoDB, S3, SQS, CloudFront and Secrets Manager adapters; outbound HTTPS | library | all four | 2,187 | 5,277 | `mopm_registry_aws` (L4); 1,053 lines have no function caller (section 2.2) |
| `service/lambda/core` (`mopm_core`) | the registry's pure rules: the error catalogue, tokens, CSRF, `return_to`, versions, records, the index | library | all four (through `mopm_web`) | 1,804 | 4,881 | `mopm_registry_core` (L2); 966 lines have no function caller |
| `service/lambda/ports` (`mopm_ports`) | the traits the functions are written against, and their records | library | all four | 889 | 1,430 | `mopm_registry_ports` (L3); 388 lines have no function caller |
| `service/lambda/validate` (`mopm_validate`) | a Rust port of the TypeScript package validator, held to `tests/validator_corpus` | library | **nothing**: no crate depends on it, no zip holds it | 2,160 | 4,524 | none on this page: not shipped (D3, open question 1) |
| `service/lambda/testing` (`mopm_testing`) | in-memory ports, contract suites, loopback fakes of DynamoDB, GitHub and E2B | test support | nothing (a dev-dependency only) | 4,874 | 9,539 | `mopm_registry_testkit` takes the parts the Mojo tests need (L3, D14) |
| `tools/lambda` (`mopm_canary`) | a canary handler that proves the Rust build links AWS-LC | build tooling | nothing ("Nothing deploys it", `tools/lambda/README.md`) | 45 | 660 | none: deleted with the Rust tree (L14, D15) |
| **Total** | | | | **17,170** | **44,503** | |

**What ships.** Four Lambda functions are Rust: `web-session`, `web-login`, `tutorial-sandbox` and `notifier`, each a
`provided.al2023` custom runtime on x86_64 whose zip holds one file, `bootstrap`
(`service/infra/stacks/lib/rust-function.ts:172-181`; `tools/lambda/lambda.bzl`). They ship with the five libraries
above: 10,091 production lines in all. Of those, 2,407 are reached by no function today (the registry store and publish
adapters and traits, the S3, SQS and CloudFront adapters, the package and publish records, and `mopm_core`'s records,
index and display rules: the (e) rows of section 2.2), because the Rust tree is also the
foundation of a port of the TypeScript registry API that has not deployed anything yet
([tutorial-sign-in.md](tutorial-sign-in.md), "What exists today"; `service/docs/runbook.md`, "Cutting over to the Rust
port"). So the port of this page is 7,684 lines of shipped Rust.

**What does not ship.** `mopm_validate` (2,160) is the next piece of that TypeScript-to-Rust port, with no caller; the
validator that runs is TypeScript (`service/api/src/publish/validator.ts`). `mopm_testing` (4,874) is test code.
`tools/lambda` holds 45 lines of a canary that is never deployed; the packaging tools beside it (`zip_pack`, `zip_check`,
`zip_bundle`) are Zig.

**The rest of mopm, for scale** (`git ls-files '<dir>/*.<ext>' | xargs cat | wc -l`, all lines). Shipped and not Rust:
the command line `mopm` in Zig (`src/`, 60,858), and the registry API in TypeScript (`service/api/src`, 18,929, seven
Node.js functions: the API, the index reader, the validator, the indexer, the group validator and sweeper, the native
mirror; `service/infra/stacks/lib/api-stack.ts`, `publish-stack.ts`). Not shipped: the fake registry (`registry/`, Zig,
10,422), the tools (`tools/`, Zig, 17,076), the CDK apps (`service/infra`, TypeScript), the site's TypeScript
(`site/src`, 5,753, which runs in browsers). The Zig is build and test tooling or the command line, which this page does
not move. The TypeScript registry is the larger shipped server code; this page does not port it, and open question 1
says what to do with it.

## How this page is written

How the facts were found. **Measured:** every line count on this page, with the command of the appendix. This
repository keeps most of its Rust tests in `#[cfg(test)]` modules whose files are named `*_tests.rs` or `test_support.rs`
or pulled in by `#[path]`, so the rule of the sibling pages (file names only) would count about 1.6 times the production
code here; the appendix gives the rule this page uses and why. The module rows of each crate add up to that crate's
count. **Read:** each row names the file or the search it rests on. Nothing was measured on a running function.

## 1. The end state

No longer applies: the functions stay in Rust. Their external contracts are listed in 1.1.

### 1.1 The external contracts

What the four functions present to the outside:

- The routes, their methods, status codes, headers, cookies and bodies (`spec/api/openapi-v2.yaml`;
  `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json`; the error catalogue's `tests/contract/api/errors.json`).
- The tables and their rows: `users`, `tokens`, `namespaces`, `web_logins`, and the `config` table's `stage_settings` item
  and `alarm_episode#<alarm>` rows. The TypeScript registry reads the same rows.
- The secrets and their JSON: `mopm/<stage>/edge-origin`, `github-oauth`, `e2b`, `app-credential-key`.
- The roles: each function's grants (`service/lambda/*/tests/fixtures/*grants.json`, held by the stack's tests). A
  function that makes a call outside them fails its end-to-end test.
- The configuration: the variables Lambda sets (`AWS_LAMBDA_RUNTIME_API`, `AWS_LAMBDA_FUNCTION_NAME`) and the
  provider-standard `AWS_*` credentials, region and endpoint. `tutorial-sandbox` takes one flag, `--aws-endpoint-url`.
  `SSL_CERT_FILE`, which only the end-to-end tests set, is read by the `rustls-native-certs` library, not by mopm's code.
- The deployment: the CDK construct (`rust-function.ts`: `provided.al2023`, x86_64, 256 MB, the timeouts), the
  `function_zips` bundle with its `sums` file, the `promote.yml` chain (beta, gamma, prod at one commit), the checks of
  `deploy.yml` (`check-zips` before, `check-deployed` after).
- The zip: one entry named `bootstrap`, stored, mode 0755, fixed time (`tools/lambda/zip_check.zig`).

## 2. The package map

No longer applies, except section 2.2, which is kept as the inventory of every module.

### 2.1 The komira packages: one list with the three sibling pages

No longer applies.

### 2.2 Every Rust crate and every module

What each module of the workspace does, with its production lines; the workspace has 17,170 production lines in 12
crates (measured). The "Disp." and "Goes to" columns, and the steps and decisions the notes cite, are the stopped port's
and no longer apply.

**`service/lambda/fn_web_session`: 287 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `handler`, `startup` | 161 | d | `mopm_fn_web_session` | Routes before checks (`handler.rs:59-63`): an unknown route is `route_not_found` 404. The session answer is `{csrf, expires_at, login}`; logout revokes the row and clears the cookie. |
| `runtime`, `main`, `lib`, `clock` | 126 | a | `app_entry` (c), `aws_lambda_http` (b), `log`, `clock` (b) | `runtime::main` always exits with failure, because the loop only ends on an error (`runtime.rs:71-82`); `app_entry`'s `serve` keeps that. |

**`service/lambda/fn_web_login`: 1,108 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| The flow: `start`, `callback`, `login`, `outcome` | 441 | d | `mopm_fn_web_login`; `crypto`, `encoding` | PKCE S256, three 32-byte randoms, the `web_logins` row by `sha256(txn)`, single-use consume, constant-time state compare (`callback.rs:122-126`), the 2FA rule, the user, namespace and session rows "as the device login does" (`tests/fixtures/device_login_rows.json`, held by the TypeScript test too). `login.rs` and `outcome.rs` are read as data by the site's tests (step L1). |
| GitHub: `github`, `oauth` | 286 | d | `mopm_fn_web_login`; `http_client` (b), `encoding` (b: K64), `json` | `POST /login/oauth/access_token`, `GET /user`, 8 s each, `User-Agent: mopm-registry`; the OAuth secret's Debug redacts the client secret, and the Mojo type has no way to print it. |
| `handler` | 128 | d | `mopm_fn_web_login`; `mopm_web` | The edge check first, then the route; one log line per request with `message, request_id, outcome, reason, github_id`. |
| `runtime`, `main`, `lib` | 253 | a | `app_entry`, `aws_lambda_http` (b), `aws_core`, `crypto` | Its own `DynamoConfigTable` and `SystemClock` copies (`runtime.rs:39-100`) collapse into the shared ones. `OsRng` panics when the OS has no entropy (`runtime.rs:54-64`); in Mojo that is a named start or request failure. |

**`service/lambda/fn_tutorial_sandbox` and `service/lambda/e2b`: 927 lines** (665 and 262).

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `handler`, `key`, `log` | 309 | d | `mopm_fn_tutorial_sandbox`; `mopm_web` | The order of checks (`handler.rs:156-176`); 201 with keys in the order `access_token, domain, envd_version, expires_at, sandbox_id`; 503 `tutorial_unavailable` with `retry-after: 30`. The key cache does not keep a failed read (`key.rs:36-40`), so a key written later works without a deploy; with one invocation at a time it is a plain field (section 3). `log.rs` is read as data by the site's tests (step L1). |
| `start`, `args` | 261 | d | `mopm_fn_tutorial_sandbox`; `aws_core` (a: static credentials, `max_attempts = 1`) | Builds its AWS clients from the `AWS_*` variables with retries off and the optional `--aws-endpoint-url` (`start.rs:75-161`). |
| `lib`, `main`, `clock` | 95 | a | `app_entry`, `aws_lambda_http` (b), `clock` (b) | |
| `e2b` (`lib.rs`) | 262 | d | `mopm_fn_tutorial_sandbox`; `http_client` (b), `json`, `datetime` | One call, `POST /v2/sandboxes`, 8 s; the seven `Unavailable` variants become nine reason words of the log (`handler.rs:73-93`), so they move with the function (Decision D12). |

**`service/lambda/fn_notifier`: 1,661 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| Alarms: `alarm`, `episodes` | 339 | d | `mopm_fn_notifier`; `aws_dynamodb` | Eight alarms with fixed text; `StateChangeTime` is CloudWatch's form with an offset written `+0000` (`alarm.rs:157-159`), which RFC 3339 does not allow, so its parser stays here. The episode row is a conditional put, a consistent read and a conditional update (`episodes.rs:57-132`). `alarm.rs` is read as data by the stack's test (step L1). |
| Account notices: `account`, `recipients` | 331 | d | `mopm_fn_notifier`; `aws_dynamodb` | Three kinds with fixed text; owners by a consistent, paged `Query` of `namespace_members`; people in account order. `account.rs` is read as data by the stack's test (step L1). |
| The login service: `credential`, `tokens`, `publish`, `call` | 417 | d | `mopm_fn_notifier`; `crypto` (a), `http_client` (b), `json` | The ES256 app credential from a 32-byte scalar (`kid` is base64url of SHA-256 of `x‖y`), service tokens cached while 60 s remain, one resend after a 401; a 4xx dead-letters, anything else retries. |
| `handler`, `dead_letters` | 322 | d | `mopm_fn_notifier`; `aws_lambda_http` (b: K63), `aws_sqs` (b: K62) | A record that must be retried fails the whole event after the others were handled (`handler.rs:139-165`). |
| `startup`, `runtime`, `main`, `lib`, `clock` | 252 | a | `app_entry` (`run`), `aws_lambda_http` (b), `aws_core`, `aws_secretsmanager` | A stage without the `central` settings makes one read and no other call (`tests/runtime_test.rs`, `e2e_test.zig`). |

**`service/lambda/web` (`mopm_web`): 1,228 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `apigw`, `request`, `response` | 360 | a | `aws_lambda_http` (b; its `api_gateway_v2_event_to_request`, `response_to_api_gateway_v2`), `http_core`; mopm's rules in `mopm_web` | Kept rules: header names lower-cased, a duplicated header reads as absent, a body that is not valid base64 is `invalid_request`, every answer carries `x-mopm-request-id` and `cache-control: no-store`. Where komira's adapter decides differently, `mopm_web` checks first; the contract examples decide. |
| `cookie`, `edge`, `csrf`, `session` | 397 | d | `mopm_web`; `crypto` (a: constant-time) | The two `__Host-` cookies and their attributes; the edge value compared in constant time; CSRF by `Origin`, `Sec-Fetch-Site`, content type and the derived value; the session's 60 s touch, equal to the TypeScript `TOUCH_EVERY_MS`. |
| `envelope` | 110 | d | `mopm_web` | `{"error":{"code","message","hint"}}` from `mopm_core`'s web catalogue. |
| `settings` | 333 | d | `mopm_web` | The stage from `AWS_LAMBDA_FUNCTION_NAME` (`mopm-<stage>-<function>`), the `stage_settings` item, unknown fields ignored, the six `central_*` attributes all or none. |
| `lib` | 28 | d | `mopm_web` | |

**`service/lambda/aws` (`mopm_aws`): 2,187 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `dynamo/auth` | 493 | d | `mopm_registry_aws`; `aws_dynamodb` | Only the methods the functions call: get a token by hash, get a user, touch, revoke and put a token, upsert a user (the calls in `service/lambda/web/src/session.rs` and `fn_web_login/src/callback.rs`). Device logins and trusted publishers are the TypeScript registry's. |
| `dynamo/namespaces`, `web_login`, `config` | 253 | d | `mopm_registry_aws`; `aws_dynamodb` | Create-once namespace with a consistent read on loss; the single-use consume is one conditional `UpdateItem` returning the new row. |
| `dynamo/items`, `dynamo/mod` | 100 | d | `mopm_registry_aws`; `aws_dynamodb`, `json` | Attribute values to and from JSON; a TTL in epoch seconds beside its ISO text. |
| `dynamo/store`, `dynamo/publish` | 824 | e | — | The registry store and publish adapters: no function calls them (`grep -rn 'DynamoStore\|DynamoPublishStore' service/lambda --include=*.rs` outside `aws/`: none). Open question 1. |
| `http` | 218 | b | `http_client` (b: K31); the failure classes (connect, timeout, TLS) in `mopm_registry_aws` | hyper and rustls on AWS-LC, HTTPS only, a body cap, one deadline for the whole exchange. |
| `services`: the header and the Secrets Manager reader (lines 1-32 and 262-291) | 62 | d | `mopm_registry_aws`; `aws_secretsmanager` | |
| `services`: the S3, presigner, SQS FIFO and CloudFront adapters (lines 33-261) | 229 | e | — | No function calls them (`grep -rn 'mopm_aws::services' service/lambda/fn_*/src service/lambda/web/src`: `SecretsManagerReader` only). The notifier's dead letters use `aws_sqs`'s `SendMessage` (K62). |
| `lib` | 8 | d | `mopm_registry_aws` | |

**`service/lambda/core` (`mopm_core`): 1,804 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `error` | 423 | d | `mopm_registry_core` | The codes, their statuses and the four message catalogues; the public contract of every answer, held by the contract examples (`tests/contract/api/errors.json`, exported to the crate by `BUCK:1279-1284`). |
| `token`, `csrf` | 185 | d | `mopm_registry_core`; `crypto`, `encoding` | The token grammar (`mopm_`, base32 of 25 bytes), its SHA-256 hash, the CSRF value `base64url(SHA-256("mopm-csrf\0" + token))`; vectors shared with the TypeScript (`core/tests/fixtures/token_vectors.json`). |
| `return_to`, `version` | 205 | d | `mopm_registry_core` | The site paths a sign-in may return to; the version grammar. |
| `types`, `state` | 432 | e | — | Package and version records and their state machine: used only by the store and publish adapters (open question 1). |
| `display`, `limits`, `rejection` | 242 | e | — | Used only by the validator and the store records. |
| `canonical_json`, `zstd`, `repodata` | 292 | e | — | The channel index: no function builds it (`grep -rn build_repodata service/lambda --include=*.rs`). |
| `lib` | 25 | d | `mopm_registry_core` | |

**`service/lambda/ports` (`mopm_ports`): 889 lines.**

| Modules | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `types`: the header and the user and token records (lines 1-10 and 22-84) | 73 | d | `mopm_registry_ports` | |
| `types`: the package summary, device login, trusted publisher, upload, publish and queue records (lines 11-21 and 85-206) | 133 | e | — | Used by the store and publish traits and the TypeScript registry's rows, not by a function: open question 1. |
| `auth`, `namespaces`, `web_login` | 235 | d | `mopm_registry_ports` | The store traits the functions call, and `user_namespace_for` (the namespace grammar and reserved names). |
| `store`, `publish` | 255 | e | — | The registry store and publish traits: open question 1. |
| `http`, `error`, `env`, `secrets`, `config` | 179 | d | `mopm_registry_ports`; `clock` (b) | The HTTP port becomes `http_client` with a connector seam; `Clock` becomes komira's (K3); `Rng` stays a mopm trait over `crypto`'s entropy. |
| `lib` | 14 | d | `mopm_registry_ports` | |

**Not shipped.**

| Crate | Lines | Disp. | Goes to | Notes and evidence |
|---|---:|---|---|---|
| `service/lambda/validate` | 2,160 | e | — | Not shipped (section "The inventory"). Its oracle is `tests/validator_corpus`, generated by Zig and holding the TypeScript verdicts, so a later port in any language has the same test. Open question 1. |
| `service/lambda/testing` | 4,874 | d (part) | `mopm_registry_testkit` | The memory stores of the ports the functions use, the fixed clock, the seeded random source, and an in-process DynamoDB fake with the same subset and the same refusals (Decision D14). The GitHub and E2B fakes become scripted connectors. |
| `tools/lambda` | 45 | e | — | The canary; deleted at L14 (Decision D15). |

### 2.3 The mopm Mojo packages

No longer applies.

### 2.4 Choices, and why

No longer applies.

## 3. Threads and I/O on komira's runtime

No longer applies, except section 3.1, which describes the Rust functions as they run.

### 3.1 Today

Each function's `main` is `#[tokio::main(flavor = "current_thread")]`, and nothing spawns a task or a thread
(`grep -rn 'current_thread\|multi_thread\|thread::spawn\|spawn_blocking\|tokio::spawn' service/lambda/fn_*/src
service/lambda/{web,aws,core,ports,e2b}/src`, test files left out: the four `main`s and nothing else). Each invocation is
a chain of awaited calls: at most three DynamoDB calls for `web-session`, two GitHub calls and the consume, user,
namespace and token writes for `web-login`'s callback, one E2B call for `tutorial-sandbox`, and for the notifier a token call, a publish call and
the reads of its recipients. The hyper client's connection tasks run on the same thread. Read from the code, not
measured on a running function.

## 4. The build

The port's build plan no longer applies. What step L0 put in this repository is still there: komira is the git external
cell `komira` (`.buckconfig`), pinned for the Mojo compiler of the end-to-end tests, and the buildrules pin is at the same
commit as komira's.

**What step L0 settled.** `toolchains/BUCK` calls `komira_toolchains(omit = ["cxx", "proto", "rust"])` beside
buildrules' `rust_toolchains()` and `cxx_toolchains()`, and `mopm_toolchains` and `mojo_toolchains` with komira's
`mojo_pins.bzl` and `mopm_pins.bzl` at the pinned commit. `cxx` is omitted too, unlike tierstore's: buildrules'
`cxx_toolchains()` declares the same three names (`:cxx`, `:cxx_no_default_deps`, `:python_bootstrap`), AWS-LC keeps the
toolchain it is built with, and komira's Mojo rules take `:cxx` only for a package that links C, which no package here
does. The buildrules pin holds as tierstore's holds it: the buildrules pin of `.buckconfig` is a descendant of the one
komira's `.buckconfig` names at the pinned commit, with the same `rules/mojo` and `rules/mopm` (`git diff <komira's>
<mopm's> -- rules/mojo rules/mopm` is empty), and buildrules is one cell, so the root's pin is the one read. The
package is `service/mojo/mopm_web`, which holds the body of an error answer (`envelope.rs`'s).

The Cargo workspace and the Mojo package build side by side in the one Buck2 graph. A pull request builds and tests on
Linux x86_64 only (rule B9 of this repository), which is the functions' own platform.

## 5. The formats and the switch

The switch no longer applies. Section 5.1 is kept as the list of the functions' formats, and section 5.3 as what their
tests hold today.

### 5.1 The formats

The formats the four functions read and write, where each is defined, and the tests and fixture files that hold it.

| Format | Defined in | Fixtures |
|---|---|---|
| The routes' answers: statuses, headers, cookies, bodies, the error envelope | `spec/api/openapi-v2.yaml`; `service/lambda/web/src/envelope.rs`, `cookie.rs`; `core/src/error.rs` | `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json` (`BUCK:1287-1299`); the catalogue's `tests/contract/api/errors.json` (`BUCK:1279-1284`); each function's `e2e_test.zig` |
| The `stage_settings` item | `service/infra/stacks/lib/stage-settings.ts`; `service/lambda/web/src/settings.rs` | `service/lambda/web/tests/fixtures/stage_settings_item.json`, `stage_settings_item_central.json` (held by the stack's test too) |
| The `users`, `namespaces` and `tokens` rows of a sign-in | `service/lambda/fn_web_login/src/callback.rs`; the TypeScript device login | `service/lambda/fn_web_login/tests/fixtures/device_login_rows.json` (held by `service/api/test/auth/device-login-rows.test.ts` too) |
| A session's `tokens` row and its touch and revoke | `service/lambda/web/src/session.rs` | `web_session_tokens.json`, `web_session_users.json` (exported by `fn_web_session/BUCK`) |
| The `web_logins` row | `service/lambda/ports/src/web_login.rs`; `aws/src/dynamo/web_login.rs` | `aws/src/dynamo_web_login_tests.rs` |
| The `alarm_episode#<alarm>` rows | `service/lambda/fn_notifier/src/episodes.rs` | the notifier's tests |
| Token secrets, their hash and the CSRF value | `service/lambda/core/src/token.rs`, `csrf.rs` | `core/tests/fixtures/token_vectors.json` (checked by the TypeScript too) |
| The secrets' JSON | `oauth.rs`, `key.rs`, `edge.rs`, `credential.rs` | the functions' start tests; `service/infra/access/lib/oauth-secret.ts` writes the OAuth one |
| The app credential (ES256 JWT: header, claims, `kid`) and the notification bodies and dedupe keys | `service/lambda/fn_notifier/src/credential.rs`, `publish.rs`, `account.rs`, `alarm.rs` | `credential_tests.rs` (header and claims byte for byte; the signature verifies under the derived key); `alarm_tests.rs`, `account_tests.rs` |
| The roles' grants | each function's role in `api-stack.ts` | `*grants.json` under each function and `service/lambda/testing/tests/fixtures/`, held by the stack's tests |
| The log lines: keys and their order | `fn_tutorial_sandbox/src/log.rs`, `fn_web_login/src/handler.rs`, `fn_web_session/src/handler.rs`, `fn_notifier/src/handler.rs` | tests that compare whole lines by equality; the site's `docs-stores.test.ts` reads the reason words |
| The zip and its `sums` | `tools/lambda/zip_pack.zig`, `zip_bundle.zig` | `zip_check.zig`; `deploy.yml`'s `check-zips` and `check-deployed` |

**Rust sources read as data.** Six Rust files are exported to TypeScript tests and read there for their constants:
`fn_web_login/src/login.rs`, `github.rs` and `outcome.rs` and `fn_tutorial_sandbox/src/log.rs` by the site's tests,
`fn_notifier/src/alarm.rs` and `account.rs` by the stack's test (`export_file` in each `BUCK`).

### 5.2 Refusals, not silence

No longer applies.

### 5.3 The gate

The port's gate no longer applies. What the tests hold today:

Each `e2e_test.zig` runs a narrow path: `web-session` answers one session read; `web-login` only `GET /start`;
`tutorial-sandbox` two events refused before any table or E2B call; the notifier a stage without `central`, which
publishes, signs and writes nothing (the header comment of each file). The other paths (the callback and its GitHub
calls, the E2B call, the ES256 credential, the dead letters) are held only by unit tests.

After the merge, `promote.yml` deploys to beta and runs `e2e.yml` there, then gamma, then prod; a red run stops the
chain before the next stage (`service/docs/pipelines.md`). That is the gate for every deploy.

### 5.4 How a function switches, and how it switches back

No longer applies: no function switches.

## 6. The order of work

No longer applies. Only step L0 was done (section 4).

## 7. Decisions this page makes

No longer apply.

## 8. Open questions

No longer apply.

## Appendix: how the numbers were measured

Production lines, from the root of this repository, at the commit this page was written on:

```text
prod() {   # prod <crate dir>: the production lines of one crate
  local d=$1 t
  t=" $(grep -rhA2 '^ *#\[cfg(test)\]' --include='*.rs' "$d" \
    | sed -nE 's/.*#\[path *= *"([^"]+)"\].*/\1/p; s/^ *(pub(\([a-z]+\))? )?mod ([a-z_0-9]+);.*/\3.rs/p' | tr '\n' ' ') "
  find "$d" -name '*.rs' ! -name '*_test.rs' ! -path '*/tests/*' | sort | while read -r f; do
    case "$t" in *" ${f##*/} "*) continue ;; esac
    awk '/^ *#\[cfg\(test\)\]/ { exit } { n++ } END { print n + 0 }' "$f"
  done | paste -sd+ - | bc
}
prod service/lambda/fn_web_session
```

A file is test code when it sits under `tests/`, is named `*_test.rs` (a Cargo test target), or is a module that some
file declares right after `#[cfg(test)]` (`mod x;` or `#[path = "x.rs"] mod ...;`). In every other file, the lines from
the first `#[cfg(test)]` to the end are the inline tests. A row's count is the sum of this count over the files it names
(`awk` of one file, with the same rule). "All lines" is `find <crate> -name '*.rs' | xargs cat | wc -l`.

Why not the sibling pages' rule (files named `*_tests.rs`, `tests.rs` or `testing*.rs`, or under `tests/`, `benches/`
or `examples/`): this repository names its test modules `*_tests.rs` and `test_support.rs` and pulls them in by `#[path]`,
and keeps long inline test tails. That rule gives 28,120 lines for the workspace (`mopm_testing` alone 5,644 of them),
against 17,170 by the rule above.

The totals: 17,170 production lines in 12 crates. The four functions 3,721 (287, 1,108, 665 and 1,661), their libraries
6,370 (`mopm_aws` 2,187, `mopm_core` 1,804, `mopm_web` 1,228, `mopm_ports` 889, `mopm_e2b` 262), together 10,091;
`mopm_validate` 2,160, `mopm_testing` 4,874, the canary 45. The lines that no function reaches, 2,407, are the (e)
rows of `mopm_aws` (1,053), `mopm_core` (966) and `mopm_ports` (388), so the port is 10,091 - 2,407 = 7,684 lines; with
`mopm_validate`, the unported shipped-tree Rust is 4,567. A row given by a line range is `sed -n` of those lines piped to
`wc -l`. The komira facts
are from `src/<package>/README.md` and the files named in each row, at komira's main branch on the day this page was
written.
