# mopm_registry_core

The pure layer of the Mojo registry functions (`docs/design/mojo-mopm.md`, section 2.3): the rules of the Rust crate
`service/lambda/core` (`mopm_core`) that a function reaches, with the same answers. It reads no clock (a caller passes
`now`) and opens no socket. SHA-256, the constant-time compare, base32, base64url and the time text are komira's
`crypto`, `encoding` and `datetime`.

| Module | What it holds |
|---|---|
| `error.mojo` | `ErrorCode` (each code's text and HTTP status), `Detail`, `RegistryError` and its constructors |
| `catalogue.mojo` | the message and hint templates of the four tables, `render`, and the answer a route gives for an error |
| `token.mojo` | token secrets, their hash and display prefix, and the row fields of a web session |
| `csrf.mojo` | a web session's CSRF value and its constant-time check |
| `return_to.mojo` | where a web login may send the browser back to |
| `version.mojo` | the version grammar and order |

## Error codes and the answer for an error

A code has one text and one status everywhere. A route answers with the template of its table, filled from the
error's detail; a code its table lacks is `internal_error`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from mopm_registry_core import ErrorCode, publish_error_view, read_auth_error_view, version_exists

assert_equal(ErrorCode.CSRF_FAILED.as_str(), "csrf_failed")
assert_equal(ErrorCode.CSRF_FAILED.status(), 403)
assert_true(ErrorCode.parse("csrf_failed").value() == ErrorCode.CSRF_FAILED)

var view = publish_error_view(version_exists("http_client", "1.0.0", "abc"))
assert_equal(view.status, 409)
assert_equal(view.body.message, "'http_client' 1.0.0 already exists (sha256 abc); versions are immutable.")
assert_equal(view.body.hint, "Publish a new version.")

# The read and auth routes have no template for version_exists.
assert_equal(read_auth_error_view(version_exists("http_client", "1.0.0", "abc")).body.code, "internal_error")
```

## Tokens and the CSRF value

A secret is minted from 25 random bytes the caller supplies. It writes only its display prefix, so it can sit in a
logged value; `expose` is the one way to its text:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from mopm_registry_core import SECRET_BYTES, TokenSecret, csrf_matches, csrf_value, is_token

var secret = TokenSecret.mint(InlineArray[UInt8, SECRET_BYTES](fill=0))
assert_equal(secret.expose(), "mopm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
assert_true(is_token(secret.expose()))
assert_equal(secret.display_prefix(), "mopm_aaaaaa")
assert_equal(secret.hash(), "a013de81731c47cf7235a4f82ce1bc1a3efcdb02df98a6eec6fee980d3a349db")
var written = String()
secret.write_to(written)
assert_equal(written, "TokenSecret(mopm_aaaaaa...)")

assert_equal(csrf_value(secret), "xWcCkV1r9oST5Nrqj9DOsFbfC_KAZXaHtwzE9xsTu3A")
assert_true(csrf_matches(secret, "xWcCkV1r9oST5Nrqj9DOsFbfC_KAZXaHtwzE9xsTu3A"))
assert_true(not csrf_matches(secret, ""))
```

## Where a sign-in returns to, and versions

A page of the site is kept; anything else is `/tutorial`. A version is three plain numbers, ordered numerically:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from mopm_registry_core import compare_versions, is_valid_version, validate_return_to

assert_equal(validate_return_to("/packages/komira-ai/http_client/1.0.0"), "/packages/komira-ai/http_client/1.0.0")
assert_equal(validate_return_to("//evil.example/tutorial"), "/tutorial")
assert_equal(validate_return_to("/tutorial/"), "/tutorial")

assert_true(is_valid_version("10.20.30"))
assert_true(not is_valid_version("1.0.0-rc1"))
assert_equal(compare_versions("1.9.0", "1.10.0"), -1)
```

## Build files

`BUCK` builds the package with komira's `mojo_library` on `komira//src/crypto:crypto`, `komira//src/encoding:encoding`
and `komira//src/datetime:datetime` (and `komira//src/awslc:awslc`, so `deps` is the full closure); the tests also
take `komira//src/json:json` to read their fixtures. `buck2 build //service/mojo/mopm_registry_core:mopm_registry_core`
runs every test of `tests/` and the examples above, and makes the package only when they all pass. The tests read the
files the Rust crate's tests read, staged at their path in the repository by `test_data`: the specification's error
tables (`spec/api/openapi.yaml`, `openapi-v2.yaml`), the contract fixtures' rendered errors
(`tests/contract/api/errors.json`), the token vectors and the web session row
(`service/lambda/core/tests/fixtures/`), and the site's route vectors (`site/test/fixtures/routes.json`).
