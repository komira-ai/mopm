# The registry API in Mojo: the inventory of `service/api`, the package map, the threads, the build and the switch

> **Status note.** This page is a proposal; whether the registry API moves to Mojo is not decided. The four website
> functions (`web-session`, `web-login`, `tutorial-sandbox`, `notifier`) stay in Rust, and the port of them in
> [mojo-mopm.md](mojo-mopm.md) is stopped; that page is superseded. So two things below no longer hold: this page's
> reuse of that port's packages and steps (`mopm_registry_core`, `mopm_registry_ports`, `mopm_registry_aws`, `mopm_web`,
> `mopm_registry_testkit`, steps L0 to L14 and K62 to K64), and its step L15, which deletes the Rust workspace. Both must
> be rewritten if the proposal goes ahead.

Status: **proposal, for review. Nothing on this page is built.** No port work starts before the owner approves this page.
The seven TypeScript functions keep serving every stage until each one switches, and the TypeScript keeps its normal
work until then; a port step ports main as it is when the step starts (Decision D10).

This is the second page of the move of mopm's shipped server code to Mojo. The first,
[mojo-mopm.md](mojo-mopm.md), ports the four Rust Lambda functions. Its open question 1 recommended moving the
TypeScript registry API (`service/api`) to Mojo directly, rather than finishing the Rust port of it, and the owner
answered its open questions as follows. This page is written to those answers:

1. The Rust port of the registry stops: the Rust that no function reaches gets no new work, and this page moves
   `service/api` to Mojo directly.
2. A function ships as Mojo only once komira links a Mojo program statically (K60); there is no `lib/` fallback.
3. No code of ours reads `SSL_CERT_FILE`. The entry takes a `--trust-pem <file>` flag that only the end-to-end tests
   pass. It is the one exception the owner made to [mojo-mopm.md](mojo-mopm.md)'s Decision D8 (no new flag), and this
   page uses the same flag.
4. x86_64, as today, through [mojo-mopm.md](mojo-mopm.md)'s step L14.
5. Init durations are readings written in each switch's pull request, never a test.
6. A function for events that are not HTTP gets `runs-on = "aws-lambda"` through `app_entry`'s `run`.
7. (Not about this page.)
8. The soak is as [mojo-mopm.md](mojo-mopm.md) open question 8 says.

Every claim on this page is marked. **MEASURED:** a command was run, and the page shows it (the appendix holds the
long ones). **STATED:** read in the file or document that the claim names. **INFERRED:** a judgement, not checked
by running anything.

## The inventory

`service/api/src` is 113 TypeScript files and 18,929 lines (MEASURED: `git ls-files 'service/api/src/*.ts' | xargs
cat | wc -l`, and `| wc -l` without `cat` for the files). TypeScript has no inline test sections, so every line of
`src/` counts. The lines that are test support, generated, or reached by no function are counted in their own rows
below.

**What ships.** `service/api` ships seven Node.js 22 Lambda functions from one bundle directory (STATED:
`service/api/package.json` `build`, one esbuild entry per function; `service/infra/stacks/lib/api-stack.ts` and
`publish-stack.ts`, `lambda.Code.fromAsset(handlerDir)` for each). None sets an architecture, so all are x86_64, the
CDK default (STATED: `grep -rn architecture service/infra/stacks/lib` finds only `rust-function.ts`). The **Reaches**
column is the import closure of the function's entry file: every `src/` file it reaches through imports that are not
`import type` (MEASURED: the closure command of the appendix).

| Function | Entry | Trigger | Memory, timeout | Reaches | Mojo home |
|---|---|---|---|---:|---|
| `api` | `http/lambda.ts` | the HTTP API: 23 `/api/v1` routes, 29 `/api/v2` routes, `GET /index/config.json` | 1024 MB, 25 s | 74 files, 14,375 lines | `mopm_fn_api` (step R30) |
| `index-reader` | `http/index-lambda.ts` | `GET /index/{proxy+}` | 256 MB, 10 s | 11 files, 1,426 lines | `mopm_fn_index_reader` (R18) |
| `validator` | `publish/validator-lambda.ts` | SQS FIFO `validate`, batch 1, at most 5 at once | 3008 MB, 300 s | 75 files, 12,796 lines | `mopm_fn_validator` (R26) |
| `indexer` | `publish/indexer-lambda.ts` | SQS FIFO `index`, batch 1 | 1024 MB, 120 s | 62 files, 10,996 lines | `mopm_fn_indexer` (R24) |
| `group-validator` | `publish/group-validator-lambda.ts` | SQS FIFO `group`, batch 1, at most 2 at once | 3008 MB, 300 s | 76 files, 13,346 lines | `mopm_fn_group_validator` (R28) |
| `group-sweeper` | `publish/sweeper-lambda.ts` | EventBridge, every 5 minutes | 256 MB, 60 s | 63 files, 11,096 lines | `mopm_fn_group_sweeper` (R22) |
| `native-mirror` | `publish/native-mirror-lambda.ts` | EventBridge, every 6 hours | 1024 MB, 120 s | 64 files, 11,185 lines | `mopm_fn_native_mirror` (R20) |

The triggers, memory and timeouts are STATED (`api-stack.ts`: `Handler`, `IndexReader`, `V2_ROUTES`, `READ_ROUTES`,
`PUBLISH_ROUTES`, `CLAIM_ROUTES`, `AUTH_ROUTES`; `publish-stack.ts`: `Validator`, `Indexer`, `GroupValidator`,
`GroupSweeper`, `NativeMirror` and their `EventSourceMapping`s and rules). The route counts are MEASURED: 6 read, 9
publish, 1 claim and 7 auth routes under `/api/v1`, and `sed -n 92,121p service/infra/stacks/lib/api-stack.ts | grep -c
'method:'` gives 29 for `/api/v2`.

The large closures of the five worker functions are an artefact of the bundle, not of what they run: each imports
`publish/wiring.ts`, and through it the auth services and the publish services (INFERRED from the closure, and STATED
by the readers of each row in section 2.2, which name the call sites). The Mojo functions link only what they call
(section 2.3).

**What does not ship as a function.** The bundle also holds three operator tools, which a person runs by hand with
the stage's credentials (STATED: `service/docs/runbook.md`; `src/ops/*`). They reach 64 to 65 files each (MEASURED,
appendix). Of the 18,929 lines, 17,327 are reached by at least one function, 780 only by the operator tools, and 822
by nothing (MEASURED, appendix). The 822 are the in-memory stores the tests use (`memory-store.ts`,
`publish/memory.ts`), the type-only files `publish/types.ts`, `publish/ports.ts` and `raw-port.ts`, which the bundle
erases, the barrel `index.ts`, and `publish/takedown.ts`, which an operator calls by hand (STATED:
`service/docs/runbook.md`, the takedown section).

**The inventory by area.** Section 2.2 gives every row. The totals:

| Area | Files | Lines | Ported to Mojo | Not written in Mojo, and why |
|---|---:|---:|---:|---|
| `http/` and `gen/` | 14 | 3,377 | 1,755 | `gen/registry-v2.ts`, 1,622: generated; the generator gains a Mojo emitter (R8) |
| `auth/` | 22 | 3,794 | 3,587 | the barrel, 19; the in-memory stores, 188, which go to the test kit |
| `publish/` | 37 | 6,401 | 6,114 | `sigv4.ts`, 140: komira's `aws_core` signs; `publish/memory.ts`, 147: test kit. (`takedown.ts`, 29, is ported as an operator tool, R32) |
| top-level files | 20 | 3,198 | 2,859 | `memory-store.ts`, 328: test kit; the barrel `index.ts`, 11 |
| `validate/` | 11 | 1,379 | 1,099 | `bzip2.ts`, 280: no function can reach the format it reads (section 2.2) |
| `ops/` | 9 | 780 | 780 | ported as operator tools, not functions (R32; open question 1) |
| **Total** | **113** | **18,929** | **16,194** | **2,735** |

