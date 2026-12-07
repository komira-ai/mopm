# mopm stacks (beta, gamma, prod)

CDK stacks per stage: channel (S3 + CloudFront conda channel), data (DynamoDB), publish (FIFO queues, validator and index-writer Lambdas), api (HTTP API + Lambda), site.
Account ids come from the CDK environment at deploy time and are never committed. Tests build their dummy account at runtime.

## Runbook notes

- **Tearing down beta or gamma.** The channel bucket and the DynamoDB tables carry a delete-deny that exempts only
  named roles (`mopm-<stage>-takedown`, plus `mopm-<stage>-cleanup` on beta and gamma). No stack creates
  those roles, neither these nor the access stack (whose roles are `mopm-<stage>-deploy` and `mopm-<stage>-e2e`);
  none exists until it is created outside the stacks. A non-empty beta or gamma bucket can be destroyed only by a session
  assuming the cleanup or the takedown role. Without one, `cdk destroy` fails on the bucket policy.
- **DynamoDB resource policy is unproven.** The table resource policy is a raw property override that nothing
  validates against CloudFormation. The first beta deploy is the proof: if CloudFormation rejects the `Resource`
  or `Principal` form, the data stack fails there and the policy shape needs adjusting.
- **API host.** The API is served at `api.<site host>` (three hosts beyond the site and conda hosts, with their
  own certificates and DNS records) for the CLI and CI. The site's pages read it as `/api/*` on the site host,
  which the site distribution sends to the same API (Site, below).
- **Site.** The site stack serves the site build (`site/dist`; deploy.yml builds it before `cdk deploy`, and synth
  refuses to run without it). Hashed assets are uploaded first and never pruned, then the pages, pruned and invalidated
  (`/*`), so a rollback is a deploy of the earlier commit: its pages find their assets still in the bucket (which is
  also versioned). A CloudFront Function, generated from the site's route grammar and the build's file list, routes app,
  docs and tutorial paths, redirects non-normalised package names and answers anything that is no file of the build
  with the 404 page and status 404. The tutorial's pages (`site/dist/tutorial/`) are uploaded and routed only on a
  stage whose `service/config/<stage>.json` names `tutorial.e2bTemplateId` (`servesTutorial`); elsewhere they are left
  out of the upload, so the pages' prune removes any, and out of the router, and every page is uploaded without the
  header's Tutorial entry (`writeServedPages`; synth refuses a page without the entry, or with another link to the
  tutorial). `/api/*` on the site host goes to the stage's API with an `x-mopm-edge` origin header from
  the generated secret `mopm/<stage>/edge-origin`. What it serves and why: `site/README.md`, "How it is served".
- **Health endpoint.** `/api/v1/health` reports `stage`, `version` and `commit` (`-c commit=<git sha>`), so the e2e
  workflow can prove the deployed commit equals the one it was asked to test.
- **conda-forge name mirror.** A scheduled function (`publish/native-mirror-lambda`, every 6 hours) reads conda-forge's shard index
  for linux-64, linux-aarch64, osx-arm64 and noarch and writes the union of the package names, gzip, with the time of the run, to
  `native-mirror/conda-forge-names.gz` in the channel bucket. The validators (single and group) read that one object, once per
  container, to warn a publisher about a native dependency whose name conda-forge does not list; a missing, unreadable or
  more-than-a-day-old object is a warning too and never a refusal. Only the job writes the key and only the two validators read
  it; CloudFront cannot serve it. If the job fails the old object stays and the alarm `mopm-<stage>-native-mirror-failed` fires.
  The first deploy has no object, so publishes warn "could not be read" until the first run (invoke the function once, or wait up
  to 6 hours).
