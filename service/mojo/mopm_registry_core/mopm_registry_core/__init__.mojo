"""`mopm_registry_core`: the registry's rules that need no storage, no network
and no clock, for the Mojo registry functions (docs/design/mojo-mopm.md,
section 2.3, the pure layer; step L2 of section 6.2).

The port of the parts of the Rust crate service/lambda/core (`mopm_core`)
that a function reaches, with the same answers:

Modules:
  - error.mojo     : `ErrorCode` (every code, its text and HTTP status),
                     `Detail`, `RegistryError` and its constructors.
  - catalogue.mojo : the message and hint templates in the four tables
                     (`read_catalogue`, `auth_catalogue`,
                     `publish_catalogue`, `web_catalogue`), `render`, and the
                     answer a route gives for an error (`ErrorView`).
  - token.mojo     : token secrets (`TokenSecret`, `is_token`,
                     `hash_token`), and the row fields of a web session
                     (`web_session_fields`).
  - csrf.mojo      : a web session's CSRF value and its constant-time check.
  - return_to.mojo : where a web login may send the browser back to.
  - version.mojo   : the version grammar and order.

It reads no clock (a caller passes `now`) and opens no socket. SHA-256, the
constant-time compare, base32, base64url and the time text are komira's
`crypto`, `encoding` and `datetime`. The public API takes and returns owned
values (`String`, `List`, `Optional`, the structs here) or a borrowed
`InlineArray` of random bytes; no pointers.
"""

from .error import (
    Detail,
    ErrorCode,
    RegistryError,
    already_owner,
    invalid_request,
    invalid_version,
    name_taken,
    oidc_invalid,
    owner_not_found,
    upload_invalid,
    version_exists,
    version_not_found,
)
from .catalogue import (
    CatalogueEntry,
    ErrorBody,
    ErrorView,
    Template,
    auth_catalogue,
    internal_error_view,
    publish_catalogue,
    publish_error_view,
    publish_template,
    read_auth_error_view,
    read_auth_template,
    read_catalogue,
    render,
    web_catalogue,
)
from .token import (
    DISPLAY_PREFIX_LEN,
    SECRET_BYTES,
    TOKEN_PREFIX,
    WEB_SESSION_NAME,
    TokenSecret,
    WebSessionFields,
    hash_token,
    is_token,
    web_session_fields,
)
from .csrf import csrf_matches, csrf_value
from .return_to import RETURN_TO_FALLBACK, RETURN_TO_MAX, validate_return_to
from .version import (
    MAX_VERSION_LENGTH,
    ParsedVersion,
    canonical_version,
    compare_versions,
    is_valid_version,
    parse_version,
    versions_equivalent,
)