The 16,194 lines that move are 15,385 lines of the seven functions (307 of them the type-only files `publish/types.ts`,
`publish/ports.ts` and `raw-port.ts`, which the bundle erases but whose shapes the Mojo ports keep) and 809 lines of operator tools (`ops/` and
`publish/takedown.ts`). The 2,735 that do not move are 1,622 generated, 663 test support, 30 barrels, 140 replaced by
komira's `aws_core` and 280 unreachable. (MEASURED: per area, `git ls-files 'service/api/src/<area>/*.ts' | xargs cat |
wc -l`; per row, the command of the appendix; the rows add up to 18,929.)

**The tests.** `service/api/test` holds 169 TypeScript files of 38,191 lines and 160 JSON files (MEASURED: `git ls-files
'service/api/test/*.ts' | xargs cat | wc -l`, and the same with `| wc -l` for each extension). The package's coverage
floor is 98.97% of lines and 93.46% of branches (MEASURED: `cat service/api/coverage_floor.txt`). The data among them
are the oracles of section 5.3.

**The Rust port of the registry.** [mojo-mopm.md](mojo-mopm.md) counts 4,567 production lines of Rust that port parts of
this TypeScript and that no function reaches: the (e) rows of `mopm_aws`, `mopm_core` and `mopm_ports`, and
`mopm_validate` (STATED there, section 2.2 and the appendix). With `mopm_testing`, the five crates are 11,914
production lines (MEASURED: that page's `prod()` per crate gives 2,187, 1,804, 889, 2,160 and 4,874). No group publish
is ported in Rust (STATED: `service/lambda/core/README.md`, "Group publish rows"). This page ports from the
TypeScript, which is what ships, not from the Rust. The five crates are deleted in step L15, the last step of this page
(section 6.2).

## How this page is written

This page says where every module of `service/api/src` goes when the registry is written in Mojo on top of komira. It
follows [mojo-mopm.md](mojo-mopm.md) in shape and rule: a part that another komira module would plausibly use goes to
komira; a part that only mopm needs stays in this repository. It keeps **one komira package list and one numbering of
komira steps** with the four pages before it: tierstore's (komira-ai/tierstore, `docs/design/mojo-tierstore.md`),
jobscheduler's (komira-ai/jobscheduler, `docs/design/mojo-jobscheduler.md`), hostkeeper's (komira-ai/hostkeeper,
`docs/design/mojo-hostkeeper.md`) and [mojo-mopm.md](mojo-mopm.md). The highest K step on those four pages is K64
(MEASURED: `grep -ohE '\bK[0-9]+\b' docs/design/mojo-*.md | sort -t K -k2 -n | tail -1` in each repository gives K24,
K45, K61 and K64), so this page's komira steps are K65 to K69.

It reuses the Mojo packages of [mojo-mopm.md](mojo-mopm.md): `mopm_registry_core`, `mopm_registry_ports`,
`mopm_registry_aws`, `mopm_web` and `mopm_registry_testkit`. Their steps there (L2 to L5) build the part the four Rust
functions use; this page's steps extend them with the registry's part.

Section 1 is the end state. Section 2 is the package map: the komira packages, every module of `service/api/src`, and
mopm's Mojo packages. Sections 3 to 5 say how it works: threads and I/O, the build, and the formats, the oracles and the
switch. Section 6 is the order of work, one pull request per step, with the tests written first. Section 7 lists the
decisions. Section 8 lists the open questions, each with a recommended answer.

komira was read at its main branch on the day this page was written: the `README.md` of the packages under `src/` and
the files this page names. Where this page says komira does not have a thing, the search is named. Nothing was measured
on a running function.

## 1. The end state

- Seven shipped programs written in Mojo, built in this repository against komira packages: the `bootstrap` of each
  function of the inventory. Each is built for `runs-on = "aws-lambda"` ([build-settings.md](build-settings.md)) and
  packaged by the same `lambda_zip` rule into a one-file zip, as the four functions of [mojo-mopm.md](mojo-mopm.md) are
  (INFERRED: the rule takes any executable named `bootstrap`; STATED: `tools/lambda/README.md`).
- Each program does what the TypeScript function does on main at the time of its step, no more (Decision D1): the
  same routes and bytes, the same DynamoDB rows, the same queue messages, the same S3 objects, the same calls to
  GitHub, the login service and conda-forge. Section 5.1 lists the formats.
- The API runs on `serve` (API Gateway events), the index reader on `serve`, and the five workers on `run` with the
  pump of K63 for SQS and scheduled events (Decision D4).
- The reusable parts are komira packages. The registry uses 26 komira packages: 15 as they are, 9 extended and 2 new
  (section 2.1). Five of its komira steps are new, K65 to K69.
- mopm keeps only mopm logic: 9 Mojo library packages (4 from [mojo-mopm.md](mojo-mopm.md), extended, and 5 new), 7
  function packages and their binaries, 1 operator-tool package with its binaries, and the test kit, under
  `service/mojo/` (section 2.3).
- The oracles stay what they are and judge both builds: the API transcripts and seeds, the validator corpus, the
  contract cases, the handler fixtures, the wire and repodata goldens (section 5.3). Where an oracle is TypeScript code
  today, a step first makes it data, green on TypeScript.
- The TypeScript package is deleted after every function has run Mojo on prod for the soak (step R33). The last Rust,
  the five crates and the Cargo workspace, goes in step L15 (Decision D15).

### 1.1 What does not change

- The routes, their methods, statuses, headers and bodies (STATED: `spec/api/openapi.yaml`, `spec/api/openapi-v2.yaml`;
  the cases of `tests/contract/api` and `tests/contract/api-v2`). One value is added: `/health`'s `impl` gains `mojo`
  (step R6, additive under rule B8).
- The tables and their rows: the registry's tables of `service/infra/stacks/lib/data-stack.ts`. A row keeps the
  attributes the reader does not know, as the TypeScript does (STATED: `dynamo-store.ts`, `fromItem` spreads the
  rest; `test/wire/unknown-attributes.test.ts`).
- The queues and their message bodies, FIFO group ids and deduplication ids; the account notices sent to the
  notifier's queue.
- The channel bucket's keys and objects: `repodata.json` and `.zst` byte for byte, the sparse index files, the takedown
  files, the quarantine keys, the conda-forge name mirror (its decoded content; section 5.2).
- The presigned upload: the signed `content-length` and `x-amz-checksum-sha256` headers that the released command line
  sends back (STATED: `publish/aws.ts`, `S3Presigner`; `publish/service.ts`, `put_headers`).
- The secrets (`mopm/<stage>/github-oauth`) and the identity tokens and keys the registry checks.
- The metrics and logs the stacks read: the embedded-metric-format lines (namespace `Mopm/Registry`, the metric names
  and dimensions the alarms of `publish-stack.ts` use) and the log reason words.
- The deployment's shape: each function keeps its construct id, its role, its memory, timeout, trigger, concurrency
  caps, alarms and dead-letter queue. At its switch, only its runtime (`provided.al2023`), handler (`bootstrap`) and code
  (the zip) change (section 5.4).
- The grants, but one: each function's role gains `dynamodb:GetItem` on the config table's `stage_settings` item, which
  five of them cannot read today (step R7, Decision D8). The API already reads the config table.
- The configuration as the operator sees it: the same per-stage values, written by the same CDK code. They move from
  environment variables to the `stage_settings` item (Decision D8).

### 1.2 What is not ported

- **Generated code:** `gen/registry-v2.ts`. The generator (`tools/api_gen.zig`, Zig) gains a Mojo emitter, which writes
  the route table, the error tables and the types the code uses (step R8).
- **Test support in `src/`:** `memory-store.ts`, `publish/memory.ts`, `auth/memory-auth-store.ts` and the memory part
  of `auth/namespaces.ts`. Their rules go to `mopm_registry_testkit`, held to the same store contract suites.
- **Signing:** `publish/sigv4.ts`. komira's `aws_core` signs and presigns; the TypeScript vectors check it (step R13).
- **`validate/bzip2.ts`:** it decodes `.tar.bz2`, which the validator refuses before decoding unless a caller lists the
  format in `allowedFormats`, and no caller does (MEASURED: `grep -rn allowedFormats service/api/src` finds only the
  option and its default in `validate/index.ts`). The Mojo validator refuses `.tar.bz2` as `format_not_allowed`, as the
  TypeScript does with its default (Decision D12).
- **The barrels** (`index.ts`, `auth/index.ts`): Mojo packages export by their own layout.
- **The Rust port of the registry** (the five crates): not ported, deleted at L15.
- **The CDK apps, the site, the command line:** out of scope. The CDK changes this page needs are named in its steps
  (R7, the switches and R33).

## 2. The package map

Each row has one of five letters, as on the sibling pages:

- **(a)** an existing komira package, used as it is;
- **(b)** an existing komira package, extended (the row says what is added);
- **(c)** a new komira package (the row names it and says who else can use it);
- **(d)** mopm-only Mojo code, in this repository;
- **(e)** not written in Mojo by this page.

### 2.1 The komira packages: one list with the four sibling pages

The columns **ts**, **js**, **hk** and **mopm** are the letters of tierstore's, jobscheduler's, hostkeeper's and
[mojo-mopm.md](mojo-mopm.md)'s section 2.1; **reg** is this page's. A dash means that page does not use the package
(STATED: the 2.1 tables of the four pages). **Steps** names the komira steps of the combined numbering that the
registry needs. Package existence is MEASURED: `ls src/<package>` in komira (`unicode_norm`, `aws_cloudfront` and
`app_entry` do not exist).

**Used as they are (a): 15 packages.**

| Package | ts | js | hk | mopm | reg | What the registry uses it for | Evidence |
|---|---|---|---|---|---|---|---|
| `json` | a | a | a | a | a | events, rows, bodies, messages; members kept in order, so a body is written in the order the TypeScript writes it; duplicate members kept in order, so mopm reads the last, as `JSON.parse` does; the string escapes are `JSON.stringify`'s | STATED: komira `src/json/src/json/write.mojo` header (two-character escapes, `\u00XX` for other control bytes, UTF-8 copied); `duplicates.mojo` |
| `datetime` | a | a | a | a | a | RFC 3339 with milliseconds and `Z` (every stored time), the UTC day of the rate counters | STATED: komira `datetime/README.md` |
| `komira_error`, `awslc` | a | a | a | a | a | the error type; aws-lc under `crypto` and TLS | STATED: komira `awslc/README.md` |
| `crypto` | b | b | b | a | a | SHA-256 (ids, hashes, etags, checksums), constant-time compare of token hashes, system entropy for secrets and ids | STATED: komira `crypto/README.md` (`sha256`, `constant_time_eq_n`, `SystemEntropy`) |
| `http_core` | a | b | b | a | a | request and response types; the scripted connector of the unit tests | STATED: komira `http_core/README.md`; `aws_sqs/README.md` (`ScriptedConnector`) |
| `async_rt` | b | b | b | a | a | `AwsLambdaRuntime`: one reactor on the calling thread (section 3) | STATED: komira `src/async_rt/runtime/aws_lambda_runtime.mojo` (`worker_count`) |
| `aws_core` | b | b | – | a | a | SigV4 signing and presigning (replaces `publish/sigv4.ts`), the credential chain from the `AWS_*` variables, the region, the endpoint override of the tests, the send with `max_attempts` | STATED: komira `aws_core/README.md`; `sigv4.mojo` (`sigv4_presign` signs the headers it is given) |
| `aws_secretsmanager` | – | – | – | a | a | `GetSecretValue` of the OAuth app secret; `ResourceNotFoundException` by name | STATED: komira `aws_secretsmanager/README.md` |
| `http_server` | b | b | b | a | a | the dispatcher the API Gateway pump drives | STATED: [build-settings.md](build-settings.md) section 2 |
| `runtime_paths` | a | a | a | a | a | scratch folders in tests | STATED: komira `runtime_paths/README.md` |
| `containers` | b | b | b | a | a | nothing beyond what exists | INFERRED |
| `jose`, `jwks` | – | – | a | – | a | ES256 verification of the login service's identity tokens over its key set; RS256 verification of CI's OIDC tokens over GitHub's key set. The claims are checked by mopm over the verified payload, because the registry's rules (a fractional `exp`, a list of audiences, `sub_kind`) are not a stock claim policy | STATED: komira `jose/README.md` (`JwsVerifier`, the payload of a verified token), `jwks/README.md`; `auth/identity-token.ts`, `auth/oidc.ts` |
| `zlib` | – | b | a | – | a | raw inflate of the `.conda` zip entries with the declared size as the cap, CRC-32, gzip level 9 of the name mirror and its bounded gunzip | STATED: komira `zlib/README.md` (`zlib_inflate_into`, `ZLIB_WINDOW_BITS_RAW`, `ZLIB_WINDOW_BITS_GZIP`, `zlib_crc32`) |

A row that names several packages counts each one.

**Extended (b): 9 packages.**

| Package | ts | js | hk | mopm | reg | What the registry adds, beyond the sibling pages | Steps | Evidence |
|---|---|---|---|---|---|---|---|---|
| `http_client` | a | b | b | b | b | nothing beyond K31: a given trust PEM (the `--trust-pem` flag), a time limit per request, a response size limit (16 MiB for the conda-forge shards) | K31 | STATED: komira `http_client/README.md`; `publish/native-mirror-job.ts` |
| `clock` | b | b | b | b | b | nothing beyond K3: the `Clock` trait and a manual clock; a monotonic reading for the group budgets | K3 | STATED: komira `clock/README.md` ("there is no process-wide override"); `publish/group-service.ts`, `publish/group-validator.ts` (`performance.now`) |
| `aws_sqs` | – | – | – | b | b | nothing beyond K62: `SendMessage` with `MessageGroupId` and `MessageDeduplicationId`; `GetQueueAttributes` exists (the group tool's queue depths) | K62 | STATED: komira `aws_sqs/README.md` ("SendMessage ... not generated"); `publish/aws.ts` (`SqsFifoQueue`, `SqsQueue`, `SqsQueueDepth`) |
| `aws_lambda_http` | – | – | – | b | b | nothing beyond K63: its pump for events that are not HTTP takes the SQS events (batch size 1) and the scheduled events | K63 | STATED: komira `aws_lambda_http/README.md` (the three pumps: API Gateway, API Gateway with ticks, authorizers) |
| `encoding` | a | a | a | b | b | nothing beyond K64: the form encoding of GitHub's device and token requests | K64 | STATED: `auth/github.ts` |
| `aws_dynamodb` | – | – | – | a | b | `TransactWriteItems` with `ClientRequestToken`, and `TransactionCanceledException` with its `CancellationReasons` | K65 | MEASURED: `grep -rln TransactWrite src/aws_dynamodb --include=*.mojo` in komira finds one test comment and no operation; STATED: komira `aws_dynamodb/README.md` (the operations list) |
| `compression` | – | a | a | – | b | a zstd decode that hands its output to a caller's sink chunk by chunk, so a decompression bomb stops at the cap plus one chunk, and that can skip the content checksum | K67 | STATED: komira `compression/README.md` (`zstd_decompress_into`, `zstd_decompress_once`: one destination, no stream); `validate/zstd-read.ts`, `validate/collector.ts` |
| `aws_s3` | b | – | – | – | b | `PutObject` with a checksum header the caller gives (`x-amz-checksum-sha256`) in place of the default CRC32 | K68 | STATED: komira `aws_s3/README.md` ("PutObject ... carry a CRC32 request checksum"); `publish/aws.ts` (`S3Channel.put`) |
| `unicode_norm` | – | – | c | – | b | the full lower-case mapping (with Unicode's special casing) beside K49's NFKC, at one pinned Unicode version | K49, K69 | STATED: hostkeeper's page, K49; `validate/layout.ts` (`checkCollisions`: NFKC, lower-case, NFKC) |

**New (c): 2 packages.** Their names were checked against komira's `src/` (MEASURED: `ls src`).

| Package | ts | js | hk | mopm | reg | What it holds | Who else uses it | Steps |
|---|---|---|---|---|---|---|---|---|
| `app_entry` | – | – | – | c | c | `serve` and `run`; the start check | every komira program built for a place ([build-settings.md](build-settings.md)) | BS9 |
| `aws_cloudfront` | – | – | – | – | c | `CreateInvalidation`: the XML body, a caller reference, signed in `us-east-1` | any komira program that publishes behind CloudFront | K66 |

**Counts.** The registry uses 26 komira packages (`komira_error`, `awslc`, `jose` and `jwks` each count as one): 15
as they are, 9 extended and 2 new. Its own komira steps are K65 to K69; it also needs K3, K31, K49, K60, K62, K63 and
K64 of the sibling pages, and BS7, BS8 and BS9 of [build-settings.md](build-settings.md).

**Not used, and why.** `log`: its structured line redacts values and caps them at 2 KiB (STATED: komira
`log/README.md`), and the registry's lines (the embedded-metric-format lines among them) must be written whole, so
`mopm_registry_core` writes them with `json`. `objectstore_s3`: its presigner signs only `host` with an unsigned
payload (STATED: komira `objectstore_s3/README.md`, `presign.mojo`), and the registry's presigned PUT signs the length
and the checksum, so the registry uses `aws_s3` and `aws_core.sigv4_presign`. `zip`: it reads through a file system,
accepts zip64 and data descriptors, and names its refusals differently (STATED: komira `zip/README.md`); the
validator's zip reader is strict policy whose refusal texts are the corpus's verdicts, so it stays in
`mopm_registry_validate`. `tar` (K36): the same reason; the validator's tar reader is 173 lines of policy. `identity_token`:
it requires `sub` and `org` to be hyphenated UUIDs (STATED: komira `identity_token/README.md`), which the login
service's tokens are not held to. `rate_limit`: a fixed-window limiter in memory; the registry's counters are DynamoDB
rows with a ceiling and refunds. `aws_metrics`: it reads metrics; the registry writes lines. `xml`: `aws_s3` and
`aws_core` read the XML answers themselves. A regular expression package: komira has none (MEASURED: `ls src | grep -i
regex` is empty); the registry's patterns are anchored character classes, written as scanners in mopm (section 5.2).
A MessagePack package: none (MEASURED: `grep -rli msgpack src --include=*.mojo --include=README.md` is empty); the name
mirror reads a small subset by hand, as the TypeScript does.

### 2.2 Every module of `service/api/src`

The **Lines** column is MEASURED by the row command of the appendix. A file split across rows names its line range.
The **Goes to** column names the mopm packages of 2.3 and the komira packages of 2.1. The **Notes** say what a port
must keep; each is STATED from the files the row names unless marked.

**`http/` and `gen/`: 3,377 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `gen/registry-v2` | 1,622 | e | generated into `mopm_registry_core` (R8) | Written by `tools/api_gen.zig` from `spec/api/mopm/registry/v2/*.proto` (its first line says so). At run time the API uses the error table, the reasons, the route table and `matchRoute` (most literal segments wins, first on a tie); the rest is types. |
| `catalogue`, `auth-catalogue`, `v2-catalogue` | 128 | d | `mopm_registry_core` | The message and hint templates by code; `render` fills `{word}`; an unknown code or error becomes `internal_error`; a reason is kept only when the code lists it; the body's keys are `code, message, hint, reason` in that order. |
| `router`, `v2-reads` | 579 | d | `mopm_registry_http` | The order of dispatch (`/index/config.json`, then `/api/v2`, then the v1 publish, auth and read routes); cursors (base64url of compact JSON, at most 512 characters); limits 1 to 100; search folding; the projections (pending versions hidden, newest first, `latest`, the README cap in UTF-8 bytes); the etag is the SHA-256 of the body. |
| `auth-routes`, `v2-namespaces`, `v2-routes` | 350 | d | `mopm_registry_http` | Body limits of 64 KiB and 128 KiB, measured in UTF-16 units; the three AWS error names that mean "not ready" (`ResourceNotFoundException`, `AccessDeniedException`, `UnrecognizedClientException`) answer `unavailable`; the v2 switch over the generated operation ids. |
| `publish-routes` | 251 | d | `mopm_registry_http` | The order of checks of each publish and group route (read-only first where it applies, then the token, then the body); an unreadable read-only switch refuses writes; the status codes (200, 201, 202). |
| `lambda` | 247 | d | `mopm_fn_api`; `app_entry` (c), `aws_lambda_http` (b) | Start once and keep only a successful start; the read-only flag per request; the body (base64 when the event says so); the start reads the `stage_settings` item, and a malformed one fails the start. The wiring it does from environment variables comes from the item instead (D8). |
| `oauth-secret` | 85 | d | `mopm_registry_aws`; `aws_secretsmanager` (a) | Only `client_id` is read; a good answer is kept 5 minutes, a failure 30 seconds; the fixed failure words. |
| `index-lambda`, `index-reader` | 115 | d | `mopm_fn_index_reader`; `aws_s3` | The path is matched still percent-encoded and its key recomputed from the name, so an encoded dot or slash never matches; 404 `not_in_index`, 502 `index_unavailable`; `cache-control: public, max-age=60`; the etag is the quoted SHA-256 hex. |

**`auth/`: 3,794 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `types`, `errors`, `login-links` | 309 | d | `mopm_registry_core` (records, codes, `decideLink`); `mopm_registry_ports` (`AuthStore`) | Optional fields absent, not null; the two code-to-status tables; the answer order of `decideLink`. |
| `index` | 19 | e | — | A barrel. |
| `tokens` | 330 | d | `mopm_registry_core` (grammar, hash, base32), `mopm_registry_auth` (`TokenService`, `Authenticator`); `crypto`, `encoding` | `mopm_` and base32 of 25 random bytes; the hash; the four security schemes; at most 50 live tokens; `last_used_at` written at most every 60 s; the constant-time compare. The token vectors are shared with the Rust (`service/lambda/core/tests/fixtures/token_vectors.json`). |
| `tokens-v2` | 100 | d | `mopm_registry_auth` | The same checks and texts as `tokens`, in the same order, over full names. |
| `namespaces` (lines 1-114 and 171-216), `namespace-access`, `org-members` | 398 | d | `mopm_registry_core` (grammar, reserved set, `decideSet`, `decideRemove`), `mopm_registry_auth` (access, members, `ensureUserNamespace`), `mopm_registry_ports` (`NamespaceStore`) | The last-owner rule; the sort orders (JavaScript `<`); the notices sent only for an added or removed member. |
| `namespaces` (lines 115-170), `memory-auth-store` | 188 | e | `mopm_registry_testkit` (d) | The memory stores: the rules the DynamoDB adapters keep, held by one suite over both. |
| `dynamo-auth-store` | 456 | d | `mopm_registry_aws`; `aws_dynamodb` (b: K65) | The seven auth tables; `github_id` as a string beside `github_id_num`; TTLs in epoch seconds beside the ISO text; conditional puts; `linkLogin` and `removeLoginLink` as one two-row transaction, retried 3 more times when lost. |
| `dynamo-namespace-store`, `owned-packages` | 318 | d | `mopm_registry_aws`; `aws_dynamodb` (b: K65) | Create-once with a re-read on loss; member changes as a transaction on `members_rev`, retried 3 more times; a removed member is a row with `role: removed`, never deleted; `transactionLost` only for a `ConditionalCheckFailed` reason. |
| `github` | 173 | d | `mopm_registry_aws`; `http_client` (b), `encoding` (b: K64) | The device-code, token, user and membership calls with their headers; the poll's error words; 404 and 403 of the membership lookup mean "not a member". No time limit today (open question 4). |
| `login-service`, `identity-token` | 318 | d | `mopm_registry_aws` (the client), `mopm_registry_auth` (the claim rules); `jose`, `jwks` (a), `http_client` (b) | Four calls with a 10 s limit; ES256 only; the key set fetched per token; the order of the checks; `exp - iat` at most 300 s; no leeway. |
| `device-login`, `org-register` | 500 | d | `mopm_registry_auth` | The poll interval rules; the 2FA rule; the session token (`fresh_until` 15 minutes; 30 days from GitHub, 14 days from the login service); the order of the refusals of an organisation registration. |
| `oidc`, `ci-publishers`, `bounded` | 643 | d | `mopm_registry_auth`, `mopm_registry_aws` (the key-set fetch); `jose`, `jwks` (a) | RS256 only; the key set kept 10 minutes and fetched again on an unknown `kid` at most once a minute; 60 s leeway; the jti claimed only after every check; at most 500 packages; the CI publishers grammar and its per-stage rules; `mapBounded` keeps the error of the lowest index (section 3). |
| `account-notices` | 42 | d | `mopm_registry_auth`; `aws_sqs` (b: K62) | Three events written `kind` first, then the fields in a fixed order; a failed send is logged and the request carries on. The Rust notifier reads them. |

**`publish/`, the single publish, the workers and the adapters: 3,713 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `errors`, `catalogue`, `display`, `source-commit` | 255 | d | `mopm_registry_core` | 33 codes copied from the spec's `x-mopm-errors`; the display metadata rules (lengths in UTF-16 units, JavaScript's `\s`, the WHATWG URL parse of `repository` and `homepage`; section 5.2). |
| `config`, `flags` | 286 | d | `mopm_registry_core` (the limits and policies), `mopm_registry_aws` (`DynamoFlags`) | The limits and their clamps; the groups policy and claim limits; each switch read consistently and kept 5 seconds; a failed read refuses writes. The limits come from the `stage_settings` item, not the environment (D8). |
| `service`, `claim`, `create` | 894 | d | `mopm_registry_publish` | Begin, commit, yank, status, claim, create: the order of checks; the publish id (SHA-256 of name, row key and the sorted upload ids); the rate counters and their expiry at the next UTC midnight; the commit order (lock, uploads, publish, message) that a retry repairs. |
| `types`, `ports` | 292 | d | `mopm_registry_ports` | The upload and publish records and the queue messages; the object store, presigner, invalidator, queue, flags and publish-store traits. Type-only in TypeScript, but the messages' keys and their order are the wire. |
| `dynamo-publish-store` | 173 | d | `mopm_registry_aws`; `aws_dynamodb` | Conditional puts only; six key kinds in `publishes`; retries of 8, 8 and 40 attempts that decide failure. |
| `sigv4` | 140 | a | `aws_core` | Not ported. The TypeScript's known-answer vectors (`test/publish/sigv4.test.ts`) check komira's signer and presigner in R13. |
| `aws` | 353 | d | `mopm_registry_aws`; `aws_s3` (b: K68), `aws_sqs` (b: K62), `aws_cloudfront` (c: K66), `aws_core` | The S3 rules (absent on 404 and 403; a 403 for an exact key confirmed by a list), create-only puts answered `exists` on 412, the presigned PUT, the FIFO deduplication id cut to `sha256:<hex>` past 128 characters, the invalidation. |
| `memory` | 147 | e | `mopm_registry_testkit` (d) | The memory ports and `FakeS3Upload`. |
| `wiring` | 90 | d | each function's start | The stage, the region, the graph of each function. |
| `takedown` | 29 | d | `mopm_registry_ops` (R32) | Called by hand from the runbook today; becomes a flag-only operator tool (D13). |
| `validator` | 361 | d | `mopm_registry_publish` | The order of the validate flow; archives one at a time; the copy to the channel by create-only writes after a second hash check; the cut of messages to 500 characters (UTF-16 units). |
| `indexer` | 278 | d | `mopm_registry_publish` | The three index messages; `.json` before `.zst`; the invalidation's caller reference; correctness rests on one job per FIFO group. |
| `native-mirror-job`, `native-mirror-reader`, `native-mirror-lambda` | 249 | d | `mopm_fn_native_mirror` (the job), `mopm_registry_publish` (the reader); `http_client` (b), `compression` (b: K67), `aws_s3` | All subdirectories or nothing; at least 1,000 names each; a 16 MiB download and a 64 MiB decoded cap; the MessagePack subset read by hand; the reader never throws and holds its last good copy. |
| `validator-lambda`, `indexer-lambda`, `group-validator-lambda` | 166 | d | `mopm_fn_validator`, `mopm_fn_indexer`, `mopm_fn_group_validator`; `aws_lambda_http` (b: K63), `app_entry` (c) | Start once; an unknown message is logged and dropped; any other error fails the event, so SQS retries and the dead-letter queue takes over; one log line per message. |

**`publish/`, groups: 2,688 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `group-keys`, `group-lifecycle`, `group-read`, `group-readmes` | 287 | d | `mopm_registry_core` (keys, lifecycle), `mopm_registry_group` (reads, readmes) | The upload ids are SHA-256 of `JSON.stringify` of an array, so the compact text must be the same (section 5.2); an unparsable deadline counts as past; README objects decoded as strict UTF-8 with a leading byte-order mark kept. |
| `group-service` | 846 | d | `mopm_registry_group` | The group id; create, abort, load; the slot on the actor's list (5 compare-and-set tries); the preflight; the counters charged once per attempt with a refund; reserving within a time budget and resuming. |
| `group-commit`, `group-yank-request` | 333 | d | `mopm_registry_group` | The order of the commit checks; the commit request hash; the yank state machine and its texts. |
| `group-chain`, `group-yank` | 540 | d | `mopm_registry_group` | Repodata hops, then index hops in write order, then the flip; the gates; the deduplication ids `grp:<gid>:<attempt>:...`; the operator-facing log lines. |
| `group-validator` | 533 | d | `mopm_registry_group`; `clock` (b) | The three phases; the budget (start a member only if two of the slowest fit before 280 s); burn and reject; the write order (dependencies first, cycles as one unit by name). |
| `group-sweeper`, `sweeper-lambda` | 149 | d | `mopm_registry_group`, `mopm_fn_group_sweeper` | Stalled after 35 minutes (validating) or 10 (otherwise); at most 3 resends; never ends a group; three metrics. |

**Top-level files: 3,198 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `errors`, `types`, `version` | 252 | d | `mopm_registry_core` | The version grammar with components of any length, compared as numbers; one spelling. |
| `state` | 172 | d | `mopm_registry_core` | The version state machine and the five group events (stage, publish, burn, yank, unyank), which the Rust does not have; a no-op returns the row unchanged. |
| `names`, `channel-paths` | 146 | d | `mopm_registry_core` | The name grammar; the keyword, built-in and standard-module lists, held equal to `src/core/names.zig` and the toolchain's list by tests; repodata directories. |
| `builds` | 173 | d | `mopm_registry_core` | Build strings, build rows (`<version>+<build>`), the fold of builds into their version. |
| `canonical-json`, `zstd`, `repodata` | 163 | d | `mopm_registry_core` | Keys sorted in UTF-16 order, integers only; a zstd frame of raw blocks, written by mopm, needing no compressor; `repodata.json` byte for byte. |
| `index-files` | 211 | d | `mopm_registry_core` | The sparse index's keys and lines; the takedown files; `/index/config.json`. |
| `group` (lines 1-151), `group-store` (lines 1-212 and 290-307) | 381 | d | `mopm_registry_core`; `crypto` | Group rows and views; bitmaps; the commit token; the header checks. |
| `store`, `raw-port`, `group-store` (lines 213-289) | 192 | d | `mopm_registry_ports` | The `Store`, `GroupStore`, `RowDeleter` and raw version traits. |
| `group` (lines 152-475) | 324 | d | `mopm_registry_ports` | The version funnel: up to 5 rounds of reads that project group rows; its caches kept across invocations (section 3.3). Both store adapters build it, so it sits beside the traits (Decision D5). |
| `metrics` | 72 | d | `mopm_registry_core` | The embedded-metric-format line; a broken sink never fails a request. |
| `central-settings` | 115 | d | `mopm_web` (its `settings`); `aws_dynamodb` | The six `central_*` attributes, all or none, are already parsed by `mopm_web`'s settings (STATED: `service/lambda/web/src/settings.rs`); one parser for both. |
| `dynamo-store` | 658 | d | `mopm_registry_aws`; `aws_dynamodb` (b: K65) | Create-once with audit in one transaction; updates conditional on `rev`, 5 attempts; the group commit with `ClientRequestToken`; the search index; unknown attributes kept. |
| `memory-store` | 328 | e | `mopm_registry_testkit` (d) | The memory adapter that defines the store rules. |
| `index` | 11 | e | — | A barrel. |

**`validate/`: 1,379 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `codes`, `limits`, `collector` | 143 | d | `mopm_registry_validate` | 47 rules onto 7 rejection codes; the caps; the bomb guard (total and ratio, checked before a chunk is kept). |
| `zip`, `tar` | 297 | d | `mopm_registry_validate`; `zlib` (a) | The strict zip of a `.conda` (16 entries at most, no zip64, overlapping spans refused) and the tar reader with its path rules; every message is a verdict of the corpus. |
| `zstd-read` | 17 | d | `mopm_registry_validate`; `compression` (b: K67) | Streams into the collector; the content checksum is not verified. |
| `bzip2` | 280 | e | — | Unreachable with the options any caller passes (section 1.2; D12). |
| `layout` | 54 | d | `mopm_registry_validate`; `unicode_norm` (b: K49, K69) | The collision key (NFKC, lower-case, NFKC) and the allow-list. |
| `metadata`, `index` | 540 | d | `mopm_registry_validate`; `crypto`, `json` | The order of checks; the facts; the manifest and index rules; the warnings. |
| `native-mirror` | 48 | d | `mopm_registry_validate`; `zlib` (a) | The mirror object: a header line and sorted names, gzip level 9; a decode error means "no mirror", a warning, never a refusal. |

**`ops/`: 780 lines.**

| Modules | Lines | Disp. | Goes to | Notes |
|---|---:|---|---|---|
| `group-ops`, `group-ops-main`, `group-ops-bin` | 198 | d | `mopm_registry_ops` | Flags only; `status` reads, `fail` is a dry run without `--apply`; exit codes 0 to 4. |
| `remove-login-link/*` | 125 | d | `mopm_registry_ops` | A dry run prints a digest; `--apply=<digest>` must match it. |
| `delete-global-names/*` | 457 | d | `mopm_registry_ops`, or retired (open question 1) | A held tool, run by its owner per stage; dry run by default; `--apply=<digest>`. |

### 2.3 The mopm Mojo packages

The Mojo code goes under `service/mojo/`, beside the packages of [mojo-mopm.md](mojo-mopm.md). Each package has a README
with examples that run as tests, a BUCK file and its own coverage floor of 99% lines and 99% branches (rule T3). This is
a starting list; a step may split a package. The two pure packages read no clock and open no socket.

| Layer | Packages | TypeScript lines it takes (MEASURED, appendix) |
|---|---|---:|
| pure | `mopm_registry_core` (extended), `mopm_registry_validate` (new) | 2,548 and 1,099 |
| ports | `mopm_registry_ports` (extended) | 808 |
| adapters | `mopm_registry_aws` (extended) | 2,534 |
| web | `mopm_web` (its settings parser extended); `mopm_registry_http` (new) | 115 and 1,180 |
| services | `mopm_registry_auth`, `mopm_registry_publish`, `mopm_registry_group` (new) | 2,013, 1,533 and 2,688 |
| functions | `mopm_fn_api`, `mopm_fn_index_reader`, `mopm_fn_validator`, `mopm_fn_indexer`, `mopm_fn_group_validator`, `mopm_fn_group_sweeper`, `mopm_fn_native_mirror` | 867 in all |
| app | seven binaries, `fn_api_bin` to `fn_native_mirror_bin`, each a `mojo_binary` with `runs_on = "aws-lambda"` whose `main` forwards to its library (rule T4) and is the `bootstrap` of its zip | — |
| operator tools | `mopm_registry_ops`, and one binary per tool, built for the operator's machine | 809 |
| test | `mopm_registry_testkit` (extended) | 663 |

A row's count is the lines of the 2.2 rows whose main home it is; a row that splits across packages counts once, at the
first package it names. The nine rows add up to 16,857, and with the 2,072 lines of `gen/`, `sigv4.ts`, `bzip2.ts`
and the barrels to 18,929 (MEASURED).

The Mojo rules of this repository (M1 to M15, AGENTS.md section 2) apply to all of it: no pointer type in a public
signature (M1); a `# SAFETY:` comment on every `UnsafePointer` (M3); no FFI in mopm's packages (M9), so sockets, TLS,
entropy, zlib and zstd are komira's; `.mojoc` packages with `deps` as the full transitive closure (M11); files under
1000 lines (M15), so `group-service.ts` (846 lines) is a module of its own and the Rust `metadata.rs` (1,181 lines) is
not a model.

### 2.4 Choices, and why

- **Port from the TypeScript, not from the Rust.** The TypeScript is what serves; the Rust port has no group publish,
  no mirror, no warnings, and several documented differences (STATED: `service/lambda/validate/README.md`,
  "Differences"; `service/lambda/core/README.md`). The Rust files that port a module are a reading aid only.
- **One package per layer of service.** Auth, publish and groups are three packages because each is over 1,500 lines
  and each function needs only some of them: the index reader links none, the sweeper links groups and not auth. The
  TypeScript bundle links all of them into every function because of `publish/wiring.ts` (the inventory). (INFERRED
  for the sizes of the Mojo binaries.)
- **The validator is its own pure package.** It is bytes in and a verdict out, with its own corpus; two functions use
  it, and the command line's conformance check uses its TypeScript twin today (STATED: `ci.yml` runs
  `tests/pack_conformance/check.mjs` against `dist-validate`). Step R33 points that check at a Mojo build of the
  package.
- **The scanners are mopm's.** The registry's patterns (names, namespaces, versions, builds, tokens, ids, hosts) are
  anchored character classes. Each becomes a small scanner in `mopm_registry_core` beside its grammar, tested with a
  trailing newline and non-ASCII input (section 5.2). A general regular expression package would be a speculative
  seam (rule B20).
- **The generated tables stay generated.** The route table and the error tables come from the `.proto` files through
  `tools/api_gen`, which already writes TypeScript, Zig and OpenAPI. A Mojo emitter beside them keeps one source.

## 3. Threads and I/O on komira's runtime

### 3.1 Today

Each function is one Node.js event loop. Most work is a chain of awaited calls, but several places keep up to 16 or
25 calls in flight (STATED: `Promise.all` and `Promise.allSettled` in `auth/bounded.ts` (16), `group.ts` (batches of
25), `publish/group-service.ts`, `group-read.ts`, `group-readmes.ts`, `group-commit.ts`, `group-yank-request.ts`,
`group-chain.ts`, `group-yank.ts`, `publish/group-validator.ts` and `dynamo-store.ts` (batches of 16)). Where the
order of the results matters, the code takes the error of the lowest index or sorts afterwards, so the answer does not
depend on which call finishes first (STATED: `auth/bounded.ts`; `group-service.ts`, `requireOwners`). The group
budgets assume this overlap (STATED: `group-service.ts`, `groupCreateBudgetMs`; `group-validator.ts`, the 280 s safe
end). Calls start in array order, because `Promise.all` starts each before awaiting any (INFERRED from the JavaScript
semantics).

### 3.2 In Mojo: one reactor, and the batches

`runs-on = "aws-lambda"` builds `AwsLambdaRuntime`: one reactor on the calling thread, `worker_count()` 1 (STATED:
komira `src/async_rt/runtime/aws_lambda_runtime.mojo`). A Lambda sandbox runs one invocation at a time.

| Lane | Size | Runs | Never does |
|---|---|---|---|
| The invocation | 1 | the handler of one event: its DynamoDB, S3, SQS, CloudFront and HTTPS calls | run two events at once |

The first port runs each batch serially, in array order (Decision D4). The calls and their order are then the ones the
TypeScript starts, which is what the handler fixtures record; only the overlap is lost. A group create that runs out of
its time budget already saves its progress and answers `reserving`, and the client resumes it (STATED:
`group-service.ts`, `reserveAll`); a group job that runs out pauses and sends itself again (STATED:
`group-validator.ts`, `pause`). So a slower batch changes how many calls a group takes, not what it does. Whether to
keep several calls in flight on the one reactor is open question 3.

### 3.3 Memory and warm state

No function changes its memory setting (the table of the inventory). The validators hold one archive and its unpacked
bytes at a time, bounded by the caps of `validate/limits.ts` (100,000,000 bytes and 512 MiB), as the TypeScript does.
Between invocations a warm sandbox keeps what the TypeScript keeps at module level, as fields of the handler: the
settings read at start, the read-only and groups switches (5 seconds), the OAuth client id (5 minutes, failures 30
seconds), GitHub's key set (10 minutes), the funnel's settled group ids and member lists, the indexer's set of
subdirectories already given an empty index, and the validators' copy of the name mirror (STATED: the files of each).
With one invocation at a time these need no lock.

## 4. The build

The same as [mojo-mopm.md](mojo-mopm.md) section 4: komira is the git external cell named `komira`, pinned by commit,
with one pin for the end-to-end compiler and the port; the Mojo packages load komira's rules
(`@komira//tools/build/mojo:defs.bzl`); `toolchains/BUCK` gains `komira_toolchains` (that page's step L0). A pull
request builds and tests on Linux x86_64 only (rule B9 of this repository), the functions' own platform.

**Three differences from today's TypeScript build.**

- **One zip per function, built on the farm.** The TypeScript is one bundle directory built by `npm run build` inside
  `deploy.yml` and `service-ci.yml` (STATED). A Mojo function is a zip of `//service/infra/stacks:function_zips`,
  built once per commit by `function-zips.yml` and checked by `deploy.yml` before and after the deploy (`check-zips`,
  `check-deployed`), as the four Rust functions are today (STATED: `service/infra/stacks/BUCK`,
  `lib/function-zips.ts`). Each switch adds its function to the bundle and to the list `check-deployed` reads.
- **A deploy without the zips must not delete a function.** Today a deploy without the `rustZipDir` context creates no
  Rust function, and so deletes them (STATED: `lib/app.ts`). A switched registry function must not vanish that way: the
  stack refuses to synthesize a switched function without its zip, and a stack test holds it (step R19, the first
  switch).
- **No esbuild, no npm, after R33.** Until then the TypeScript bundle is still built and deployed for the functions not
  yet switched.

## 5. The formats, the oracles and the switch

### 5.1 What the two builds share

During the move both builds run at once: one function is Mojo while the functions it sends messages to, or reads rows
from, are TypeScript, and during a deploy old and new code of one function overlap. Each format below is read and
written by both, with the same bytes, or a step adds the test that holds it (rule B8).

| Format | Defined in | Fixtures and tests |
|---|---|---|
| The routes' answers: statuses, headers, bodies, the error bodies | `spec/api/openapi.yaml`, `openapi-v2.yaml`; the catalogues; `gen/registry-v2.ts` | `tests/contract/api` (210 cases) and `api-v2` (248 cases) (MEASURED: `jq '.cases|length'` per file, summed); the transcripts (section 5.3) |
| The registry's rows in the 17 tables of `data-stack.ts` | `dynamo-store.ts`, `publish/dynamo-publish-store.ts`, `auth/dynamo-auth-store.ts`, `auth/dynamo-namespace-store.ts` | `service/api/test/fixtures/wire/*.json` (6 files of recorded requests); `test/wire/unknown-attributes.test.ts`; `device_login_rows.json`, `namespace_user_row.json` (shared with the Rust) |
| The queue messages: `validate`, `index`, `index_pkg`, `index_takedowns`, `validate_group`, `flip_group`, `yank_group`, and the account notices | `publish/types.ts`; `group-commit.ts`, `group-chain.ts`, `group-yank.ts`; `auth/account-notices.ts` | step R4 records one message of each kind from the TypeScript; each build's tests read the other's |
| The ids: publish id, group id, upload and README upload ids, commit request hash, commit token, audit ids, FIFO group and deduplication ids, invalidation caller references | `publish/service.ts`, `group-keys.ts`, `group-service.ts`, `group-store.ts`, `group-chain.ts`, `indexer.ts` | `service/api/test/fixtures/group-id-vectors.json`; step R4 adds the others |
| The channel objects: `repodata.json` and `.zst`, the sparse index lines, the takedown files, the quarantine keys | `repodata.ts`, `zstd.ts`, `index-files.ts`, `channel-paths.ts` | `service/api/test/fixtures/repodata.*.json` (byte for byte); `tests/contract/examples` (`index-record`, `index-config`, `takedowns`) |
| The presigned PUT and its signed headers | `publish/aws.ts`; `publish/sigv4.ts` | `test/publish/sigv4.test.ts` (AWS's known answers); `test/publish/aws.test.ts` |
| The name mirror object | `validate/native-mirror.ts` | step R4 adds one object written by the TypeScript; the Mojo reader decodes it and the TypeScript reader decodes the Mojo one |
| The `stage_settings` item | `service/infra/stacks/lib/stage-settings.ts`; `central-settings.ts`; `service/lambda/web/src/settings.rs` | `service/lambda/web/tests/fixtures/stage_settings_item*.json`; step R7 adds the registry's keys and their fixture |
| The embedded-metric-format lines and the log reason words | `metrics.ts`; the handlers | the stacks' alarms read the metric names (`publish-stack.ts`); step R4 records the lines |
| The `/health` answer | `http/router.ts`, `getHealth` | `e2e.yml` reads `impl`, `stage`, `commit` |
| The zip and its `sums` | `tools/lambda` | `zip_check.zig`; `deploy.yml`'s checks |

### 5.2 Refusals, departures and JavaScript's rules

The Mojo functions refuse what the TypeScript refuses, with the same codes and texts. The TypeScript's answers rest on
JavaScript rules that Mojo does not have by default, so the port writes them down and tests each one (STATED: the
readers of each row, and the Rust port's notes on the same rules in `service/lambda/core/src/display.rs` and
`service/lambda/validate/src/js.rs`):

- **Strings are UTF-16.** Lengths (`description` 512, `reason` 280, a request body's 64 KiB, `q` 64, a cursor 512), cuts
  (`slice(0, 500)` of a message, `slice(0, 80)` in a metadata text) and sort orders (`<`, `sort()`, `localeCompare`
  on ASCII) are in UTF-16 code units. `mopm_registry_core` gives a UTF-16 length, cut and compare over UTF-8 text.
- **JavaScript's whitespace.** `\s` includes the no-break space, U+FEFF and the Unicode spaces.
- **`JSON.stringify` and `JSON.parse`.** Compact output, members in the order they were built, an absent optional
  member omitted (never `null`), integers without a fraction; on input, the last of duplicate members wins, and `1.0`
  or `1e0` is the integer 1. The ids hashed over `JSON.stringify` text (group, upload, README and commit hashes) must
  equal the TypeScript's for every input, or a resumed group misses its own rows; R4's vectors hold them.
- **Times.** `toISOString` always writes milliseconds and `Z`; an unparsable stored deadline counts as past.
- **Patterns.** `^` and `$` match only at the ends of the text, so a trailing newline is refused; `[a-z]` is ASCII.
- **The URL parse** of `repository` and `homepage` is WHATWG's `new URL`. komira has no WHATWG parser (INFERRED:
  `http_client`'s `Url.parse` does not claim it). The port writes the subset the rule needs (an `https` URL, no
  whitespace, at most 2,048 characters) and holds it to the cases of `test/publish/display.test.ts`.
- **Unicode.** NFKC and lower-casing follow one pinned Unicode version (open question 6).

Where Mojo cannot hold what JavaScript accepts, the departure is named, refused with a stated code, and tested:

1. **A lone surrogate escape in a JSON text** (`"\ud800"`): komira's parser refuses it (STATED: komira
   `src/json/src/json/parse.mojo` header), and a Mojo string cannot hold it. A request body answers `invalid_request`;
   an archive's manifest answers the rule the corpus uses for unreadable JSON. No corpus case and no transcript has one
   (INFERRED from the Rust port passing the corpus with the same refusal, `service/lambda/validate/README.md`).
2. **A base64 text with bytes outside the alphabet:** Node ignores them; komira's decoders refuse them (STATED: komira
   `encoding/README.md`). A cursor answers `invalid_request` "cursor is not recognised", the answer the TypeScript gives
   to any cursor it cannot read. A request body flagged base64 answers `invalid_request`, as the Rust functions do
   (STATED: [mojo-mopm.md](mojo-mopm.md), section 2.2, `apigw`).
3. **The text of a JavaScript error** (a stack in a log line, `String(cause)` in a start failure): not reproduced. Log
   lines keep their keys and reason words; the `error` field holds the Mojo error's message.

No other departure is planned. A difference that a test finds and this list does not name is a defect of the port.

### 5.3 The oracles, and the gate

The oracles exist today; the column **Judges Mojo by** says how a Mojo build faces each one.

| Oracle | Size (MEASURED) | Today | Judges Mojo by |
|---|---|---|---|
| The API transcripts: `service/api/test/fixtures/transcripts/{scenarios,golden}`, and the seeds | 34 scenarios, 345 requests, 18 seeds; no `/api/v2` path (`jq` over the goldens) | a TypeScript runner calls the router in process over memory stores, with a fixed random rule and `req-N` ids, and compares the golden text (STATED: `test/transcripts/README.md`, `runner.ts`) | a Mojo test in `mopm_registry_http` that does what `runner.ts` does over the test kit's memory ports: the same seeds, clock steps, random rule and ids; status, ordered headers and body bytes equal (R17). R2 first records `/api/v2` transcripts from the TypeScript |
| The contract cases: `tests/contract/api`, `api-v2` | 210 and 248 cases | `//:contract` checks the files against the spec (Zig); the TypeScript replays v1 cases with seed files and v2 cases with recipes written in TypeScript (`replay-v2-recipes.ts`, 603 lines) | R1 turns the v2 recipes into seed files, green on TypeScript; then the same Mojo test replays both sets |
| The validator corpus: `tests/validator_corpus` | 221 cases over 207 archives, 40 accepted | the TypeScript records `verdicts.json`; the Zig generator writes the archives; the Rust validator replays it | a Mojo test of `mopm_registry_validate` that replays all 221 and compares each verdict as a JSON value (R11) |
| The handler fixtures: `service/api/test/fixtures/handlers` | 44 files and 12 events: 22 `api`, 8 `validator`, 8 `indexer`, 5 `group`, 1 `sweeper` | `test/lambda/handlers.test.ts` replays them over a scripted DynamoDB and a recorder of AWS HTTPS requests (signatures excluded); none for the index reader or the name mirror | R3 adds fixtures for the index reader and the name mirror; R5 builds a Zig driver that replays each fixture against a `bootstrap` on loopback (section 5.3.1) |
| The wire goldens: `service/api/test/fixtures/wire` | 6 files | the store tests; the stacks' grant check | the adapter tests of R13 compare their DynamoDB requests with them |
| The repodata goldens | 3 files | `test/repodata.test.ts`; the Rust core | byte for byte in R9 |
| The stage end-to-end runs: `e2e.yml` | — | after each deploy on main: health, the read surface, the index, a group publish with the real command line | unchanged except `EXPECTED_IMPL`, which becomes `mojo` in the API's switch (R31) |

#### 5.3.1 The Lambda replay

The Rust functions are judged as built programs by a Zig test each (`e2e_test.zig`), which plays the Lambda Runtime
API, DynamoDB and Secrets Manager on loopback ([mojo-mopm.md](mojo-mopm.md), section 2.4). The registry has no such test;
its handler fixtures are data that only a TypeScript test reads. Step R5 adds one Zig driver, `lambda_replay`, that
reads a handler fixture, starts the `bootstrap` with `--trust-pem` and the test's own root, and plays on loopback, port
0: the Runtime API, DynamoDB (marshalling the fixture's document-client values to the wire's attribute values and
back), S3, SQS, CloudFront, Secrets Manager and the login service (whose URL is in the `stage_settings` item the driver
serves). It compares the posted responses, the calls and their order, and the request bodies, byte for byte, as
`handlers.test.ts` does. The fixture's environment becomes the `stage_settings` item through the mapping of step R7.
GitHub, GitHub's key set and conda-forge have fixed addresses in the code; the replay does not reach them, and the Mojo
unit tests hold those calls through komira's scripted connector (Decision D9).

#### 5.3.2 The gate

A function switches to Mojo only when, on the pull request of its switch step:

1. `lambda_replay` passes every handler fixture of that function against the Mojo `bootstrap`, with the bytes the
   TypeScript fixture expects (it is a welded test of `lambda_zip`, so the Mojo zip does not build otherwise);
2. the Mojo unit tests read every fixture of 5.1 that the function touches; for the API, the transcripts and both
   contract sets; for the two validators, the corpus;
3. the messages and rows of 5.1 written by one build are read by the other.

After the merge, `promote.yml` deploys to beta and runs `e2e.yml` there, then gamma, then prod; a red run stops the
chain before the next stage (STATED: `service/docs/pipelines.md`). That is today's gate for every deploy.

### 5.4 How a function switches, and how it switches back

There are no Lambda aliases or weighted traffic here: a stage runs what CDK deployed at main's commit (STATED:
[mojo-mopm.md](mojo-mopm.md), section 5.4). So:

1. **The switch is one pull request per function.** It changes the function's construct in place: runtime
   `provided.al2023`, architecture x86_64, handler `bootstrap`, code the function's Mojo zip, and adds the zip to
   `function_zips`. The construct id, and so the function, its role, triggers, event source mappings, alarms and
   permissions, keep their logical ids (STATED: `publish-stack.ts` declares the mappings and targets by hand to keep
   them stable). The environment variables stay set until R33 and the Mojo program reads none of them.
2. **The merge deploys it**, stage by stage, behind the stage runs (5.3.2).
3. **Switching back is the revert** of that pull request, which deploys the TypeScript bundle for that function on
   every stage. Nothing a Mojo function writes is new (rule B8), so the TypeScript reads it.
4. **During a deploy** a stage can run old and new code of one function for a moment, and a message sent by one build
   is handled by the other. The formats of 5.1 make that safe, and R4's vectors prove the messages.
5. **The order** is `index-reader`, `native-mirror`, `group-sweeper`, `indexer`, `validator`, `group-validator`, `api`
   (Decision D14). Each switch waits for the soak on prod after the one before.
6. **Groups in flight need no pause.** The runbook's section "Cutting over to the Rust port" asks for no group in flight,
   because the Rust has no group publish (STATED: `service/docs/runbook.md`). The Mojo port has the whole group machine,
   with the same rows and messages, so a group may cross a switch. The API's switch (R31) replaces that section.
7. **The cold start** is read from each stage's logs before the prod switch and written in the pull request, as a
   reading.

## 6. The order of work

One step is one pull request. Each step writes its tests first; they fail before the code exists, and the pull request
check runs them. Steps K are in komira-ai/komira; steps BS are [build-settings.md](build-settings.md) section 8's; steps
L are [mojo-mopm.md](mojo-mopm.md)'s; steps R are this page's, in this repository. A step names the steps it needs.
Steps without a dependency can run at the same time.

The smallest piece that ships alone is the index reader: 115 lines of its own, read-only, one S3 call per request.

### 6.1 komira, bottom up: one numbering with the four sibling pages

Steps K1 to K24 are tierstore's, K25 to K45 jobscheduler's, K46 to K61 hostkeeper's and K62 to K64
[mojo-mopm.md](mojo-mopm.md)'s. The registry needs K3 (`clock`), K31 (`http_client`), K49 (`unicode_norm`), K60 (a
static `mojo_binary`), K62 (`SendMessage`), K63 (the pump for events that are not HTTP) and K64 (form encoding), and
BS7, BS8 and BS9 of [build-settings.md](build-settings.md). The steps below continue the numbering.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| K65 | `aws_dynamodb`: `TransactWriteItems` (Put, Update, Delete, ConditionCheck, `ClientRequestToken`), generated as the other operations are, and `TransactionCanceledException` with its `CancellationReasons` | — | the request for three conditional puts equals the golden; a cancelled answer with the reasons `None, ConditionalCheckFailed, None` gives the second item's code by index; a repeat with the same token is the same request |
| K66 | `aws_cloudfront`: new package, `CreateInvalidation` | — | the body for two paths and a caller reference equals the golden; a 201 answer parses; a 403 answer is a named error read from the XML |
| K67 | `compression`: a zstd decode into a caller's sink, chunk by chunk, that the sink can stop, with an option to skip the content checksum | — | a frame that decodes past the cap stops after the cap plus one chunk; a skippable frame is passed over; a frame with a wrong content checksum decodes when the caller skips the check and is refused when it does not |
| K68 | `aws_s3`: `PutObject` with a checksum header the caller gives in place of the default CRC32 (if tierstore's K15b, its SHA-256 checksum on uploads, lands this in `aws_s3` first, K68 becomes a test row of K15b) | — | the request headers of a create-only put with `x-amz-checksum-sha256` equal the golden and hold no CRC32 header; a 412 answer is the named precondition error |
| K69 | `unicode_norm`: full lower-case mapping with Unicode's special casing, at the version K49 pins | K49 | the special-casing cases of that Unicode version (U+0130 lower-cases to two code points); NFKC, lower-case, NFKC of the corpus's collision names equals the TypeScript's keys |

### 6.2 mopm

R1 to R4 add TypeScript tests and data only, green on the TypeScript, so that every later step has its oracle before
its code. R5 adds the Zig driver, R6 an additive value to the API's format, and R7 the configuration item and its grants;
none of them touches a function's behaviour.

| Step | Change | Needs | Tests written first |
|---|---|---|---|
| R1 | TypeScript tests only: the v2 contract recipes (`replay-v2-recipes.ts`) become seed files; `replay-v2.test.ts` reads them | — | the v2 replay passes with the seed files and fails when one seed row is changed |
| R2 | TypeScript tests only: `/api/v2` transcripts (scenarios and goldens) for namespaces, tokens, packages, publish and groups, recorded from the TypeScript; the runner learns the v2 steps | — | the new goldens equal the recorded text; a changed byte in one fails |
| R3 | TypeScript tests only: handler fixtures for the index reader and the name mirror; `handlers.test.ts` replays them | — | each fixture passes against the TypeScript handler and fails when its expected answer is changed |
| R4 | TypeScript tests only: vectors of 5.1 recorded from the TypeScript: one message of each kind, every id kind, a row with an unknown attribute after an update, the embedded-metric-format lines, one name mirror object, and the Unicode version Node reports | — | each vector is recomputed by the TypeScript and equals the file |
| R5 | Zig only: `lambda_replay` (5.3.1), in `tests/drivers`, with a test target per scenario | — | a stand-in `bootstrap` (Zig) that makes the recorded calls passes; one that changes a byte of a body, or the order of two calls, fails |
| R6 | `/health`'s `impl` gains `mojo` in the `.proto`; the generator's outputs (TypeScript, Zig, OpenAPI) move with it | — | `//:api_gen_test`; the TypeScript and Zig readers accept `mojo`; the command line reads a `/health` that says `mojo`; the released client's fixtures (`service/api/test/fixtures/released-client-v0.0.104`) replayed against a `/health` that says `mojo`, so the previous release reads the new value (rule B8) |
| R7 | CDK: the `stage_settings` item gains the registry's keys (the values the functions read from the environment today: bucket, queue URLs, channel URL and domains, distribution id, read-only, groups policy, CI publishers, the limits, version and commit, the OAuth secret's name, 2FA), written by `StageSettingsWriter` from the same values; each registry function's role gains `GetItem` on that item; a stack test holds that every registry function's name begins `mopm-<stage>-` | — | the stack test reads the item and compares it with the environment of each function, key by key; the grant is limited to the `stage_settings` key; `stage_settings_item_registry.json` is the item for beta |
| R8 | `tools/api_gen` gains a Mojo emitter: the route table, `matchRoute`, the error and reason tables and the types the code uses, into `mopm_registry_core` | L2 | a golden of the Mojo output in `//:api_gen_test`; `matchRoute`'s cases of `test/gen/registry-v2.test.ts`, as data, in a Mojo test |
| R9 | `mopm_registry_core`: records, versions, the state machine with the group events, builds, names, channel paths, canonical JSON, the raw-block zstd frame, repodata, the index files, the UTF-16 and JavaScript-rule helpers, the scanners | L2, R4 | the three repodata goldens byte for byte; the transition tables of `test/state.test.ts`, as data; the name lists equal `src/core/names.zig` and the toolchain's list; each scanner with a trailing newline and non-ASCII input |
| R10 | `mopm_registry_core`: the v1, auth, publish and namespace catalogues; the publish limits and policies; group rows, bitmaps, keys, the commit token and the header checks; the embedded-metric-format line; `mopm_web`'s settings parser reads the registry's keys | R7, R8, R9, L5 | `tests/contract/api/errors.json` and the v2 error cases, as data; `group-id-vectors.json` and R4's id vectors; R4's metric lines; `stage_settings_item_registry.json` parses, and each malformed key fails the start by name |
| R11 | `mopm_registry_validate` | K67, K69, R9 | all 221 corpus verdicts equal as JSON values; R4's mirror object decodes to its names; a mirror older than 24 hours and a missing one give the TypeScript's warnings |
| R12 | `mopm_registry_ports` and `mopm_registry_testkit`: the store, group, publish, auth and namespace traits and the version funnel; the memory stores; the in-process DynamoDB fake learns transactions | K3, L3, R10 | the store, group, publish, auth and namespace contract suites, ported from the TypeScript tests, over the memory stores; the fake refuses a transaction whose condition fails, with the reason by index |
| R13 | `mopm_registry_aws`: the DynamoDB stores, S3, the presigner, SQS, CloudFront, the GitHub and login service clients, the key-set fetches, the secret reader | K62, K64, K65, K66, K68, L4, R12 | the wire goldens as data; the contract suites over the adapters and the fake; a row's unknown attribute survives an update; AWS's SigV4 vectors and the TypeScript's presign vectors; a transaction lost four times is the named error; each adapter's attempt count on the fake |
| R14 | `mopm_registry_auth` | R12 | the ported auth tests; `token_vectors.json`; `device_login_rows.json`; identity tokens and OIDC tokens signed by the test's keys, each refusal in the TypeScript's order |
| R15 | `mopm_registry_publish`: begin, commit, yank, status, claim, create, the validate flow, the index flow, the mirror reader | R11, R12 | the ported publish tests over the test kit; R4's message vectors written and read |
| R16 | `mopm_registry_group`: create, commit, yank, the chain, the group job, the sweeper | R15 | the ported group tests, the concurrency tests as ordered scripts; `group-inventory.json`; a group created by the TypeScript is resumed by the Mojo, and the reverse |
| R17 | `mopm_registry_http`: the v1 and v2 routes, the projections | R1, R2, R14, R15, R16 | the 34 v1 transcripts and R2's v2 transcripts byte for byte; both contract sets replayed |
| R18 | `mopm_fn_index_reader`, its binary and its zip | K60, BS7, BS8, BS9, R3, R5, R7, R13 | R3's fixtures through `lambda_replay` |
| R19 | The switch of `index-reader` (5.4); the stack refuses a switched function without its zip | R18 | the gate of 5.3.2; a stack test: a deploy without the zip fails to synthesize |
| R20 | `mopm_fn_native_mirror` | K31, K63, R3, R5, R11, R13 | R3's fixtures through `lambda_replay`; conda-forge's shards from a scripted connector: a subdirectory under 1,000 names writes nothing |
| R21 | The switch of `native-mirror` | R19, R20 | the gate of 5.3.2 |
| R22 | `mopm_fn_group_sweeper` | K60, K63, BS7, BS8, BS9, R5, R7, R13, R16 | the `sweeper` fixtures through `lambda_replay` |
| R23 | The switch of `group-sweeper` | R21, R22 | the gate |
| R24 | `mopm_fn_indexer` | K60, K63, BS7, BS8, BS9, R5, R7, R13, R15, R16 | the `indexer` fixtures through `lambda_replay` |
| R25 | The switch of `indexer` | R23, R24 | the gate |
| R26 | `mopm_fn_validator` | K60, K63, BS7, BS8, BS9, R5, R7, R13, R15 | the `validator` fixtures through `lambda_replay` |
| R27 | The switch of `validator` | R25, R26 | the gate |
| R28 | `mopm_fn_group_validator` | R13, R16, R26 | the `group` fixtures through `lambda_replay` |
| R29 | The switch of `group-validator` | R27, R28 | the gate |
| R30 | `mopm_fn_api`; `/health` says `impl: mojo` | R6, R13, R17, R26 | the `api` fixtures through `lambda_replay`; the transcripts again over the built function's router |
| R31 | The switch of `api`: `EXPECTED_IMPL` in `e2e.yml` becomes `mojo` in the same pull request; the runbook's "Cutting over to the Rust port" section is replaced by this switch's revert | R29, R30 | the gate; the stage run's health check |
| R32 | `mopm_registry_ops`: `group-ops`, `remove-login-link`, `takedown-index` (from `publish/takedown.ts`), and `delete-global-names` unless open question 1 retires it; the runbook names the Mojo binaries | R13, R16 | the ported tests of `test/ops`: every refusal, every exit code, the digests equal the TypeScript's for the same input |
| R33 | Delete the TypeScript, after every function has run Mojo on prod for the soak: `service/api`, its `npm` build in `deploy.yml` and `service-ci.yml`, the asset path in the stacks, the environment variables; the fixtures the Mojo tests read move to `tests/registry/`; the conformance check of the command line builds the Mojo validator; the readers of `service/api` exports are pointed at the moved files | R31, R32 | a deletion with no test of its own: every Mojo test passes with the moved fixtures; no target names `service/api`; the supersession check (rule B22) |
| R34 | The data the site and the stacks read out of the five Rust crates moves out of them: `token_vectors.json`, `web_session_record.json`, `namespace_user_row.json`, `web_session_grants.json`, the constants the site reads from `core/src/token.rs`, and the visibility of `routes.json` | — | each reader passes with the moved file and fails if a constant differs |
| L15 | [mojo-mopm.md](mojo-mopm.md)'s last Rust deletion, extended here by the Rust build files that page leaves implicit (`rust-toolchain.toml`, `buildrules.bzl`, the `cargo_workspace` targets) and by R34: the five crates, `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml`, `buildrules.lock.bzl`, `buildrules.bzl`, `third_party/buildrules`, the `cargo_workspace` targets (`//:fmt`, `//:lint`), their lint list entries and exports in the root `BUCK`, and AGENTS.md section 2's Rust rules | L14, R34 | a deletion: `//:agents` passes with the section gone; no target names a removed crate; `git grep` finds no reference to the Rust crates (the Zig module `mopm_core` keeps its name); the supersession check (rule B22) |

## 7. Decisions this page makes

- **D1.** The Mojo functions do what the TypeScript ones do on main at the time of each step, no more. A behaviour
  change (a new time limit, a different retry) goes into the TypeScript first in its own pull request, then into the
  port (open question 4).
- **D2.** One komira package list and one K numbering with the four sibling pages; this page's steps are K65 to K69. It
  cites the sibling and build-settings steps by their numbers and renumbers none.
- **D3.** This page ports the seven functions, the code they reach, and the operator tools. Generated code is
  generated; test support goes to the test kit; `sigv4.ts` is replaced by komira; `bzip2.ts` is not ported (D12).
- **D4.** Each function is built for `runs-on = "aws-lambda"` on `AwsLambdaRuntime`: the API and the index reader
  through `serve`, the workers through `run` and K63's pump. One invocation at a time; the batches the TypeScript keeps
  in flight run serially, in array order, in the first port.
- **D5.** The version funnel lives in `mopm_registry_ports`, beside the traits it reads through, because both store
  adapters build it; it does no I/O of its own.
- **D6.** The oracles are data, faced by both builds with unchanged expected bytes. Where an oracle is TypeScript code
  today (the v2 recipes, the missing v2 transcripts, the two missing handler fixtures, the cross-build vectors), a step
  makes it data first, green on TypeScript (R1 to R4).
- **D7.** A function switches by changing its construct in place and switches back by the revert. No alias, no route
  split, no stage switch and no traffic split is added (rule B20; open question 2).
- **D8.** The Mojo functions read no environment variable of ours. Today the TypeScript reads 34 names of its own (the
  `MOPM_*` names and `CI_PUBLISHERS`; MEASURED: `grep -rhoE 'MOPM_[A-Z0-9_]+|CI_PUBLISHERS' service/api/src | sort -u`).
  Their values move to additive keys of the `stage_settings` item, which the deploy writes, as the Rust functions
  already read their settings (rule S2). The Mojo functions take the variables Lambda sets and the provider-standard
  `AWS_*` ones, and the one flag `--trust-pem`. Each function finds its stage in its name, which begins with its
  stack's name, `mopm-<stage>-api` or `mopm-<stage>-publish` (INFERRED from CDK's naming of functions that set no
  name; R7's stack test holds it). Naming the functions explicitly would replace them.
- **D9.** The Lambda replay plays every AWS service and the login service, and no host whose address is fixed in the
  code. GitHub, GitHub's key set and conda-forge are held by unit tests through a scripted connector, and by the stage
  runs. No flag is added to redirect them.
- **D10.** The TypeScript keeps its normal work during the port; a step ports main as it is when the step starts. The
  Rust that no function reaches gets no work.
- **D11.** No cryptographic code is written in Mojo: SHA-256, HMAC, the signers, the verifiers, the compare and entropy
  are komira's over aws-lc; zstd, zlib and bzip2 are komira's. The raw-block zstd frame of `zstd.ts` is a container,
  not compression, and is written by mopm, as the TypeScript does.
- **D12.** `validate/bzip2.ts` is not ported. The Mojo validator refuses `.tar.bz2` as `format_not_allowed`, as the
  TypeScript does with its default options; the `allowedFormats` option goes with it.
- **D13.** `publish/takedown.ts` becomes the operator tool `takedown-index`, flags only, dry run by default, because the
  runbook's step calls the TypeScript module by hand and that module goes at R33.
- **D14.** The order is `index-reader`, `native-mirror`, `group-sweeper`, `indexer`, `validator`, `group-validator`,
  `api`: from the smallest closure and the least-read output to the largest and most-read. The index reader only reads;
  the name mirror only feeds warnings; the API serves every user and goes last, once every format it writes has a Mojo
  reader on the other side.
- **D15.** L15, the last Rust deletion, is this page's last step. [mojo-mopm.md](mojo-mopm.md) open question 1 called
  it this page's first step; it needs L14, which waits for the four Rust functions' soaks, and R34, so nothing here
  waits on it and it is listed last. It can land as soon as L14 and R34 have.

## 8. Open questions

Each question has the recommended answer.

1. **`delete-global-names`: port it, or retire it?** It is a held, one-time tool that deletes flat package names after
   the move to namespaces, run by its owner stage by stage (STATED: `service/docs/runbook.md`, its section;
   `docs/design/namespaces.md`). **Retire it at R33 if it has run on all three stages by then; otherwise port it in
   R32.** Porting costs a CloudFront wildcard invalidation, a repodata rewrite and 901 lines of tests (MEASURED: `wc -l
   service/api/test/ops/delete-global-names.test.ts`) for a tool that runs three times.
2. **Switch the API as one function, or route by route?** The runbook and `e2e.yml` mention a per-stage list of routes
   served by another implementation (`rustRoutes`), which no code implements (MEASURED: `grep -rn rustRoutes service
   .github` finds a comment and the runbook). **One function.** A route split needs a second function, a second
   integration, a stage setting and a list that `e2e.yml` reads, all to be removed again; the transcripts and the
   contract cases judge every route before the switch, and the revert covers all of them.
3. **Several calls in flight on the one reactor?** The TypeScript keeps up to 16 or 25 calls in flight in group work
   (section 3.1). **Serial in the first port.** If the readings of the group create and the group job after their
   switches show a group needing more calls to finish than before, a later step runs the batches as tasks on the one
   reactor, if `AwsLambdaRuntime` drives several outstanding requests (INFERRED: its reactor polls completions; not
   checked with a running test). Never threads.
4. **Time limits the TypeScript does not set.** `auth/github.ts`, the key-set fetch of `auth/oidc.ts` and the S3, SQS
   and CloudFront calls of `publish/aws.ts` set none; the login service calls set 10 s (STATED). komira's client takes a
   limit per request, and the Rust sign-in uses 8 s for GitHub (STATED: [mojo-mopm.md](mojo-mopm.md), section 2.2).
   **Add the limits to the TypeScript first, one pull request (8 s for GitHub, 10 s for the key set, 10 s for AWS),
   then port them**, so the two builds answer a hung call the same way (D1).
5. **`impl: mojo`, or reuse `rust`?** **`mojo`**: it says what answers, and it is additive (R6).
6. **Which Unicode version?** NFKC and lower-casing decide `unicode_collision` verdicts. **The version the TypeScript
   runs on**, recorded by R4 from Node's own report, and pinned in K49 and K69. If K49 pins another, that page and this
   one agree before K69.
7. **The keys of the `stage_settings` item.** D8 moves the values of the 34 names the TypeScript reads (the `MOPM_*` names and `CI_PUBLISHERS`) into it. **Accept it**: the item is already
   the stage's settings, written by the deploy and read by the Rust functions; the alternative, a scoped exception to
   rule S2 for the registry's variables, would keep two ways to configure one stage.

## Appendix: how the numbers were measured

From the root of this repository, at the commit this page was written on.

Lines and files of `service/api/src`:

```text
git ls-files 'service/api/src/*.ts' | xargs cat | wc -l      # 18929
git ls-files 'service/api/src/*.ts' | wc -l                  # 113
```

The rows of section 2.2: a file `rows.tsv` holds one row per line, an id and the files of the row, where `file:a-b`
names a line range. Each row's count is `wc -l` of a whole file and `sed -n 'a,bp' file | wc -l` of a range, run from
`service/api/src`:

```text
while IFS=$'\t' read -r id files; do
  n=0
  for f in $files; do
    case $f in
      *:*) c=$(sed -n "$(echo "${f#*:}" | tr - ,)p" "${f%%:*}" | wc -l) ;;
      *)   c=$(wc -l < "$f") ;;
    esac
    n=$((n + c))
  done
  printf '%s\t%s\n' "$id" "$n"
done < rows.tsv
```

The rows add up to 18,929, and every file of `git ls-files '*.ts'` appears in exactly one row (whole, or by ranges that
cover it).

The reach of each function: a walk of the import graph from the entry file, following the relative `import` and
`export ... from` paths of each file and skipping the lines that begin `import type` (esbuild erases them), resolving
`x` to `x.ts` or `x/index.ts`. A file's lines are `wc -l`. The entries are the ten of `npm run build`
(`service/api/package.json`). The walk gives, in files and lines: `api` 74 and 14,375, `index-reader` 11 and 1,426,
`validator` 75 and 12,796, `indexer` 62 and 10,996, `group-validator` 76 and 13,346, `group-sweeper` 63 and 11,096,
`native-mirror` 64 and 11,185; the tools `group-ops` 64 and 11,145, `delete-global-names` 64 and 11,404,
`remove-login-link` 65 and 11,464. Reached by at least one function: 17,327 lines; by the tools only: 780; by nothing:
822. The walk counts what the bundle links, not what a function calls; the rows of 2.2 say which functions call each
module, read from the call sites.

The oracles: the first five lines from `service/api/test/fixtures`, the rest from the root of this repository:

```text
ls transcripts/scenarios | wc -l; ls transcripts/golden | wc -l; ls seeds | wc -l      # 34, 34, 18
jq '[.steps[]|select(.request)]|length' transcripts/golden/*.json | paste -sd+ | bc     # 345
jq -r '.steps[].request.path|select(.)' transcripts/golden/*.json | grep -c '^/api/v2' # 0
ls handlers/*.json | wc -l; ls handlers/events | wc -l                                 # 44, 12
ls tests/validator_corpus/archives | wc -l                                             # 207
jq '.cases|length' tests/validator_corpus/cases.json                                   # 221
jq '[.verdicts[]|select(.verdict.ok)]|length' tests/validator_corpus/verdicts.json     # 40
for f in tests/contract/api/*.json; do jq '.cases|length' $f; done | paste -sd+ | bc    # 210
for f in tests/contract/api-v2/*.json; do jq '.cases|length' $f; done | paste -sd+ | bc # 248
```

The Rust crates: the `prod()` function of [mojo-mopm.md](mojo-mopm.md)'s appendix, run on `service/lambda/aws`,
`core`, `ports`, `validate` and `testing`, gives 2,187, 1,804, 889, 2,160 and 4,874: 11,914.

The komira facts are from `src/<package>/README.md` and the files named in each row, at komira's main branch on the
day this page was written.