- **Rust functions.** `RustFunction` (`lib/rust-function.ts`) is one Rust Lambda: `provided.al2023` on x86_64, named
  `mopm-<stage>-<function>`, code from `<rustZipDir>/<function>.zip`, no environment variable, and a role of its own with only
  the grants it is given, GetItem of the config table's `stage_settings` item, and writing to its own log group. Given
  `rustZipDir`, the API stack writes the `stage_settings` item (`lib/stage-settings.ts`) and declares these functions:
  `web-login` (`<rustZipDir>/web-login.zip`), on GET `/api/v2/auth/web/start` and `/api/v2/auth/web/callback`, with the grants of
  `service/lambda/fn_web_login/tests/fixtures/role_grants.json` and GetSecretValue on the stage's OAuth app and edge-origin
  secrets; `web-session` (`<rustZipDir>/web-session.zip`), on GET `/api/v2/auth/web/session` and POST `/api/v2/auth/web/logout`,
  with GetItem and UpdateItem on `tokens`, GetItem on `users` and GetSecretValue on the stage's edge-origin secret; and
  `tutorial-sandbox` (`<rustZipDir>/tutorial-sandbox.zip`), on POST `/api/v2/tutorial/sandbox`, with GetItem and UpdateItem on
  `tokens`, GetItem on `users` (the grants of `service/lambda/fn_tutorial_sandbox/tests/fixtures/grants.json`, which its tests
  run under) and GetSecretValue on the edge-origin and E2B secrets; and `notifier` (`<rustZipDir>/notifier.zip`), which has no
  route: it takes the messages of the SNS topic `mopm-<stage>-alarms` (made by the publish stack, which every one of its alarms
  tells on `ALARM` and on `OK`; the subscription and the invoke permission are declared by hand, naming the topic by ARN). Its
  timeout is 60 seconds, its asynchronous invoke retries twice, and a failed one lands in its dead-letter queue
  `mopm-<stage>-notifier-dlq`, whose alarm `mopm-<stage>-notifier-dlq-depth` has no action. It also takes the standard queue
  `mopm-<stage>-notify` (SQS-managed encryption, TLS only, visibility timeout 6 minutes, retention 4 days), which the API handler
  sends account notices to (it finds the queue by its name; `sqs:GetQueueUrl` and `sqs:SendMessage` on that queue only, statement `QueueAccountNotices`): an
  event source mapping of batch size 1, declared by hand, and a redrive to the dead-letter queue after 3 receives. Its role adds
  GetItem, PutItem and UpdateItem on the `config` table for partition keys `alarm_episode#*` only, Query on `namespace_members` and
  GetItem on `users` (the grants of `service/lambda/fn_notifier/tests/fixtures/role_grants.json`), the receive, delete and
  visibility actions on the notify queue, the send to its dead-letter queue, and GetSecretValue on
  `mopm/<stage>/app-credential-key`, which is created empty like the E2B secret and read by that role alone. It is deployed on
  every stage whatever the `central` block says. The E2B secret `mopm/<stage>/e2b` is created with it
  (`CfnSecret`: no value, nothing generated), with a resource policy of one Deny of GetSecretValue to every principal but that
  function's role. `rustZipDir` is the CDK context `-c rustZipDir=<dir>` (`bin/stacks.ts`); without it no function is created, and a deploy
  removes the ones the stage has. The deploy workflow passes the directory of the one build per commit
  (`//service/infra/stacks:function_zips`: the zips and `sums`, one `sha256sum` line per zip). `bin/function-zips.ts`
  (logic in `lib/function-zips.ts`, run from this directory with `npx ts-node --prefer-ts-exts`) checks it:
  `check-zips --zip-dir <dir>` before the deploy (`sums` lists exactly the functions' zips and each hashes to its line), and
  `check-deployed --stage <stage> --zip-dir <dir> --account <id> --region <region>` after it (each `mopm-<stage>-<function>` has
  the `CodeSha256` of its zip, read with `aws lambda get-function-configuration` through the account's CDK lookup role, the one
  bootstrap role that reads and that the deploy role may assume; exit 1 names each difference). The data stack has the `web_logins` table the sign-in uses.
- **Quarantine.** The channel bucket is served through CloudFront with an origin access control; an explicit deny
  keeps `quarantine/*` unreachable through the distribution.
- **Auth routes.** The same Lambda also serves login (`/auth/device`, `/auth/device/poll`), API tokens (`/me/tokens`) and
  the CI exchange (`/auth/oidc/exchange`). Login needs the stage's GitHub OAuth app in the secret
  `mopm/<stage>/github-oauth` (`service/infra/access/BOOTSTRAP.md`, "GitHub OAuth app"); without it those routes answer
  503 `unavailable` and the read API is unaffected. The data stack gained the `device_logins` table and a by-account
  index on `tokens` (CloudFormation allows one index change per table per update, so a second index goes in a later
  deploy). Nothing in the Lambda deletes rows: the tables deny DeleteItem to its role, a finished device login is marked
  consumed, and DynamoDB TTL removes expired rows later (typically within two days), so expiry is decided in code.
  A login also makes the account's user namespace in the `namespaces` table (keyed by the namespace, with a
  `by_github_id` index; created together with its index, so it is one deploy): a PutItem conditional on the key being
  absent, so the role can create a namespace and never remove one or change its GitHub id (docs/design/namespaces.md).
  Registering an organization namespace and every member change are TransactWriteItems of PutItems: the namespace row
  (conditional on its member revision) and the member row in `namespace_members` (keyed by namespace and member id, with
  a `by_member` index). A removed member is a row written back as removed, since the tables deny DeleteItem. Nothing asks
  GitHub about an organization after the registration, so the role reads no GitHub App secret.
- **Login links.** The `login_links` table, keyed by a login-service person (`<iss>#<sub>`), holds the GitHub account the
  person is linked to; the account's `users` row holds the same link as `login`
  (docs/design/central-login-and-notifications.md, section 3.3). No function reads or writes it yet, so no role is granted
  it; the operator command `service/api/src/ops/remove-login-link` removes a link by writing both rows back as removed.
