# mopm in Mojo: the inventory of the Rust, the package map, the threads, the build and the switch

Status: **step L0 of section 6.2 is in this repository; nothing else on this page is built.** The Rust functions keep
serving every stage until each one switches. Until then the Rust of the four functions and their libraries gets its
normal work, and the Mojo port follows main (Decision D10).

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

This page says where every part of mopm's shipped Rust goes when it is written in Mojo on top of komira. It uses the
rule of the three pages before it, tierstore's (komira-ai/tierstore, `docs/design/mojo-tierstore.md`), jobscheduler's
(komira-ai/jobscheduler, `docs/design/mojo-jobscheduler.md`) and hostkeeper's (komira-ai/hostkeeper,
`docs/design/mojo-hostkeeper.md`): a part that another komira module would plausibly use goes to komira; a part that only
mopm needs stays in this repository. It keeps **one komira package list and one numbering of komira steps with all three
pages**, so komira builds each common package once. hostkeeper's page ends at K61 (`grep -oE 'K[0-9]+'
docs/design/mojo-*.md` in each repository), so this page's komira steps are K62 to K64.

Section 1 is the end state. Section 2 is the package map: the komira packages the functions use, then every crate and
every module of the workspace, then mopm's own Mojo packages. Sections 3 to 5 say how it works: threads and I/O, the
build, and the formats and the switch. Section 6 is the order of work, one pull request per step, with the tests that
fail first. Section 7 lists the decisions. Section 8 lists the open questions, each with a recommended answer.

How the facts were found. **Measured:** every line count on this page, with the command of the appendix. This
repository keeps most of its Rust tests in `#[cfg(test)]` modules whose files are named `*_tests.rs` or `test_support.rs`
or pulled in by `#[path]`, so the rule of the sibling pages (file names only) would count about 1.6 times the production
code here; the appendix gives the rule this page uses and why. The module rows of each crate add up to that crate's
count. **Read:** each row names the file or the search it rests on. komira was read at its main branch on the day this
page was written: the `README.md` of the packages under `src/` and the files this page names. Where this page says komira
does not have a thing, the search is named. **Inferred:** anything marked "inferred"; nothing was measured on a running
function.

## 1. The end state

- Four shipped programs, written in Mojo and built in this repository against komira packages: the `bootstrap` of
  `web-session`, `web-login`, `tutorial-sandbox` and `notifier`. Each is built for `runs-on = "aws-lambda"`
  ([build-settings.md](build-settings.md)) and packaged by the same `lambda_zip` rule into the same one-file zip.
- Each program does what the Rust program does on main at the time of its step, no more (Decision D1). It answers the same
  routes with the same bytes, reads and writes the same DynamoDB rows, reads the same secrets and the same stage
  settings item, and calls GitHub, E2B and the login service the same way. Section 5.1 lists the formats.
- Each runs on komira's `AwsLambdaRuntime`: one reactor on the calling thread, one invocation at a time, as the Rust
  functions run on a current-thread tokio runtime today (section 3).
- The reusable parts are komira packages. The functions use 20 komira packages: 14 as they are, 5 extended and 1 new
  (`app_entry`, which [build-settings.md](build-settings.md) step 9 builds); section 2.1 counts them. This page adds no
  komira package of its own.
- mopm keeps only mopm logic, in 8 Mojo library packages, 4 programs and 1 test package under `service/mojo/` (section 2.3).
- The gates stay what they are and judge both builds: each function's Zig end-to-end test (`e2e_test.zig`), which runs the
  `bootstrap` against a loopback server playing the Lambda Runtime API, DynamoDB and Secrets Manager and holds the
  response and the calls byte for byte, and the stages' end-to-end runs after each deploy (Decision D6).
- The Rust crates of the four functions, `mopm_web`, `mopm_e2b` and the canary are deleted after every function has run
  Mojo on prod for the soak of open question 8 (step L14). The crates the unported Rust still uses (`mopm_core`,
  `mopm_ports`, `mopm_aws`, `mopm_validate`, `mopm_testing`) and the Cargo workspace itself go in step L15, after open
  question 1 is answered.

### 1.1 What does not change

- The routes, their methods, status codes, headers, cookies and bodies (`spec/api/openapi-v2.yaml`;
  `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json`; the error catalogue's `tests/contract/api/errors.json`).
- The tables and their rows: `users`, `tokens`, `namespaces`, `web_logins`, and the `config` table's `stage_settings` item
  and `alarm_episode#<alarm>` rows. The TypeScript registry reads the same rows.
- The secrets and their JSON: `mopm/<stage>/edge-origin`, `github-oauth`, `e2b`, `app-credential-key`.
- The roles: each function's grants (`service/lambda/*/tests/fixtures/*grants.json`, held by the stack's tests) do not
  grow. A Mojo function that made a call outside them fails its end-to-end test, as a Rust one does.
- The configuration: no new environment variable, no new flag but the test-only ones D8 names, no new key of the stage
  settings (Decision D8). The Mojo
  functions take the variables the Rust ones take: those Lambda sets (`AWS_LAMBDA_RUNTIME_API`,
  `AWS_LAMBDA_FUNCTION_NAME`) and the provider-standard `AWS_*` credentials, region and endpoint. `tutorial-sandbox` keeps
  its one flag, `--aws-endpoint-url`, and `web-login` its test-only `--github-origin` (D16). `SSL_CERT_FILE`, which only
  the end-to-end tests set, is read today by the `rustls-native-certs` library, not by mopm's code; in Mojo no code reads
  it and the entry takes the test-only `--trust-pem <file>` instead (open question 3).
- The deployment: the CDK construct (`rust-function.ts`: `provided.al2023`, x86_64, 256 MB, the timeouts), the
  `function_zips` bundle with its `sums` file, the `promote.yml` chain (beta, gamma, prod at one commit), the checks of
  `deploy.yml` (`check-zips` before, `check-deployed` after).
