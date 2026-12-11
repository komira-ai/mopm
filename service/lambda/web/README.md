# mopm_web

What the website's functions and the notifier share (`notifier`, `web-login`, `web-session`, `tutorial-sandbox`;
`docs/design/tutorial-sign-in.md`, sections 2, 2.1 and 5). It is a library: it routes nothing and deploys
nothing. Each function's binary wires these pieces to `lambda_runtime`.

| module | what | held by |
|---|---|---|
| `request`, `response` | `WebRequest {method, path, query, headers, cookies, body, request_id}` (header names without case; a header or query parameter sent twice has no single value) and `WebResponse {status, headers, set_cookies, body}`. Every response carries `x-mopm-request-id` and `Cache-Control: no-store` | unit tests |
| `apigw` | `from_apigw` / `to_apigw`: API Gateway's HTTP API event (payload 2.0). Cookies come from the event's `cookies` array and any `cookie` header; a base64 body is decoded | event round trips: a `GET` with two cookies and a query, a `POST` with a body, a base64 body |
| `cookie` | `__Host-mopm_session` (`Secure; HttpOnly; Path=/; SameSite=Lax; Max-Age=604800`), `__Host-mopm_login` (`...; Max-Age=600`) and their clearing forms (`Max-Age=0`); no `Domain`. Read by exact name; two of one name are refused | the exact `Set-Cookie` strings |
| `edge` | `EdgeCheck`: `x-mopm-edge` equal to the secret `mopm/<stage>/edge-origin`, read once at cold start, compared in constant time | unit tests |
| `csrf` | `CsrfCheck`: the exact site `Origin`, `Sec-Fetch-Site: same-origin`, `Content-Type: application/json` when there is a body, `X-Mopm-CSRF` equal to `mopm_core::csrf::csrf_value` | one test per check |
| `session` | `SessionAuth`: the order below | the memory auth store, recorded, and a fixed clock |
| `embedded` | `Json`: a JSON file a function embeds with `include_bytes!`, read in `const` items (`get`, `at`, `count`, `as_str`, `as_i64`), so its values are constants of the program and a file that is not what the program reads is a compile error. Objects, arrays, strings without escapes and whole numbers only. The functions' files (`fn_web_login`'s `login.json`, `github.json`, `outcome.json`; `fn_tutorial_sandbox`'s `log.json`; `fn_notifier`'s `alarm.json`, `account.json`) are read by the site's and the stacks' TypeScript tests instead of the Rust sources | each value type, in a `const` item and at run time; each refusal by its message |
| `envelope` | `session_required`, `csrf_failed`, `invalid_request` for `Authorization`, `tutorial_unavailable` with `Retry-After`; `error_response` renders `{"error": {"code", "message", "hint"}}` from `mopm_core`'s `WEB_CATALOGUE` | every error of `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json`, byte for byte |
| `settings` | the stage from `AWS_LAMBDA_FUNCTION_NAME` (`mopm-<stage>-<function>`, the one environment variable read); `StageSettings` from the `config` table's `stage_settings` item, through the `ConfigTable` port | unit tests, malformed names and items |

## The order of the checks

`SessionAuth::session` (a `GET`) and `SessionAuth::session_for_post` answer the first refusal of:

1. `x-mopm-edge` is the stage's value: `session_required` (401) otherwise.
2. No `Authorization` header: `invalid_request` (400) otherwise.
3. Exactly one `__Host-mopm_session`, in the token grammar: `session_required` otherwise.
4. A `POST` only: the CSRF checks, in the order above: `csrf_failed` (403).
5. The `tokens` row by the token's SHA-256: present, `kind: session`, not revoked, not expired (`expires_at` after
   now), and its account in `users`: `session_required` otherwise.
6. `last_used_at` is written when it is absent or a minute old (the TypeScript `Authenticator`'s rule).

Steps 1 to 4 read no store. A store that fails is `internal_error` (500).

**Why the edge refusal is `session_required`.** The design's tests for this crate say "a missing edge header [is]
401", and `session_required` is the website's one 401 code (`spec/api/openapi-v2.yaml`). It is also true: a request that
did not come through the site's distribution cannot carry the session, because the `__Host-` cookie is never sent to
`api.<site>`. The answer says nothing about the header. The same code is used on all five routes, start and callback
included.

## The `stage_settings` item

The API stack writes it at deploy (`stageSettingsItem`, `service/infra/stacks/lib/stage-settings.ts`); this is what it
writes, and `tests/fixtures/stage_settings_item.json` is the one item both the stack's test and the Rust reader's
(`fn_web_session`) are held to (`tests/fixtures/stage_settings_item_central.json` is the same item for a stage with a
`central` block, which the API's reader is held to as well):

```json
{ "key": "stage_settings",
  "redirect_uri": "https://mopm.dev/api/v2/auth/web/callback",
  "site_origin": "https://mopm.dev",
  "require_2fa": true,
  "e2b_template_id": "<template id>",
  "e2b_domain": "e2b.app",
  "sandbox_timeout_s": 1800,
  "central_issuer_url": "https://<login service>",
  "central_notifications_url": "https://<notification service>",
  "central_app_id": "<the stage's app id>",
  "central_organization_id": "<its organization's id>",
  "central_notifications_app_id": "<the notifications app's id>",
  "central_sign_in": "off" }
```

Every field is required but `e2b_template_id`, which the stack writes only once the stage's configuration names a
template (`StageSettings::e2b_template_id` is `None` until then), and the six `central_*` attributes, which the stack
writes all together only when the stage's configuration has a `central` block
(`docs/design/central-login-and-notifications.md`, section 2). Without them the stage is not hooked in
(`StageSettings::central` is `None`) and nothing a function does changes; some but not all of them, one that is not a
string, a URL that is not `https://` and a lower-case host (no port, user, query or fragment), an id that is empty or has
a space, or a `central_sign_in` other than `off` or `on` fails the cold start by name. `site_origin` is `https://` and a lower-case host with no
path, `redirect_uri` is a path under it, the E2B fields are not empty and the timeout is more than zero; anything else
fails the cold start by name. Other fields are ignored, so a newer stack's item still loads. `ConfigTable`
(`mopm_ports::config`, re-exported here) has the memory implementation (`BTreeMap<String, serde_json::Value>`) and the
DynamoDB one (`mopm_aws::dynamo::DynamoConfigTable`).
