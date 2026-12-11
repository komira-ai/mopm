# mopm_web

The body of the website's error answer in Mojo, as the Rust crate `service/lambda/web` (`mopm_web`) writes it, written
with komira's `json` package. It is step L0 of `docs/design/mojo-mopm.md` (section 4), a port of the website's
functions to Mojo that is stopped: the functions stay in Rust. Whether this package stays is a separate decision.

## The error body

Every refusal of the website's routes answers `{"error": {"code", "message", "hint"}}`. `error_body` writes that body,
byte for byte as `service/lambda/web/src/envelope.rs` does: compact, the members in that order, and each text escaped as
serde_json escapes it.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from mopm_web import error_body

var body = error_body(
    "csrf_failed",
    "The request did not come from a page of the website.",
    "Reload the page and try again.",
)
assert_equal(
    body,
    '{"error":{"code":"csrf_failed","message":"The request did not come from a page of the website.","hint":"Reload the page and try again."}}',
)
```

A quote, a backslash and a control character in a text are escaped; other text, UTF-8 included, is written as it is:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from mopm_web import error_body

assert_equal(
    error_body("invalid_request", 'a "quoted" \\ value\n', "é"),
    '{"error":{"code":"invalid_request","message":"a \\"quoted\\" \\\\ value\\n","hint":"é"}}',
)
```

## Build files

`BUCK` builds the package with komira's `mojo_library`; komira is the git external cell `komira` (`.buckconfig`), and
the Mojo toolchain is declared in `toolchains/BUCK`. `buck2 build //service/mojo/mopm_web:mopm_web` runs every test of
`tests/` and the examples above, and makes the package only when they all pass. `tests/test_envelope_contract.mojo`
reads the website's contract examples, `tests/contract/api-v2/web-auth.json` and `tutorial-sandbox.json`, staged at
their path by `test_data`.