- The zip: one entry named `bootstrap`, stored, mode 0755, fixed time (`tools/lambda/zip_check.zig`).

### 1.2 What is not ported

- **The Rust no function reaches:** `mopm_validate`, the registry store and publish adapters of `mopm_aws`
  (`dynamo/store.rs`, `dynamo/publish.rs`), its S3, SQS-publish and CloudFront adapters, and `mopm_core`'s records,
  version state machine, index builder and display rules. They are the foundation of the TypeScript registry's port, not
  shipped code (Decision D3). Open question 1 recommends where they go.
- **Test support:** `mopm_testing` is not ported as a crate. The Mojo test package takes what the Mojo tests need
  (Decision D14). Its contract suites and its `Seed` document are shared with the TypeScript tests and stay data.
- **Build tooling:** the Rust canary of `tools/lambda` (deleted at L14) and the Zig packaging tools beside it (kept: they
  package any executable named `bootstrap`).
- **The TypeScript registry, the CDK apps and the site:** out of scope (open question 1).

## 2. The package map

Each row has one of five letters, as on the sibling pages:

- **(a)** an existing komira package, used as it is;
- **(b)** an existing komira package, extended (the row says what is added);
- **(c)** a new komira package (the row names it and says who else can use it);
- **(d)** mopm-only Mojo code, in this repository;
- **(e)** not written in Mojo by this page.

### 2.1 The komira packages: one list with the three sibling pages

The columns **ts**, **js** and **hk** are tierstore's, jobscheduler's and hostkeeper's letters (section 2.1 of each
page); **mopm** is this page's. A dash means that repository does not use the package. **Steps** names the komira steps
of the combined numbering (section 6.1) that the functions need.

**Used as they are (a): 14 packages.**

