# mopm as a registered app: sign-in through the login service, alarms and account events as notifications

Status: proposed. No code changes with this document. It says how mopm's registry hooks into an environment's
central services, as three of komira's open designs define them:

- the **login system**, `docs/design/login_system.md` in komira (komira-ai/komira#2310): sessions, device login,
  five-minute identity tokens that say only who the caller is, service tokens for apps, and live permission checks;
- the **app integration framework**, `docs/design/app_integration_framework.md` (komira-ai/komira#2313): the
  registration record, the registry's `/v1/apps` wire and the environment settings;
- the **notification service**, `docs/design/notification_service.md` (komira-ai/komira#2311): publish, dedupe
  keys, recipients, the inbox and mail. Its section "Producer mapping", under "mopm", already maps mopm's alarms to
  kinds.

None of those services is built yet. Every step below that needs one says so, and waits for it.

Facts about mopm are at `be71f1f` (main when this was written). The document answers four questions:

1. How mopm's registry becomes a registered app ([section 2](#2-the-registration-records)).
2. How sign-in for publishing moves from GitHub to the login service, without breaking any publisher, CI included
   ([section 3](#3-sign-in)).
3. Which mopm events become notification kinds ([section 4](#4-notifications)).
4. What stays as it is, and why ([section 5](#5-what-stays-as-it-is)).

The rollout ([section 6](#6-rollout)) keeps publishing working after every step, on every stage. Merges to `main`
deploy to beta, gamma and prod with no manual step, so each code step lands inert and a stage's own configuration
turns it on.

**Words used below.** An **environment** is one deployment of the central services (the login service, the
registry of apps, the notification service, the relay). An **app** is a service registered in it by a **record**;
**Register**, **Update** and **Retire** are the registry's three writes to a record, and a **pointer-only** record is
one without an `auth` member: a link in the launcher whose health the registry polls, which can get no tokens. The
**hub** is the environment's web app where a person signs in and finds every app. A **grant** is an administrator's
permission for one app to get service tokens for another. A **stage** is one of mopm's deployments (beta, gamma,
prod). A session is **fresh** for its first 15 minutes; minting an API token and registering an organization need a
fresh session.

## 1. What exists today

**Sign-in is GitHub only, through mopm.** The command line never talks to GitHub to sign in. It calls mopm's own
`POST /auth/device` and `POST /auth/device/poll`, and mopm runs GitHub's device flow behind them
(`service/api/src/auth/device-login.ts`). mopm asks GitHub for `read:user`, reads `GET /user` once (the numeric id,
the login and the two-factor flag), refuses an account without two-factor authentication, drops GitHub's token, and
mints its own session token (`mopm_` and 40 base32 characters, stored as its SHA-256). A device login's session lasts
30 days. The command line prints whatever `verification_uri` and `user_code` the start returns
(`src/cli/registry_cmd.zig`, `login`), ignores reply members it does not know, and decodes `status` into `pending`,
`approved`, `denied`, `expired` or an `unknown` fallback, which it reports as "the login expired"
(`src/core/registry_v2.zig`, `DevicePollResponseStatus`).

The site has a second GitHub flow for the browser: authorization code with PKCE, in the Rust functions
`service/lambda/fn_web_login` and `fn_web_session` (`docs/design/tutorial-sign-in.md`). Its 7-day cookie session
is accepted on three routes only (session, logout, the tutorial sandbox) and can publish nothing.

**The account key is GitHub's numeric user id.** `users`, `tokens.github_id`, `owners`, `namespaces`,
`namespace_members`, audit actors (`u:<id>`), rate-limit rows, the `groups_enabled` actors and the `acts_for` rows of
`PROD_CI_PUBLISHERS` all hold it. Namespaces are GitHub logins (`docs/design/namespaces.md`, settled), and an
organization namespace is registered once by proving, through a second GitHub device flow with `read:org`, that the
caller administers the GitHub organization (`service/api/src/auth/org-register.ts`).

**Publishing never asks the sign-in source.** Publish, stage, commit and yank take an API token (`kind: api`, 1 to 90
days, scoped to packages and to `publish`, `yank`, `stage`) or a CI token. Both are mopm tokens looked up by hash in
mopm's `tokens` table. A session cannot publish.

**CI publishing is GitHub Actions' identity token, verified by mopm.** `POST /auth/oidc/exchange` verifies the token
against `https://token.actions.githubusercontent.com` (RS256, the stage's audience, a one-time `jti`) and matches the
repository id, owner id, workflow, `job_workflow_ref`, ref, event and environment against a trusted-publisher row or
a configured CI publisher (`service/api/src/auth/oidc.ts`, `ci-publishers.ts`,
`service/docs/adr-ci-publisher-identity.md`). It mints a 10-minute CI token. No person signs in.

**mopm sends no mail and no notification.** There is no mail code, no SNS topic and no email address in any table
(`docs/what-mopm-stores.md`). Its eight CloudWatch alarms (`service/infra/stacks/lib/publish-stack.ts`) have no
alarm action: a person learns of them only by opening the console.

**Operator actions are by hand.** A takedown is a manual store edit followed by an index message
(`service/docs/runbook.md`); the group tools in `service/api/src/ops` and the `groups_enabled` item run with the
operator's cloud role. The registry has no operator route.

**Stage configuration is code.** `service/config/<stage>.json` is deployed into the stage's `stage_settings` item
(`service/infra/stacks/lib/stage-settings.ts`), which the Rust functions read when they start; a hand edit of the item
lasts only until the next deploy. The TypeScript API does not read the item today.

## 2. The registration records

One environment exists, and mopm runs three stages in it. Each stage is its own app: **`mopm-beta`**,
**`mopm-gamma`** and **`mopm`** (prod). Separate apps have separate app ids, so an identity token minted for beta has
beta's `aud` and is refused by prod. The notification service's mapping already treats one deployment of mopm as one
app.

The prod record once step 2 has run, in the framework's schema (`environment_id`, `organization_id`, `owner` and the
key are placeholders; `organization_id` must be the registry's own organization):

```json
{
  "name": "mopm",
  "environment_id": "<the environment>",
  "organization_id": "<the registry's organization>",
  "display_name": "mopm",
  "description": "The Mojo package manager's registry: packages, namespaces, publishing and the conda channel.",
  "url": "https://mopm.dev/",
  "owner": {"team": "<the organization that runs mopm>"},
  "auth": {"credential_keys": [{"kty": "EC", "crv": "P-256", "x": "<43 characters>", "y": "<43 characters>"}]},
  "notification_kinds": [
    {"name": "dead_letters", "default_severity": "error", "description": "A queue message failed three times and waits in a dead-letter queue."},
    {"name": "group_invariant", "default_severity": "critical", "description": "A committed group has a member a reader cannot account for."},
    {"name": "group_pending_rows", "default_severity": "warning", "description": "A package holds 100 or more pending version rows."},
    {"name": "group_stalled", "default_severity": "warning", "description": "A group shows no sign of life, or the sweeper gave up resending it."},
    {"name": "native_mirror_failed", "default_severity": "error", "description": "The native mirror failed in its period."}
  ],
  "health_url": "https://api.mopm.dev/api/v1/health",
  "settings": []
}
```

- **`url` and `health_url`.** The site, and the API's health route, which answers 200 without a token today (the
  e2e smoke test reads it after every deploy). The registry polls it every 60 seconds and publishes `health` itself
  after three failures in a row; mopm adds nothing for that.
- **`auth.credential_keys`.** One P-256 public key per stage. The private key is a secret in the stage's secret
  store, `mopm/<stage>/app-credential-key`, readable only by the function that signs mopm's app credential
  ([section 4.1](#41-alarms)). Up to four keys let a stage publish its next key before it switches.
- **`notification_kinds`.** The five alarm kinds of [section 4.1](#41-alarms). The account kinds of
  [section 4.2](#42-account-events) are added by an Update when their step lands.
- **`settings: []`.** The framework's settings, and its rules for them, belong to an app that links its library and
  takes command-line flags. mopm runs as functions with no command line, and its values are its stage configuration
  (below). Declaring them a second time in the record would make two sources that can disagree. The record declares
  them when mopm's service runs as a process with flags.

**The environment settings, as stage configuration.** `service/config/<stage>.json` gains an optional `central` block,
deployed into the `stage_settings` item as flat attributes (the item's writer stores strings, booleans and numbers):
`central_issuer_url`, `central_notifications_url`, `central_app_id` (the stage app's id), `central_organization_id`,
`central_notifications_app_id` (the `notifications` app's id, the audience of mopm's service tokens) and
`central_sign_in` (`off` or `on`). The private key's secret name follows the stage, as every mopm secret does. mopm
uses no relay and calls no registry route, so it takes neither `relay_url` nor `registry_url`. The TypeScript API
gains a read of the item at start, as the Rust functions do. **A stage without `central` is not hooked in**: every
function behaves as it does today. Turning a step on or off on a stage is a pull request that edits that stage's
file, deployed by the usual promotion.

## 3. Sign-in

### 3.1 The end state

- **A person signs in with the login service**, by its device login, from the command line. The person approves
  the code where the login service's `verification_uri` points: the hub's device approval page.
- **A mopm account is a pair: a login-service person and a GitHub account.** The person is `(iss, sub)` of an
  identity token. The GitHub account is still needed, because namespaces are GitHub logins and an organization
  namespace is proved by GitHub admin rights; the login service has no GitHub sign-in. The pair is made once, by the
  **link** ([section 3.3](#33-the-link)), and from then on signing in never asks GitHub.
- **mopm keeps its own account key**, GitHub's numeric id. The link maps `(iss, sub)` to it. No table, token,
  actor, rate limit, `acts_for` row or audit entry is re-keyed, and nothing that publishes changes.
- **mopm keeps minting its own tokens.** A sign-in through the login service ends as a GitHub one does: a fresh
  `mopm_` session, from which the person mints API tokens. The command line stores a long-lived bearer, which a
  five-minute identity token is not, and the login service's API keys carry no package scopes.

### 3.2 The device flow

The command line still calls only `POST /auth/device` and `POST /auth/device/poll` on mopm, and the replies keep
their shapes. The start body gains one optional member, **`sign_in`**: a list of the flows the client can show. A new
release sends `["login_service"]`, which says it can sign in through the login service and show the second code of
the link. Today's registry ignores members it does not know, so a new client against an older registry gets GitHub.

**Which flow a start runs.** The login service's flow runs when the stage's `central_sign_in` is `on` and the body's
`sign_in` holds `login_service`. Every other start runs GitHub's flow, as today. A released client never sends
`sign_in`, so it keeps GitHub sign-in until a later decision retires it ([step 6](#6-rollout)). The start function
writes one log line per start naming the flow it ran, which is what step 6 measures.

**Start, the login service's flow.** mopm calls the login service's `POST /device/authorize` with `device_label`
`mopm` (no client text), stores the row as it stores GitHub's today (its own device code hashed, the upstream device
code beside it, the 5-second floor on the interval), and returns `{device_code, user_code, verification_uri,
expires_in, interval}` with the login service's `expires_in` (300 seconds in its design). The command line prints them
as it prints GitHub's.

**Poll.** mopm polls the login service's `POST /device/token` (`grant_type` the device-code grant) no faster than its
interval, and maps its answers:

| login service | mopm's poll answers |
|---|---|
| `authorization_pending` | `pending` |
| `slow_down` | `pending`, the interval raised by 5 |
| `access_denied` | `denied`, reason `login_denied` |
| `expired_token` | `expired` |
| `invalid_request`, any other error, no reply in 10 seconds | 503 `unavailable`, and the row stays: the next poll asks again |
| approved | the steps below |

On approval:

1. mopm calls `POST /v1/identity/token` with the access session it got as the bearer, `appName` the stage's app
   name and `orgId` its organization, and verifies the reply with the framework's `token_verifier` rules: ES256,
   `typ` `JWT`, a non-empty `kid` that the key set holds, `iss` equal to `central_issuer_url`, `aud` equal to
   `central_app_id`, `sub_kind` `user`, refused at `exp <= now` with no leeway, `exp - iat` at most 300 seconds, keys
   from `{central_issuer_url}/.well-known/identity-jwks.json`, and a key set that cannot be read fails closed.
2. It ends the access session with the login service's logout and keeps neither the session nor the refresh token,
   as it drops GitHub's token today ([open question 4](#8-open-questions)).
3. The login service redeems an approval once. If step 1 fails after it (the service answers 503, refuses, or the
   token does not verify), the row ends and the poll answers `denied` with reason `login_unavailable`; the person runs
   `mopm login` again.
4. mopm looks the person up in the link table.
   - **Linked**: it mints the session for the linked account, makes the user namespace if it is missing, and answers
     `approved` exactly as today (`token`, `token_kind`, `expires_at`, `fresh_until`, `handle`, `namespace`).
     `handle` is the GitHub login stored at the last link or GitHub sign-in.
   - **Not linked**: mopm keeps the verified `(iss, sub)` on the row, starts GitHub's device flow (`read:user`) on the
     same row, and answers `pending` with a new optional member `link`, `{verification_uri, user_code, expires_in}`.
     The row's deadline becomes now plus GitHub's `expires_in`, at most 600 seconds (the device row store gains an
     update for it). The new release prints "Now link your GitHub account: open ... and enter ..." and sets its own
     deadline from `link.expires_in`. Later polls poll GitHub with today's mapping. When GitHub approves, mopm applies
     today's rule (two-factor required, fail closed), writes the link ([section 3.3](#33-the-link)), upserts the user
     and its namespace as a GitHub sign-in does, and answers `approved`.

The `reason` member is already on `denied` (`github_denied`, `two_factor_required`) and missing from `spec/api`;
this design documents it there and adds `login_denied`, `login_unavailable`, `github_linked_elsewhere` and, at step 6,
`update_required`. A client that does not know a reason prints "the login was denied", as every release does.
`status` keeps its four values: a released client would report a fifth as an expired login.

**The session's lifetime.** A session minted through the login service lives 14 days, the login service's own
session lifetime, instead of 30. Revoking a person's sessions at the login service does not reach a mopm session
already minted; the 14 days bound it. A session minted through GitHub keeps 30 days.

### 3.3 The link

A new table `login_links`, keyed by `<iss>#<sub>`, holds `github_id` and `linked_at`. The `users` row of that
`github_id` gains `login` (`<iss>#<sub>`). Both are written in one transaction with two conditions: no live row for
the person, and no live `login` on the user. So a person links one GitHub account, and a GitHub account one person.

| situation at the link | answer |
|---|---|
| the person and the GitHub account are already linked to each other | `approved`; nothing is written |
| the GitHub account is linked to another person | `denied`, reason `github_linked_elsewhere`; nothing is written |
| GitHub says the account has no two-factor authentication | `denied`, reason `two_factor_required`, as today |
| two links of one person or of one account at once | the transaction lets one through; the other gets one of the rows above on its next poll |

A person cannot remove a link: an unlink would let one GitHub account be held by two people in turn. An operator
who has to move one (a person lost their login-service account) runs a new command in `service/api/src/ops` that
writes `removed_at` and `removed_by` on both, by the same rule as a removed namespace member (the tables refuse
`DeleteItem`). A row or attribute with `removed_at` counts as absent for the two conditions and stays as the record
of the old link; the person then links again.

**Two-factor authentication.** Today every sign-in reads GitHub's two-factor flag. After the link, a sign-in through
the login service does not ask GitHub. The login service offers a second factor per organization, when a person
enters it, and a person who publishes to mopm is not a member of mopm's organization. So the flag is read at the link
only, which is weaker. Beta and gamma are the maintainers' test stages (`disposable` in their configuration), and they
may turn sign-in on to test it. Prod waits for [open question 2](#8-open-questions).

### 3.4 What the login service must allow

**Every person may open mopm.** The framework recommends that only members of an app's organization get an identity
token for it. mopm's publishers are the public, each with their own personal organization from sign-up. The login
service has to treat the mopm apps as open to every person of the environment. That is
[open question 1](#8-open-questions); until it is decided, no stage turns sign-in on.

The rest is the login system as designed: its device login routes and approval page, and its identity tokens and key
set.

## 4. Notifications

### 4.1 Alarms

mopm sends no mail today, so no mail becomes a kind. The eight alarms become five kinds, as the notification
service's mapping gives them:

| alarm (`mopm-<stage>-...`) | kind | severity | fires | clears |
|---|---|---|---|---|
| `native-mirror-failed` | `native_mirror_failed` | error | the native mirror failed at least once in its 6-hour period | a period with no errors |
| `validate-dlq-depth`, `index-dlq-depth`, `group-dlq-depth` | `dead_letters` | error | a message failed 3 times and sits in the dead-letter queue | the queue is redriven or emptied |
| `group-invariant` | `group_invariant` | critical | a committed group has a member a reader cannot account for | a period with no such reading |
| `group-pending-rows` | `group_pending_rows` | warning | a package holds 100 or more pending version rows | the maximum drops below 100 |
| `group-oldest-active` | `group_stalled` | warning | a validating or committed group shows no sign of life for 30 minutes | the age drops below 30 minutes |
| `group-stalled` | `group_stalled` | error | the sweeper gave up resending a group; a person decides | the group is ended or left |

**The key** is `<kind>:<alarm name>:<episode>`, the episode being the time of the alarm's `ALARM` transition in
microseconds, so each alarm is its own condition and a condition that comes back is a new notification. The longest
key is under 100 bytes. **Recipients** are not named: the record's owner and the kind's subscribers get them. **Title
and body** are the alarm's fixed description; no package name, version or other text a publisher chose (the
notification service's rule N6). `sourceRef` is the alarm's name; there is no `link`.

**How they get there.** Each alarm gains an action to one SNS topic per stage, `mopm-<stage>-alarms`, for both
`ALARM` and `OK`. A new function, the **notifier**, takes the topic's messages:

- on `ALARM` it writes the episode to the stage's `config` table (`alarm_episode#<alarm>`, conditional on no live
  row, so a repeated `ALARM` message keeps the first episode) and publishes;
- on `OK` it reads the episode, publishes `resolve: true` with the same key, and marks the row ended. An `OK` with no
  live episode publishes nothing.

To publish, the notifier gets a service token for `notifications`, as the login system gives it: it signs its app
credential (an ES256 token whose `sub` and `aud` are `central_app_id`) with the key in `mopm/<stage>/app-credential-key`,
sends it in `x-komira-app-credential` to `POST {central_issuer_url}/v1/identity/service-token` with
`callerDeploymentId` `central_app_id` and `audience` `central_notifications_app_id`, reuses the token while
`now + 60 < exp`, and posts to `{central_notifications_url}/v1/notifications`. It is written in Rust, beside the web
functions, and shipped in the same function zips; the framework's Mojo library cannot run in a function today.

**Failure.** The alarm itself is unchanged in CloudWatch whatever happens, so nothing is worse than today.

| what fails | the notifier |
|---|---|
| a 5xx, a connection failure or no reply in 10 seconds, from either call | fails the message; SNS delivers it again, and after its retries it lands in the notifier's dead-letter queue |
| a 401 from the publish | drops the cached token, gets a new one, sends once more; a second 401 is handled as the next row |
| any other 4xx from either call (a missing grant is the service-token route's uniform 404; a kind the record lacks is 422) | logs the code and sends the message to the dead-letter queue at once |

The dead-letter queue has a CloudWatch alarm with no action, since an outage of the notification path cannot be
reported through itself. A repeat is harmless, because one dedupe key makes one notification.

### 4.2 Account events

Three events of the registry concern a person who may not know of them. They become kinds once people have linked,
because a notification names a person as `(iss, sub)`, and mopm knows that only for a linked account.

| event | kind | severity | recipients | key |
|---|---|---|---|---|
| an owner adds a member to an organization namespace | `namespace_member_added` | info | the added person, and the namespace's other owners, less the one who added | `namespace_member_added:<namespace>:<member id>:<added_at>` |
| an owner removes a member | `namespace_member_removed` | info | the removed person, and the namespace's other owners, less the one who removed | `namespace_member_removed:<namespace>:<member id>:<removed_at>` |
| an API token is minted | `api_token_created` | info | the account's person | `api_token_created:<token id>` |

- **Fixed text.** The title and body are fixed sentences ("A member was added to a namespace you own", "An API token
  was created for your account"). The namespace and token id go in `sourceRef`, and `link` is the namespace's page
  or the account's tokens, which the person reads with their own sign-in (rule N6). No part of a token is sent.
- **Keys.** A namespace is at most 39 characters and a member id at most 20 digits, so a key stays well under the
  200-byte limit.
- **Recipients** are resolved by the notifier when it publishes, from the link table. A recipient without a link is
  skipped; an event with no linked recipient is not published.
- **The event never waits on the notification.** The route that makes the event (`PUT` or `DELETE` of a member,
  `POST /me/tokens`) sends one message to a new SQS queue, `mopm-<stage>-notify`, after its own write has committed,
  and the notifier publishes it with the failure rules of [section 4.1](#41-alarms). A failed send is one log line
  naming the event and the error; the event's reply is unchanged.

Left out, each for a reason: a takedown (no command makes one today; it becomes a kind, with the takedown's time in
its key, when one exists); a publish or a yank (the publisher did it); a sign-in (the login service owns sign-in); a
rate limit hit (the client already gets the `429`); a token near expiry (it needs a schedule mopm does not run).

## 5. What stays as it is

| part | stays | why |
|---|---|---|
| CI publishing (`/auth/oidc/exchange`, trusted publishers, `CI_PUBLISHERS`, `acts_for`) | as is | It is a workload's identity, not a person's sign-in. The login service has no exchange for another issuer's tokens, and its service tokens belong to registered apps, which a package's GitHub workflow is not. The alternative, an API key stored in CI, is the stored secret trusted publishing exists to avoid. Because the account key stays GitHub's id, the `acts_for` rows and the namespace's `github_id` check keep their meaning. |
| API tokens (`mopm_`, `kind: api`) and the CI token | as is | They carry package scopes and `publish`, `yank`, `stage`, which are mopm's own data. The login service's API keys (`ak_`) are refused as today (`token_unknown`): their authority is organization membership, which says nothing about a package. |
| Package and namespace permissions (owners, members, roles) | as is, checked by mopm | They are rows of mopm's own resources. The login service's live check decides over its organizations, and mopm's namespaces are not organizations there. |
| Organization namespace registration (`read:org` once) | as is | It proves GitHub admin rights, which only GitHub can. It needs a fresh session, which a sign-in through the login service gives. |
| The site's sign-in (GitHub, authorization code with PKCE) and the tutorial gate | as is | The login system has no browser redirect flow (its design leaves one out for now), and its device login suits a command line, not a page. The site moves when the login service has a flow for web apps ([open question 3](#8-open-questions)). The e2e sign-in checks (`tests/drivers/signin_e2e.zig`) stay as they are. |
| Operator actions (takedown, group tools, `groups_enabled`) | as is | They run with the operator's cloud role and have no HTTP route to check. |
| GitHub sign-in for a client that does not send `sign_in` | as is, until step 6 | A released client must keep signing in. |
| Health | the registry polls `/api/v1/health` | mopm pushes nothing. |
| What mopm stores about a person | no email, no address, no upstream token | A notification names `(iss, sub)` only ([open question 5](#8-open-questions)). `docs/what-mopm-stores.md` gains the link table in step 3, the pull request that adds it. |

## 6. Rollout

Steps 2 to 5 are pull requests that land on `main` and reach every stage inert. A stage turns one on by a pull
request to its `service/config/<stage>.json`: beta first, then gamma after a day with no fault, then prod. Turning it
off is the reverse change. Step 1 is an administrator's action in the registry, and step 6 is a deliberate change of
behaviour for released clients, taken only by the owners' decision. No step touches the publish routes or the tokens
they take, so publishing never depends on one.

| step | change | who | needs first | effect once on | publishing |
|---|---|---|---|---|---|
| 1 | register `mopm-beta`, `mopm-gamma`, `mopm` as pointer-only records | an administrator | the registry | the hub lists mopm and the registry polls its health | untouched: nothing in mopm changes |
| 2 | the `central` block; a credential key per stage; the SNS topics, the alarm actions, the notifier and its dead-letter queue | a pull request; then per stage the grant to `notifications`, and after it the Update that adds `auth` and the alarm kinds | the notification service accepting service tokens ([open question 5](#8-open-questions)) | alarms arrive as notifications; on a stage without `central` the notifier takes each message and publishes nothing | untouched: the notifier is off the publish path |
| 3 | the link table and its operator command; the identity-token verifier; the login service's device flow behind `central_sign_in` and `sign_in`; the new reasons in `spec/api`; the link table in `docs/what-mopm-stores.md`; the fake registry's stand-in for the login service | a pull request | the login service's device login, identity tokens and approval page; the record's `auth` (step 2's Update); open questions 1 and 4 | nothing until a stage sets `central_sign_in` to `on` | untouched: sessions, API tokens and CI tokens are as today |
| 4 | a command-line release that sends `sign_in` and prints the link step; the sign-in pages of the docs (`docs/getting-started.md`, `docs/configuration.md`) | a pull request, released as usual | step 3 on `main` | the new release signs in through the login service where the stage allows it | untouched: released clients keep GitHub sign-in |
| 5 | the account kinds: the `notify` queue, the three sends, the Update that adds the kinds | a pull request, then an Update | step 2 on, and linked people on the stage | linked people hear of member changes and new tokens | untouched: each send follows the event's commit and never changes its reply |
| 6 | retire GitHub as a sign-in for clients that do not send `sign_in` | the owners' decision, then a pull request | the weekly count of GitHub sign-ins by released clients, from the start's log line | a released client's `mopm login` is `denied`, reason `update_required`; its stored session and API tokens keep working until they expire | untouched |

**On prod, step 3 also waits for open question 2.**

**Rolling back.** Steps 2 to 5 are turned off on a stage by removing their configuration. A link written while sign-in
was on stays; nothing reads it while sign-in is off, and it is used again when sign-in is back on. Step 1 cannot be
undone by Retire, because a retired name is never registered again; an Update that removes `auth` and empties the
kinds returns a record to pointer-only. Retire is kept for removing a stage for good.

## 7. Compatibility and tests

**Formats.** Every change is additive: an optional `sign_in` in the device start body, an optional `link` on a
`pending` poll, new `reason` values on `denied`, a new table, a new optional `login` attribute on `users`, a new
optional `central` block in the stage configuration and new attributes in the `stage_settings` item. No route,
field or status is removed or changes meaning, and `status` keeps its four values.

**The cross-version test.** Three baselines exist in `tests/compat`: `v0.0.104` (the group publisher, the release's
`registry_cmd.zig` with its `login`, and the fake registry of that release), `v0.0.108` (the readers before
namespaces) and `pre_builds` (the readers before multi-build). None drives a sign-in. Step 3 adds, to the `v0.0.104`
driver, tests that drive the vendored `login` (or, if that file needs code the snapshot lacks, a new `tests/compat/v0.0.<n>/`
baseline of the newest release, with its README and `SHA256SUMS`):

- the previous release signs in through GitHub against a registry whose stage has `central_sign_in` on, and gets the
  `approved` reply it decodes today;
- the previous release, given a `denied` with a reason it does not know, prints "the login was denied" and exits 1;
- the current release against the previous fake registry sends `sign_in`, gets GitHub's flow, and signs in.

**Behaviour tests the steps bring** (each named in its pull request):

- step 2: an `ALARM` publishes once, with the episode in the key; a repeated `ALARM` message keeps the first episode;
  an `OK` resolves the same key; an `OK` with no episode publishes nothing; a 503 fails the message and the alarm is
  not touched; a 422 goes to the dead-letter queue at once; a 401 gets a new token and is sent once more; a token is
  reused until 60 seconds before `exp`; the title and body are the fixed text; a stage without `central` publishes
  nothing.
- step 3: each row of the poll mapping; a linked person gets today's `approved` shape; an unlinked person gets `link`
  and then `approved`; each row of the link table, two concurrent links among them; a removed link counts as absent;
  an identity token with the wrong `aud`, `iss`, `typ` or `sub_kind`, an empty or unknown `kid`, a lifetime over 300
  seconds, or checked at exactly `exp` is refused; an unreadable key set fails closed; a failure after redemption
  answers `login_unavailable`; the access session is ended and not stored; a start without `sign_in`, or on a stage
  with `central_sign_in` off, runs GitHub's flow; the session lives 14 days.
- step 5: each event sends one message after its commit; a failed send leaves the event's reply unchanged; an
  unlinked recipient is skipped; the person who acted is not a recipient; the title and body are the fixed text.

## 8. Open questions

Each is a change to one of komira's designs that mopm needs. The step that waits for it says so.

1. **Who may open mopm.** The framework recommends that only members of an app's organization get an identity token
   for it, and mopm's publishers are the public. Recommended: the login service lets a record be open to every person
   of its environment, and the mopm apps are. Step 3 waits for it.
2. **A second factor for publishers.** Today GitHub's two-factor flag is read at every sign-in; after the link it is
   read at the link only. Recommended: the login service can require a second factor of the people who open a given
   app, and the mopm apps require it. Prod's step 3 waits for it.
3. **The site's sign-in.** It stays GitHub until the login service has a flow for web apps. Recommended: settle that
   flow in the login system's design before the site moves.
4. **Device login's sessions.** The login system's design marks its device-login rules (an access session of one hour,
   a refresh-token family of 14 days) as to be confirmed, and names no way to end a refresh family. mopm uses the
   access session once and ends it; it never uses the refresh token. Recommended: the login service ends the family
   when its access session is logged out, or offers a device login with no refresh token. Step 3 waits for the rules
   to be settled; until a family can be ended, an unused refresh token living out its 14 days is the accepted residue.
5. **The notification service on the login system.** Its design still finds a producer by an earlier client and role
   claim, while the framework finds it by the service token's `sub`; it lets "a person with a role on the app"
   acknowledge and resolve, and the login system has no roles in tokens; and it does not say how it learns a person's
   mail address. Recommended: it accepts service tokens as the framework says, the members of the record's `owner`
   team acknowledge and resolve, and it reads mail addresses from the login service's directory. Step 2 waits for the
   first; steps 2 and 5 are useful without mail.

## 9. Decisions

Each is a choice this document makes where nothing else decides it.

- **mopm keeps GitHub's id as its account key and adds a link**, instead of re-keying its tables to the login
  service's ids: every table, actor, rate limit and CI row stays valid, and no migration runs on live data.
- **A mopm account needs both a login-service person and a GitHub account**, because namespaces are GitHub logins and
  the login service cannot prove one.
- **mopm keeps minting its own sessions and tokens**: the command line stores a long-lived bearer, and package scopes
  are mopm's.
- **The flow is chosen by the client's `sign_in` and the stage's configuration**, not by the release named in
  `client`: a capability the client states is exact, a version parsed from free text is not, and a released client
  never changes behaviour.
- **The poll's `status` keeps its four values**, and every new outcome is a `reason`, because released clients report
  an unknown status as an expired login.
- **One app per stage**, so a token for one stage is refused by another.
- **CI publishing stays with mopm**, for the reasons in [section 5](#5-what-stays-as-it-is).
- **Alarms reach the notifier through SNS and account events through SQS**, so the notification path is never on a
  request's path and a down notification service delays notices without failing anything.
- **The notifier is Rust**, shipped in the existing function zips, because the framework's Mojo library cannot run in
  a function today.
- **The record declares no settings**, and the environment's values are stage configuration, because mopm's values
  already live there.
- **A link is moved only by an operator**, so a GitHub account is never held by two people in turn.
- **A session minted through the login service lasts 14 days**, the login service's own session lifetime.
- **Account notices carry fixed text and no part of a token**, so no text a publisher chose and no secret reaches the
  notification store, a push or a mail.