| Package | ts | js | hk | mopm | What the functions use it for | Evidence |
|---|---|---|---|---|---|---|
| `json` | a | a | a | a | events, rows, secrets, bodies; members kept in order, so a body is written in the order the Rust writes it; a parse error names line and column, as the Rust log reason does | komira `json/README.md` ("Walk an object's members in order"); `service/lambda/e2b/src/lib.rs:237-241` |
| `log` | a | a | a | a | one JSON line per request (replaces `tracing` and `tracing-subscriber`); the key order of each line is fixed | `service/lambda/fn_tutorial_sandbox/src/log.rs`, `fn_web_login/src/handler.rs:53-61` |
| `datetime` | a | a | a | a | RFC 3339 times with milliseconds (rows' `expires_at`, `created_at`), seconds arithmetic | komira `datetime/README.md`; `service/lambda/ports/src/env.rs` |
| `komira_error`, `awslc` | a | a | a | a | the error type; aws-lc under `crypto` and TLS | komira `awslc/README.md` |
| `crypto` | b | b | b | a | SHA-256, constant-time compares, system entropy, and ECDSA P-256 signing from a raw 32-byte scalar with the public key derived from it (the notifier's ES256 app credential), by `ecdsa_p256_sign_deterministic` (RFC 6979), the signer webpush's VAPID key uses. The Rust signs with a random nonce; an ES256 signature is valid with either, and no test or reader pins its bytes, so the change is invisible to the login service. `ecdsa_p256_sign_random` takes the nonce from its caller and is for test vectors, so it is not used | komira `crypto/README.md`; `src/crypto/src/crypto/ecdsa_p256.mojo` (`ecdsa_p256_sign_deterministic`, `ecdsa_p256_generate_pubkey`); `src/webpush/vapid.mojo`; `service/lambda/fn_notifier/src/credential.rs:36-119` |
| `http_core` | a | b | b | a | the request and response types the Lambda adapter produces; the scripted test stream | komira `http_core/README.md` |
| `async_rt` | b | b | b | a | `AwsLambdaRuntime` only: one reactor, no worker threads (section 3). None of K6, K24, K29, K55, K56 is needed | komira `src/async_rt/runtime/aws_lambda_runtime.mojo` |
| `aws_core` | b | b | – | a | SigV4, the credential chain from the `AWS_*` variables, the endpoint override, and the send with `max_attempts` (`1` for `tutorial-sandbox`, which turns the SDK's retries off today) | komira `aws_core/README.md`, `src/aws_core/aws_retry.mojo:147`, `src/aws_core/endpoint.mojo`; `service/lambda/fn_tutorial_sandbox/src/start.rs:141-161` |
| `aws_dynamodb` | – | – | – | a | `GetItem` (consistent), `PutItem` and `UpdateItem` with conditions and `ReturnValues`, `Query` with pages | komira `aws_dynamodb/README.md`; `service/lambda/aws/src/dynamo/`, `fn_notifier/src/episodes.rs`, `recipients.rs` |
| `aws_secretsmanager` | – | – | – | a | `GetSecretValue` | komira `aws_secretsmanager/README.md`; `service/lambda/aws/src/services.rs:273` |
| `http_server` | b | b | b | a | the dispatcher the API Gateway pump drives; no listener (Lambda has no inbound socket) | komira `http_server/README.md`; [build-settings.md](build-settings.md) section 2 |
| `runtime_paths` | a | a | a | a | scratch folders in tests | komira `runtime_paths/README.md` |
| `containers` | b | b | b | a | nothing beyond what exists: the notifier's recipients are sorted once (`BTreeSet` today), a sorted `List` does it | `service/lambda/fn_notifier/src/recipients.rs` |

A row that names several packages counts each one.

**Extended (b): 5 packages.**

| Package | ts | js | hk | mopm | What the functions add, beyond the sibling pages | Steps | Evidence |
|---|---|---|---|---|---|---|---|
| `http_client` | a | b | b | b | nothing beyond K31: a given trust PEM (the end-to-end tests' root CA, open question 3), a time limit per request, the response size limit (64 KiB or 256 KiB today) | K31 | `service/lambda/aws/src/http.rs:40-218`; komira `http_client/README.md` ("response size and header limits, and a deadline on every phase") |
| `clock` | b | b | b | b | nothing beyond K3: the `Clock` trait with a manual clock replaces the `Clock` port and the three `SystemClock` copies | K3 | `service/lambda/ports/src/env.rs`; `fn_web_login/src/runtime.rs:39-46`, `fn_web_session/src/clock.rs`, `fn_notifier/src/clock.rs` |
| `aws_sqs` | – | – | – | b | `SendMessage` (the notifier's dead letters; `GetQueueUrl` exists) | K62 | komira `aws_sqs/README.md` ("SQS's other operations (SendMessage among them) are not generated"); `service/lambda/fn_notifier/src/dead_letters.rs:29-49` |
| `aws_lambda_http` | – | – | – | b | a pump for events that are not HTTP: the notifier takes SNS and SQS events as JSON and answers nothing or an error; K63 builds it on the Lambda Runtime API client that [build-settings.md](build-settings.md) step 8 puts in `http_server`, beside `AwsServerlessEntry`, on `AwsLambdaRuntime` and this package's pumps; this page needs that step and does not renumber it | K63 | komira `aws_lambda_http/README.md` ("It contains no Lambda Runtime API client"; the three pumps are API Gateway, API Gateway with ticks, and authorizers); `service/lambda/fn_notifier/src/handler.rs:110-165` |
| `encoding` | a | a | a | b | `application/x-www-form-urlencoded` encode and decode (the GitHub authorize URL and token form; the API Gateway query string) | K64 | the search `x-www-form-urlencoded` over komira finds `oauth/form.mojo` (`FormParams.encode`, `parse_form`), which is strict on purpose for OAuth bodies: it refuses a byte that is not printable, a repeated name and a body past 64 KiB, while the API Gateway query string must decode as the Rust `form_urlencoded` crate does (lossy, repeated names kept); `http_client`'s `Url.parse` does not decode and `aws_core` and `gcp_core` encode privately. So K64 puts the encoder and a lenient decoder in `encoding`, and `oauth.form` keeps its checks over them; `service/lambda/fn_web_login/src/github.rs:64-81`, `service/lambda/web/src/apigw.rs:35-43` |

**New (c): 1 package.** Its name was checked against the names under komira's `src/` (`ls src`: no `app_entry`).

| Package | ts | js | hk | mopm | What it holds | Who else uses it | Steps |
|---|---|---|---|---|---|---|---|
| `app_entry` | – | – | – | c | `serve` and `run`, which build the runtime the `runs-on` setting names; the start check that reads `AWS_LAMBDA_RUNTIME_API` once. The three routed functions call `serve`, the notifier `run` | every komira program built for a place ([build-settings.md](build-settings.md) sections 1 and 2) | BS9 |

**Counts.** The functions use 20 komira packages (`komira_error` and `awslc` count as two): 14 as they are, 5 extended
(`http_client`, `clock`, `aws_sqs`, `aws_lambda_http`, `encoding`) and 1 new (`app_entry`). This page's own komira steps
are K62 to K64; `app_entry` comes from [build-settings.md](build-settings.md), not from a K step. Five of the packages are
on no sibling page: `aws_dynamodb`, `aws_secretsmanager`, `aws_sqs`, `aws_lambda_http` and `app_entry`. The function
steps also need K60 (section 4).

**Not used, and why.** `cli_flags` (K25): only `tutorial-sandbox` takes a flag, one, which `app_entry`'s argument
reading covers, as `args.rs` does in 47 lines today. `toml`, `fs`, `supervisor`, `db*`, `sync`, `metrics`: the functions
read no file but the trust PEM, start no child, and hold no database session. `jose`: the notifier signs a JWT whose
header and claims it writes itself in a fixed order (`credential.rs:100-119`), and the signature is `crypto`'s; `jose`
verifies, which no function does. `compression`, `zip`, `tar`, `unicode_norm`: only `mopm_validate` reads archives, and
it is not ported (D3). `aws_s3`, `objectstore_s3`: no function touches S3. `net`: the functions dial by name through
`http_client`.

### 2.2 Every Rust crate and every module

The disposition column gives the main letter. The "goes to" column names the komira packages (from 2.1, with their
letter) and the mopm packages (from 2.3). The workspace has 17,170 production lines in 12 crates (measured).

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

The Mojo code goes under `service/mojo/`, one package per layer. Each package has a README with examples that run as
tests, a BUCK file and its own coverage floor of 99% lines and 99% branches (rule T3). This is a starting list; a step
may split a package. The pure package reads no clock and opens no socket.

| Layer | Packages |
|---|---|
| pure | `mopm_registry_core` |
| ports | `mopm_registry_ports` |
| adapters | `mopm_registry_aws` |
| web | `mopm_web` |
| functions | `mopm_fn_web_session`, `mopm_fn_web_login`, `mopm_fn_tutorial_sandbox`, `mopm_fn_notifier` |
| app | four binaries, `fn_web_session_bin`, `fn_web_login_bin`, `fn_tutorial_sandbox_bin`, `fn_notifier_bin`, each a `mojo_binary` with `runs_on = "aws-lambda"` whose `main` forwards to its library (rule T4); each is the `bootstrap` of its zip |
| test | `mopm_registry_testkit` |

The Mojo rules of this repository (M1 to M15, AGENTS.md section 2) apply to all of it:

- no pointer type in a public signature (M1);
- a `# SAFETY:` comment on every `UnsafePointer` (M3), and no wildcard origins outside FFI internals (M4);
- no FFI in mopm's packages (M9): sockets, TLS and entropy are komira's, each behind its safe function;
- `.mojoc` packages, with `deps` as the full transitive closure (M11);
- files under 1000 lines (M15).

### 2.4 Choices, and why

- **Port the functions, not the foundation.** The Rust tree holds two things: four shipped functions, and the start of a
  port of the TypeScript registry that serves nothing yet. Porting the second to Mojo would port code no user reaches,
  ahead of the decision of open question 1. So this page ports exactly the code a function reaches, measured by the
  module rows above, and leaves the rest where it is (Decision D3).
- **The Zig end-to-end tests are the gate.** They start the `bootstrap` with an explicit environment, play the Runtime
  API, DynamoDB and Secrets Manager on loopback, and hold the posted response and the calls (service, operation, table,
  order) byte for byte (`service/lambda/fn_web_session/e2e_test.zig:1-12`). Nothing in them knows the language of the
  program. The Mojo function passes the same file unchanged; `lambda_zip` already refuses to build a zip whose welded
  tests did not pass on that binary.
- **No loopback fake in the Mojo unit tests.** The Rust adapters are tested against a DynamoDB fake on a loopback socket
  because the AWS SDK owns the socket. komira's AWS clients send through an `http_core` `Connector`, so the Mojo fake is a
  connector in process, with the same expression subset and the same refusals ("anything else is ValidationException",
  `testing/src/fake_dynamo.rs`), checked against the same grants files. The wire is still checked from outside by the
  Zig tests.
- **One invocation at a time, so no locks.** The Rust notifier keeps its service token in a `Mutex` and the sandbox its
  key in a `OnceCell`, because tokio types must be `Send`. Lambda runs one invocation per sandbox, and `AwsLambdaRuntime`
  drives one reactor on one thread, so each cache is a field of the handler.
- **E2B folds into the function.** `mopm_e2b` has one caller, and its failure classes are the function's log reasons.
  A package for one call with one user would be a speculative seam (rule B20).

## 3. Threads and I/O on komira's runtime

### 3.1 Today

Each function's `main` is `#[tokio::main(flavor = "current_thread")]`, and nothing spawns a task or a thread
(`grep -rn 'current_thread\|multi_thread\|thread::spawn\|spawn_blocking\|tokio::spawn' service/lambda/fn_*/src
service/lambda/{web,aws,core,ports,e2b}/src`, test files left out: the four `main`s and nothing else). Each invocation is
a chain of awaited calls: at most three DynamoDB calls for `web-session`, two GitHub calls and the consume, user,
namespace and token writes for `web-login`'s callback, one E2B call for `tutorial-sandbox`, and for the notifier a token call, a publish call and
the reads of its recipients. The hyper client's connection tasks run on the same thread. Read from the code, not
measured on a running function.

### 3.2 In Mojo: one lane, by construction

`runs-on = "aws-lambda"` builds `AwsLambdaRuntime`: one reactor owned by the program and driven on the calling thread, with
no worker threads (`worker_count()` is 1). The pump polls the Runtime API for the next event, runs the handler on the
reactor, posts the result, and polls again. So:

| Lane | Size | Runs | Never does |
|---|---|---|---|
| The invocation | 1 | the handler of one event: its DynamoDB, Secrets Manager, SQS and HTTPS calls, in the order the Rust makes them | run two events at once |

There is no blocking lane: the functions read no file but, in the end-to-end tests, one trust PEM at start (open
question 3). There is
no work-stealing runtime here (K24 is not needed): a Lambda sandbox serves one invocation, and the fixed-lane tables of
the sibling pages do not apply. No size is a setting.

### 3.3 Memory

No function changes its memory setting (256 MB, `rust-function.ts:79`). A response body is bounded by the client's
size limit, as today (64 KiB for the notifier and the sandbox, 256 KiB for sign-in); an event by the size Lambda allows.
Nothing is kept between invocations but the settings read at start and the two caches above.

## 4. The build

The same answer as tierstore's page, section 4, as the other sibling pages restate it:

1. komira is a git external cell, pinned by commit (`[external_cell_komira] commit_hash`), named `komira`. In this
   repository the cell exists already (`.buckconfig`), pinned for the Mojo compiler of the end-to-end tests. The port
   uses that one pin: moving it for a port step moves the tests' compiler too, which is the point of one komira.
2. mopm's Mojo packages load komira's rules (`@komira//tools/build/mojo:defs.bzl`: `mojo_library`, `mojo_binary`,
   `mojo_test`) and name komira packages in `deps`.
3. mopm pins buildrules at the same commit as komira.
4. `toolchains/BUCK`, which today calls `rust_toolchains()` and `cxx_toolchains()`, gains
   `komira_toolchains(omit = ["proto", "rust"])`, as tierstore's does; one target platform is also the one execution
   platform.
5. Step L0 makes points 2 to 4 and proves them with one package that depends on `komira//src/json:json`.

**What step L0 settled.** `toolchains/BUCK` calls `komira_toolchains(omit = ["cxx", "proto", "rust"])` beside
buildrules' `rust_toolchains()` and `cxx_toolchains()`, and `mopm_toolchains` and `mojo_toolchains` with komira's
`mojo_pins.bzl` and `mopm_pins.bzl` at the pinned commit. `cxx` is omitted too, unlike tierstore's: buildrules'
`cxx_toolchains()` declares the same three names (`:cxx`, `:cxx_no_default_deps`, `:python_bootstrap`), AWS-LC keeps the
toolchain it is built with, and komira's Mojo rules take `:cxx` only for a package that links C, which no package here
does. Point 3 holds as tierstore's holds it: the buildrules pin of `.buckconfig` is a descendant of the one komira's
`.buckconfig` names at the pinned commit, with the same `rules/mojo` and `rules/mopm` (`git diff <komira's>
<mopm's> -- rules/mojo rules/mopm` is empty), and buildrules is one cell, so the root's pin is the one read. The
package is `service/mojo/mopm_web`, started with the body of an error answer (`envelope.rs`'s), which every function
answers through `mopm_web`; step L5 completes it.

The Cargo workspace and the Mojo packages build side by side in the one Buck2 graph until step L15. A pull request
builds and tests on Linux x86_64 only (rule B9 of this repository), which is the functions' own platform.

**Three differences from the sibling pages.**

- **The setting.** Each function binary is a `mojo_binary` with `runs_on = "aws-lambda"`, the attribute of
  [build-settings.md](build-settings.md) step 7; the program code is the same `serve` or `run` as any other place.
- **One file in the zip.** `lambda_zip` takes an executable and `zip_check` accepts exactly one entry, `bootstrap`
  (`tools/lambda/README.md`). komira's binaries link dynamically against glibc 2.34 and komira's shared libraries
  (komira `docs/design/native_packaging.md`, "glibc floor"). `provided.al2023` has glibc 2.34, but not komira's
  libraries. So a function ships as Mojo only once a `mojo_binary` links statically: hostkeeper's step K60. The one-entry
  rule holds unless the fallback of open question 2 is taken, which changes `zip_check` in its own reviewed pull request,
  with a negative case that still fails on a stray entry (rule T15).
- **The bundle names the build.** `lambda_bundle` in `service/infra/stacks/BUCK` lists the four zips by target. Each
  function's switch is the change of its one entry from the Rust zip to the Mojo zip (section 5.4). Both zips build until
  L14, so a revert builds the Rust one again.

## 5. The formats and the switch

### 5.1 What the two builds share

Both builds read and write these formats. Each format has fixture files, and each build's tests read the same fixtures
(rule B8). The rows a Rust function writes, a Mojo function reads, and the reverse; the "Fixtures" column names the test,
or the step adds it.

| Format | Defined in | Fixtures |
|---|---|---|
| The routes' answers: statuses, headers, cookies, bodies, the error envelope | `spec/api/openapi-v2.yaml`; `service/lambda/web/src/envelope.rs`, `cookie.rs`; `core/src/error.rs` | `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json` (`BUCK:1287-1299`); the catalogue's `tests/contract/api/errors.json` (`BUCK:1279-1284`); each function's `e2e_test.zig` |
| The `stage_settings` item | `service/infra/stacks/lib/stage-settings.ts`; `service/lambda/web/src/settings.rs` | `service/lambda/web/tests/fixtures/stage_settings_item.json`, `stage_settings_item_central.json` (held by the stack's test too) |
| The `users`, `namespaces` and `tokens` rows of a sign-in | `service/lambda/fn_web_login/src/callback.rs`; the TypeScript device login | `service/lambda/fn_web_login/tests/fixtures/device_login_rows.json` (held by `service/api/test/auth/device-login-rows.test.ts` too) |
| A session's `tokens` row and its touch and revoke | `service/lambda/web/src/session.rs` | `web_session_tokens.json`, `web_session_users.json` (exported by `fn_web_session/BUCK`) |
| The `web_logins` row | `service/lambda/ports/src/web_login.rs`; `aws/src/dynamo/web_login.rs` | `aws/src/dynamo_web_login_tests.rs`; step L8 adds a row written by the Rust `start` and consumed by the Mojo `callback`, and the reverse: during a deploy the two halves of one sign-in can run different builds |
| The `alarm_episode#<alarm>` rows | `service/lambda/fn_notifier/src/episodes.rs` | the notifier's tests; step L12 adds rows written by each build read by the other |
| Token secrets, their hash and the CSRF value | `service/lambda/core/src/token.rs`, `csrf.rs` | `core/tests/fixtures/token_vectors.json` (checked by the TypeScript too) |
| The secrets' JSON | `oauth.rs`, `key.rs`, `edge.rs`, `credential.rs` | the functions' start tests; `service/infra/access/lib/oauth-secret.ts` writes the OAuth one |
| The app credential (ES256 JWT: header, claims, `kid`) and the notification bodies and dedupe keys | `service/lambda/fn_notifier/src/credential.rs`, `publish.rs`, `account.rs`, `alarm.rs` | `credential_tests.rs` (header and claims byte for byte; the signature verifies under the derived key); `alarm_tests.rs`, `account_tests.rs` |
| The roles' grants | each function's role in `api-stack.ts` | `*grants.json` under each function and `service/lambda/testing/tests/fixtures/`, held by the stack's tests |
| The log lines: keys and their order | `fn_tutorial_sandbox/src/log.rs`, `fn_web_login/src/handler.rs`, `fn_web_session/src/handler.rs`, `fn_notifier/src/handler.rs` | tests that compare whole lines by equality; the site's `docs-stores.test.ts` reads the reason words |
| The zip and its `sums` | `tools/lambda/zip_pack.zig`, `zip_bundle.zig` | `zip_check.zig`; `deploy.yml`'s `check-zips` and `check-deployed` |

**Rust sources read as data.** Six Rust files are exported to TypeScript tests and read there for their constants:
`fn_web_login/src/login.rs`, `github.rs` and `outcome.rs` and `fn_tutorial_sandbox/src/log.rs` by the site's tests,
`fn_notifier/src/alarm.rs` and `account.rs` by the stack's test (`export_file` in each `BUCK`). A Mojo source would break
those tests. Step L1, before any port, moves those constants to JSON files beside the code, which the Rust embeds and the
TypeScript tests read; the Mojo embeds the same files (Decision D11).

### 5.2 Refusals, not silence

The Mojo functions refuse what the Rust ones refuse, with the same codes: an unknown route, a duplicated cookie or
header, a bad CSRF value, an expired session, a stage settings item that fails a check (by `SetupError` name, at start,
as a failed init). A Mojo function that cannot start posts to the Runtime API's init error and exits with failure, as
`lambda_runtime` does, so the deploy's `check-deployed` and the stage's end-to-end run see it.

### 5.3 The gate

A function switches to Mojo only when, on the pull request of its switch step:

1. its `e2e_test.zig` passes against the Mojo `bootstrap`, with the same expected bytes and calls as against the Rust one
   (it is a welded test of `lambda_zip`, so the Mojo zip does not build otherwise);
2. the Mojo unit tests read every fixture of 5.1 that the function touches;
3. the rows of 5.1 written by one build are read by the other.

Before steps L8a, L10a and L12a each `e2e_test.zig` ran a narrow path: `web-session` answers one session read; `web-login` only `GET /start`;
`tutorial-sandbox` two events refused before any table or E2B call; the notifier a stage without `central`, which
publishes, signs and writes nothing (the header comment of each file). The paths the port changes most (the callback and
its GitHub calls, the E2B call, the ES256 credential, the dead letters) were held only by unit tests (since L8a,
`web-login`'s callback and its GitHub calls are held end to end too). So each
function's port step first extends its `e2e_test.zig` against the Rust `bootstrap`, in a pull request of its own, green
on Rust (steps L8a, L10a, L12a); item 1 then judges the Mojo program on those paths too. Where the function calls a fixed
outside host, that step gives the Rust `bootstrap` the test-only endpoint flag of D16, which the Mojo one keeps.

After the merge, `promote.yml` deploys to beta and runs `e2e.yml` there, then gamma, then prod; a red run stops the
chain before the next stage (`service/docs/pipelines.md`). That is today's gate for every deploy, unchanged.

### 5.4 How a function switches, and how it switches back

There are no Lambda aliases, versions or weighted traffic here: a stage runs what CDK deployed at main's commit
(`service/docs/pipelines.md`; `grep -rn 'Alias\|currentVersion' service/infra/stacks/lib`: Route 53 and CloudFront only).
So:

1. **The switch is one pull request per function** that changes that function's entry in `lambda_bundle` from the Rust
   zip to the Mojo zip. The zip keeps its name, so CDK, the role, the routes and `sums` do not change.
2. **The merge deploys it**, stage by stage, behind the stage end-to-end runs (5.3).
3. **Switching back is the revert** of that pull request, which deploys the Rust zip on every stage, as any rollback in
   `service/docs/runbook.md` is done. Nothing a Mojo function writes is new (rule B8), so the Rust function reads it.
4. **During a deploy** a stage can run old and new code of one function for a moment, and a sign-in can start on one
   build and end on the other. The rows of 5.1 make that safe; L8's cross-build test proves the `web_logins` row.
5. **The order** is `web-session`, `web-login`, `tutorial-sandbox`, `notifier` (Decision D13). Each switch waits for the soak of
   open question 8 on prod after the one before.
6. **The TypeScript registry is not involved.** The `rustRoutes` switch of the runbook, `EXPECTED_IMPL` in `e2e.yml` and
   `/api/v1/health`'s `impl` are about the TypeScript API's routes; this page does not touch them.

## 6. The order of work

One step is one pull request. Each step writes its Mojo unit tests first; they fail before the code exists, and the pull
request check runs them. Steps K are in komira-ai/komira; steps BS are the steps of this repository's
[build-settings.md](build-settings.md) section 8, cited by their numbers there; steps L are in this repository. A step
names the steps it needs. Steps without a dependency can run at the same time.

The smallest piece that ships alone is `web-session`: 287 lines of its own over `mopm_web`, no outbound HTTPS and no
cryptography but a hash and a compare.

### 6.1 komira, bottom up: one numbering with the three sibling pages

Steps K1 to K24 are tierstore's, K25 to K45 jobscheduler's and K46 to K61 hostkeeper's (section 6.1 of each page; the
highest K step on the three pages is K61). The functions need these of them: K3 (`clock`), K31 (`http_client`) and K60
(a static `mojo_binary`); and BS7, BS8 and BS9 of [build-settings.md](build-settings.md) (the `runs_on` attribute, the
Runtime API client with `AwsServerlessEntry`, and `app_entry`). The steps below continue the numbering, so the four
lists are one.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| K62 | `aws_sqs`: `SendMessage`, generated as the other operations are | — | the awsJson request for a body, a group id and a deduplication id equals the golden; a `QueueDoesNotExist` answer is that named error |
| K63 | `aws_lambda_http`: a pump for events that are not HTTP: the event's JSON to a handler, its answer (nothing, or JSON) posted as the response, its error posted to the invocation's error route | BS8 | on a fake Runtime API on loopback, port 0: an SNS event in, the empty response out; a handler error is posted to `/error` with its type; a failed poll ends the loop with an error |
| K64 | `encoding`: `application/x-www-form-urlencoded` encode and decode, by the WHATWG rules | — | the WHATWG vectors (space as `+`, `%2B`, non-ASCII as UTF-8 percents); a bad percent sequence decodes as the Rust `form_urlencoded` crate decodes it, byte for byte; the GitHub authorize URL of `github_tests.rs` |

### 6.2 mopm

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| L0 | `komira_toolchains` beside the existing komira cell, and one package that depends on `komira//src/json:json`; AGENTS.md section 2's Mojo rules name `service/mojo/` beside `tests/` and `examples/` | — | that package's test, built in the pull request check on Linux x86_64; `//:agents` passes with the edited section |
| L1 | Rust only, no behaviour change: the constants that TypeScript tests read out of six Rust sources move to JSON files that the Rust embeds and the tests read (5.1) | — | each TypeScript test reads the JSON file and fails if a constant differs from the Rust answer; the Rust tests pass unchanged |
| L2 | `mopm_registry_core`: the error catalogue, tokens, CSRF, `return_to`, versions | L0 | `token_vectors.json`; every code's status and message against `tests/contract/api/errors.json` and the catalogue tests of `error_tests.rs`, as data; the route vectors of `core/tests/return_to_routes.rs` |
| L3 | `mopm_registry_ports` and `mopm_registry_testkit`: the traits, the records, the memory stores, the in-process DynamoDB fake, the fixed clock and the seeded random source | K3, L2 | the auth, namespace and web-login contract suites of `mopm_testing`, ported, over the memory stores; the fake refuses each request the Rust fake refuses (`fake_dynamo/tests.rs`), and a request outside a grants file |
| L4 | `mopm_registry_aws`: the DynamoDB adapters the functions use, the Secrets Manager reader, the outbound HTTPS client with its failure classes | K31, L3 | the expected DynamoDB requests of `aws/src/dynamo_specifics.rs` and the `dynamo_*_tests.rs` files, as data; the contract suites over the adapters and the fake; a reply past the size limit, a timeout, a refused connection and a bad certificate each give their named failure |
| L5 | `mopm_web` | K64, L2, L3 | the contract examples `web-auth.json` and `tutorial-sandbox.json`, byte for byte; both `stage_settings` fixtures; each refusal of `apigw.rs`, `cookie.rs`, `edge.rs`, `csrf.rs` and `session.rs`, by code and message |
| L6 | `mopm_fn_web_session`, its binary and its zip | K60, BS7, BS8, BS9, L4, L5 | the ported `handler_tests.rs`, `flow_tests.rs` and `startup_tests.rs`; `e2e_test.zig` passes against the Mojo `bootstrap` unchanged |
| L7 | The switch of `web-session` (5.4) | L6 | the gate of 5.3 |
| L8a | `fn_web_login/e2e_test.zig` gains the callback: a GitHub stand-in on the same loopback server, the token exchange, `GET /user` and the rows written. The Rust `bootstrap` gains the test-only `--github-origin` (D16), and `mopm_testing` the TLS front `tls_front` | — | the new events, against the Rust `bootstrap`; a callback whose state does not match is refused |
| L8 | `mopm_fn_web_login`, its binary and its zip | L6, L8a | the ported tests of `start`, `callback`, `github`, `oauth`, `handler` and `runtime`; `device_login_rows.json`; a `web_logins` row written by the Rust `start` is consumed by the Mojo `callback`, and the reverse; `e2e_test.zig` unchanged |
| L9 | The switch of `web-login` | L7, L8 | the gate of 5.3 |
| L10a | `fn_tutorial_sandbox/e2e_test.zig` gains a signed-in request answered by an E2B stand-in behind `tls_front`, and one answered by E2B's 429. A fixed outside host gets the test-only endpoint flag of D16 | — | the new events, against the Rust `bootstrap`: the 201 body byte for byte; the 503 with `retry-after: 30` |
| L10 | `mopm_fn_tutorial_sandbox` with E2B, its binary and its zip | L6, L10a | the ported `handler_tests.rs`, `start_tests.rs`, `unavailable_tests.rs` and `e2b/src/lib_tests.rs`; each failure class gives its reason word; a key read that fails is retried on the next request; `e2e_test.zig` unchanged |
| L11 | The switch of `tutorial-sandbox` | L9, L10 | the gate of 5.3 |
| L12a | `fn_notifier/e2e_test.zig` gains a stage with `central`: a token and a notifications stand-in, an alarm event and an account event, and a 4xx that dead-letters. A fixed outside host gets the test-only endpoint flag of D16 | — | the new events, against the Rust `bootstrap`: the request bodies byte for byte, the credential's header and claims, its signature checked under the fixture key; the dead letter's `SendMessage` |
| L12 | `mopm_fn_notifier`, its binary and its zip | K62, K63, L6, L12a | the ported tests of `alarm`, `account`, `credential`, `tokens`, `handler`, `account_handler` and `startup`; a credential's signature verifies under the key derived from the fixture scalar and its header and claims equal the Rust bytes; episode rows written by each build are read by the other; `e2e_test.zig` unchanged |
| L13 | The switch of `notifier` | L11, L12 | the gate of 5.3 |
| L14 | Delete the four `fn_*` crates, `mopm_web`, `mopm_e2b`, the canary and the Rust zips, after every function has run Mojo on prod for the soak of open question 8. `mopm_core`, `mopm_ports`, `mopm_aws`, `mopm_validate` and `mopm_testing` stay whole: the unported Rust uses them | L13 | a deletion with no test of its own: every `e2e_test.zig` passes against the Mojo zips with no function crate left; the Cargo workspace builds without them; the supersession check (rule B22) |
| L15 | The last Rust deletion, once open question 1 is answered (a step of the registry's page if it recommends so): the remaining crates, `Cargo.toml`, `Cargo.lock`, `buildrules.lock.bzl`, `third_party/buildrules`, the `//:fmt` and `//:lint` targets, and AGENTS.md section 2's Rust rules | L14, open question 1 | a deletion: `//:agents` passes with the section gone; no target names a removed crate; the supersession check (rule B22) |

## 7. Decisions this page makes

- **D1.** The Mojo functions do what the Rust ones do on main at the time of each step, no more.
- **D2.** One komira package list and one K numbering with tierstore's, jobscheduler's and hostkeeper's pages; this
  page's steps are K62 to K64, and it cites build-settings' steps 7 to 9 by their numbers instead of renumbering them.
- **D3.** This page ports the four shipped functions and the library code they reach. The Rust that no function reaches
  (`mopm_validate`, the store and publish adapters, `mopm_core`'s records, index and display rules, the S3, SQS-publish and
  CloudFront adapters) is not ported here: it is not shipped (open question 1).
- **D4.** Each function is built for `runs-on = "aws-lambda"` and runs on `AwsLambdaRuntime`: one reactor, one
  invocation at a time, no threads of its own, no locks.
- **D5.** The zip stays one file named `bootstrap`. No function ships as Mojo before komira links a Mojo program
  statically (K60), unless the owner takes the fallback of open question 2.
- **D6.** The Zig end-to-end tests and the fixtures of 5.1 are the gate both builds face, with unchanged expected bytes.
  Each end-to-end test is first extended, against Rust, to the paths its port changes (L8a, L10a, L12a).
- **D7.** A function switches by its entry in the `function_zips` bundle and switches back by the revert. No alias, no
  stage setting and no traffic split is added (rule B20).
- **D8.** No new environment variable, secret, table, row field or grant comes with the port, and no flag but the
  test-only ones: `--trust-pem <file>` (open question 3) and the endpoint flags of D16 (`--github-origin` of
  `web-login`). Only the end-to-end tests pass them; on Lambda the command line is empty and each is inert. The Mojo
  port keeps each flag as the Rust has it.
- **D9.** No cryptographic code is written in Mojo: SHA-256, the constant-time compares, entropy and ECDSA P-256 are
  komira `crypto`'s, over aws-lc, as hostkeeper's Decision D15 says for all of komira.
- **D10.** The Rust of the four functions and their libraries keeps its normal work during the port; a step ports main
  as it is when the step starts. The Rust no function reaches is frozen once open question 1 is answered.
- **D11.** Constants that TypeScript tests read out of Rust sources move to data files first (L1), so no test reads a
  program's source.
- **D12.** `mopm_e2b` folds into `mopm_fn_tutorial_sandbox`, and the HTTP port becomes komira's `http_client` with the
  failure classes kept in `mopm_registry_aws`.
- **D13.** The order is `web-session`, `web-login`, `tutorial-sandbox`, `notifier`. `web-session` first: the smallest,
  with no outbound HTTPS. K64 comes with it, as every function needs it through `mopm_web`. The notifier last: it alone
  needs K62 and K63, and the ES256 credential.
- **D14.** `mopm_testing` is not ported as a crate. The Mojo tests use memory stores and an in-process DynamoDB fake on
  komira's connector seam; the wire is judged from outside by the Zig tests.
- **D15.** The Lambda packaging tools stay Zig (build tooling). The Rust canary is deleted at L14; the first Mojo
  function, `web-session`, is the proof of the Mojo path through the same rules.
- **D16.** (The owner's ruling at step L8a.) Where a function calls a fixed outside host (GitHub, E2B), its
  `e2e_test.zig` reaches a stand-in on its own loopback server: the `bootstrap` takes a test-only endpoint flag that
  points it there, inert in production, and the test puts `tls_front` (`mopm_testing`: rustls on AWS-LC, the test
  certificate for 127.0.0.1 under the test CA) before that server, so each external call has a black-box test while the
  program speaks TLS as on Lambda. No TLS is written in Zig. Steps L8a, L10a and L12a use it.

## 8. Open questions

Each question has the recommended answer.

1. **The TypeScript registry, and the Rust built to replace it.** The registry API is TypeScript (`service/api/src`,
   18,929 lines, seven functions) and is the larger shipped server code; the Rust tree started a port of it that serves
   nothing yet (`mopm_validate` and the (e) rows of section 2.2: 4,567 production lines). **Stop the Node-to-Rust port, and write a second page that moves `service/api` to Mojo
   directly**, over the packages of this page (`mopm_registry_core`, `_ports`, `_aws`) and with the same oracles: the
   validator corpus, the API transcripts and seeds of `service/api/test/transcripts`, the contract examples. Until that
   page is approved, the unported Rust stays as it is and gets no new work (D10); when it is, that page's first step
   is L15, the last Rust deletion.
2. **When does K60 land, for Lambda?** **Wait for it.** hostkeeper's page needs the same static link for its daemon and
   tools, so it is one komira step for both. If komira's owners decline it, the fallback is a zip that holds `bootstrap`
   and a `lib/` folder found through `RUNPATH=$ORIGIN/lib`, with `zip_check` and the bundle's checks changed in their own
   reviewed pull request first, and each `e2e_test.zig` proving the function starts from that layout.
3. **`SSL_CERT_FILE` and rule S2.** No line of mopm's Rust reads it: the `rustls-native-certs` library does, as the
   standard name of a root file that replaces the system's. Only the end-to-end tests set it, to their own root CA; on
   Lambda it is unset and the system bundle of `provided.al2023` is used. komira's libraries read no environment, so in
   Mojo the entry (`app_entry`) would read it: new code of ours reading a variable that rule S2 does not list (platform
   markers, secrets, provider credentials). **Answered: no code of ours reads it; the Mojo entry takes a
   `--trust-pem <file>` flag that only the end-to-end tests pass, one of the test-only flags D8 names.** The Rust
   `bootstrap`s read no such flag: until they are deleted the tests keep setting `SSL_CERT_FILE` for them.
4. **x86_64 or arm64?** **x86_64, as today**, through L14. K60 covers both platforms; a move to arm64 is a later change of
   the construct and the bundle, with its own end-to-end runs.
5. **The cold start.** A static Mojo program may start faster or slower than the Rust one, and sign-in is a page a user
   waits on. **Read each function's init duration from the beta stage's logs before its prod switch**, and write it in
   the switch's pull request as a reading. No test asserts a time (rule T10), and no reading blocks a switch by itself.
6. **The notifier's place.** [build-settings.md](build-settings.md) open question 2 asks what a Lambda function for
   events that are not HTTP gets. **The same `runs-on = "aws-lambda"`**, through `app_entry`'s `run` (its section "A
   program that is not a request router") and the pump of K63. No new value of the setting.
7. **Does pinning komira make a cycle?** komira pins released mopm builds (`mopm_pins.bzl`); mopm already pins a komira
   commit for its end-to-end compiler (`.buckconfig`). **No cycle**: one pins a release, the other a source commit, and neither build runs the other's sources. The
   komira pin here moves through the same update path as this repository's other pins.

8. **How long is the soak** before the next function switches, and before L14? **One full `promote.yml` run of a later
   commit on all three stages with no revert, and seven days on prod with no alarm episode the function's change
   caused.** The owner sets it in each switch's pull request; it is a wait between steps, not a test (rule T10).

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
