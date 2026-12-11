# =============================================================================
# catalogue.mojo: the message and hint templates of the error codes, the four
# tables that hold them, and the answer a route gives for an error.
#
# The port of service/lambda/core/src/error.rs, its second half. The tables
# are the Rust's, entry for entry and in the same order:
#
#   - `read_catalogue()`: the read API's codes (TypeScript `CATALOGUE`);
#   - `auth_catalogue()`: the codes only the auth routes answer with
#     (`AUTH_CATALOGUE`; its `invalid_version` is the read one's);
#   - `publish_catalogue()`: every code the publish routes answer with
#     (`PUBLISH_CATALOGUE`); a code not in it is answered as `internal_error`;
#   - `web_catalogue()`: the website's routes of the v2 API (`/auth/web/*`,
#     `/tutorial/sandbox`), as `x-mopm-errors` of spec/api/openapi-v2.yaml
#     words them.
#
# The texts are the contract's (`x-mopm-errors` of spec/api/openapi.yaml and
# openapi-v2.yaml); the tests hold every entry to those tables and to the
# rendered errors of tests/contract/api/errors.json.
#
# `render` fills `{word}` placeholders (a word is one or more of
# `[A-Za-z0-9_]`) from a `Detail`, or with nothing when the detail lacks the
# name; any other `{` is text, and a substituted value is not scanned again.
# =============================================================================

from std.collections import Optional

from .error import Detail, ErrorCode, RegistryError


@fieldwise_init
struct Template(Copyable, Movable):
    """A message and a hint, with `{name}` placeholders."""

    var message: String
    var hint: String


@fieldwise_init
struct CatalogueEntry(Copyable, Movable):
    """One row of a table: a code and its template."""

    var code: ErrorCode
    var template: Template


def _entry(code: ErrorCode, message: String, hint: String) -> CatalogueEntry:
    return CatalogueEntry(code, Template(message.copy(), hint.copy()))


comptime _CHECK_THE_REQUEST = "Check the request against the API documentation; update mopm if it is old."
comptime _INVALID_NAME_HINT = "Names are lowercase letters, digits and underscores, 2 to 64 characters, starting with a letter."
comptime _INTERNAL_MESSAGE = "Something went wrong on our side."
comptime _INTERNAL_HINT = "Try again; report the request id if it persists."
comptime _NO_PACKAGE_MESSAGE = "There is no package '{name}'."
comptime _NO_PACKAGE_HINT = "Check the spelling, or claim the name."
comptime _NO_VERSION_MESSAGE = "'{name}' has no version '{version}'."
comptime _NO_VERSION_HINT = "List the versions with 'mopm info {name}'."
comptime _UNAVAILABLE_MESSAGE = "The registry is temporarily unavailable."
comptime _UNAVAILABLE_HINT = "Try again shortly."
comptime _TOKEN_MISSING_MESSAGE = "This request needs a token."
comptime _TOKEN_MISSING_HINT = "Run 'mopm login' or pass a token."
comptime _TOKEN_UNKNOWN_MESSAGE = "The token is not recognised."
comptime _TOKEN_UNKNOWN_HINT = "Create a new token with 'mopm token create', or run 'mopm login'."
comptime _TOKEN_EXPIRED_MESSAGE = "The token expired at {expires_at}."
comptime _TOKEN_REVOKED_MESSAGE = "The token was revoked."
comptime _NEW_TOKEN_HINT = "Create a new token."
comptime _SCOPE_MESSAGE = "The token does not have the '{scope}' scope for '{name}'."
comptime _SCOPE_HINT = "Create a token with that scope and that package."
comptime _NOT_OWNER_MESSAGE = "You are not an owner of '{name}'."
comptime _NOT_OWNER_HINT = "Ask an owner to invite you."


def _invalid_version_entry() -> CatalogueEntry:
    """`INVALID_VERSION`: the one template the read and auth tables share."""
    return _entry(
        ErrorCode.INVALID_VERSION,
        "'{version}' is not a valid version.",
        "A version is MAJOR.MINOR.PATCH: three numbers separated by dots, such as 1.2.3. Suffixes such as rc1 are not supported.",
    )


def read_catalogue() -> List[CatalogueEntry]:
    """The templates of the codes the read API answers with (`CATALOGUE`)."""
    var t = List[CatalogueEntry]()
    t.append(_entry(ErrorCode.INVALID_REQUEST, "The request is not valid: {detail}.", _CHECK_THE_REQUEST))
    t.append(_entry(ErrorCode.INVALID_NAME, "'{name}' is not a valid package name.", _INVALID_NAME_HINT))
    t.append(_invalid_version_entry())
    t.append(_entry(ErrorCode.PACKAGE_NOT_FOUND, _NO_PACKAGE_MESSAGE, _NO_PACKAGE_HINT))
    t.append(_entry(ErrorCode.VERSION_NOT_FOUND, _NO_VERSION_MESSAGE, _NO_VERSION_HINT))
    t.append(_entry(ErrorCode.INTERNAL_ERROR, _INTERNAL_MESSAGE, _INTERNAL_HINT))
    t.append(_entry(ErrorCode.UNAVAILABLE, _UNAVAILABLE_MESSAGE, _UNAVAILABLE_HINT))
    t.append(_entry(ErrorCode.ROUTE_NOT_FOUND, "There is no such operation.", _CHECK_THE_REQUEST))
    return t^


def auth_catalogue() -> List[CatalogueEntry]:
    """The templates of the codes only the auth routes answer with
    (`AUTH_CATALOGUE`; its `invalid_version` is the read one's)."""
    var t = List[CatalogueEntry]()
    t.append(_invalid_version_entry())
    t.append(_entry(ErrorCode.TOKEN_MISSING, _TOKEN_MISSING_MESSAGE, _TOKEN_MISSING_HINT))
    t.append(_entry(ErrorCode.TOKEN_UNKNOWN, _TOKEN_UNKNOWN_MESSAGE, _TOKEN_UNKNOWN_HINT))
    t.append(_entry(ErrorCode.TOKEN_EXPIRED, _TOKEN_EXPIRED_MESSAGE, _NEW_TOKEN_HINT))
    t.append(_entry(ErrorCode.TOKEN_REVOKED, _TOKEN_REVOKED_MESSAGE, _NEW_TOKEN_HINT))
    t.append(_entry(ErrorCode.STALE_SESSION, "This action needs a login from the last 15 minutes.", "Run 'mopm login' again."))
    t.append(
        _entry(
            ErrorCode.OIDC_TOKEN_INVALID,
            "The CI identity token was rejected: {detail}.",
            "Check the audience and that the job has permission to request an identity token.",
        )
    )
    t.append(_entry(ErrorCode.SCOPE_MISSING, _SCOPE_MESSAGE, _SCOPE_HINT))
    t.append(_entry(ErrorCode.NOT_OWNER, _NOT_OWNER_MESSAGE, _NOT_OWNER_HINT))
    t.append(
        _entry(
            ErrorCode.OIDC_NOT_TRUSTED,
            "No trusted publisher of '{name}' matches this CI identity.",
            "Register the repository, workflow and environment as a trusted publisher of the package.",
        )
    )
    t.append(_entry(ErrorCode.DEVICE_CODE_UNKNOWN, "The device code is not recognised.", "Start the login again."))
    t.append(_entry(ErrorCode.TOKEN_NOT_FOUND, "There is no such token.", "List yours with 'mopm token list'."))
    return t^


def publish_catalogue() -> List[CatalogueEntry]:
    """The templates of every code the publish routes can answer with
    (`PUBLISH_CATALOGUE`). A code not in this table is answered as
    `internal_error`, whatever raised it."""
    var t = List[CatalogueEntry]()
    t.append(_entry(ErrorCode.INVALID_REQUEST, "The request is not valid: {detail}.", _CHECK_THE_REQUEST))
    t.append(_entry(ErrorCode.INVALID_NAME, "'{name}' is not a valid package name.", _INVALID_NAME_HINT))
    t.append(_invalid_version_entry())
    t.append(
        _entry(
            ErrorCode.UPLOAD_INVALID,
            "The upload does not match what was declared: {detail}.",
            "Begin a new upload with the real file name, sha256 and size.",
        )
    )
    t.append(_entry(ErrorCode.TOKEN_MISSING, _TOKEN_MISSING_MESSAGE, _TOKEN_MISSING_HINT))
    t.append(_entry(ErrorCode.TOKEN_UNKNOWN, _TOKEN_UNKNOWN_MESSAGE, _TOKEN_UNKNOWN_HINT))
    t.append(_entry(ErrorCode.TOKEN_EXPIRED, _TOKEN_EXPIRED_MESSAGE, _NEW_TOKEN_HINT))
    t.append(_entry(ErrorCode.TOKEN_REVOKED, _TOKEN_REVOKED_MESSAGE, _NEW_TOKEN_HINT))
    t.append(_entry(ErrorCode.SCOPE_MISSING, _SCOPE_MESSAGE, _SCOPE_HINT))
    t.append(_entry(ErrorCode.NOT_OWNER, _NOT_OWNER_MESSAGE, _NOT_OWNER_HINT))
    t.append(
        _entry(
            ErrorCode.LIMIT_EXCEEDED,
            "Adding this file would put '{name}' over its storage limit of {limit} bytes; {remaining} bytes are left.",
            "Yanked versions still count toward the limit; only a takedown frees space. Reduce the package size.",
        )
    )
    t.append(_entry(ErrorCode.PACKAGE_NOT_FOUND, _NO_PACKAGE_MESSAGE, _NO_PACKAGE_HINT))
    t.append(_entry(ErrorCode.VERSION_NOT_FOUND, _NO_VERSION_MESSAGE, _NO_VERSION_HINT))
    t.append(
        _entry(
            ErrorCode.PUBLISH_NOT_FOUND,
            "There is no such publish.",
            "Publish ids are only valid for the caller who made them.",
        )
    )
    t.append(
        _entry(
            ErrorCode.VERSION_EXISTS,
            "'{name}' {version} already exists (sha256 {sha256}); versions are immutable.",
            "Publish a new version.",
        )
    )
    t.append(
        _entry(
            ErrorCode.INVALID_TRANSITION,
            "Cannot {action} '{name}' {version}: it is {state}.",
            "Only a published version can be yanked, only a yanked version can be unyanked, and a tombstoned version never changes.",
        )
    )
    t.append(_entry(ErrorCode.UPLOAD_USED, "The upload '{upload_id}' was already used.", "Begin a new upload."))
    t.append(_entry(ErrorCode.PAYLOAD_TOO_LARGE, "The file is larger than the limit of {limit} bytes.", "Reduce the package size."))
    t.append(
        _entry(
            ErrorCode.RATE_LIMITED,
            "Too many requests.",
            "Wait {retry_after} seconds; the Retry-After header says how long.",
        )
    )
    t.append(_entry(ErrorCode.INTERNAL_ERROR, _INTERNAL_MESSAGE, _INTERNAL_HINT))
    t.append(
        _entry(
            ErrorCode.READ_ONLY_MODE,
            "The registry is read-only right now; new uploads are refused.",
            "Installs still work. Try again later.",
        )
    )
    t.append(_entry(ErrorCode.UNAVAILABLE, _UNAVAILABLE_MESSAGE, _UNAVAILABLE_HINT))
    return t^


def web_catalogue() -> List[CatalogueEntry]:
    """The templates of the codes the website's routes answer with
    (`WEB_CATALOGUE`). `session_required`, `csrf_failed` and
    `tutorial_unavailable` exist only in the v2 API, so they are in no other
    table. `route_not_found` is what a website function answers a path or
    method it does not serve (the v2 conventions: never a 400)."""
    var t = List[CatalogueEntry]()
    t.append(_entry(ErrorCode.INVALID_REQUEST, "The request is not valid: {detail}.", _CHECK_THE_REQUEST))
    t.append(_entry(ErrorCode.INTERNAL_ERROR, _INTERNAL_MESSAGE, _INTERNAL_HINT))
    t.append(_entry(ErrorCode.SESSION_REQUIRED, "You are not signed in to the website.", "Sign in with GitHub, then try again."))
    t.append(
        _entry(
            ErrorCode.CSRF_FAILED,
            "The request did not come from a page of the website.",
            "Reload the page and try again.",
        )
    )
    t.append(
        _entry(
            ErrorCode.TUTORIAL_UNAVAILABLE,
            "The sandbox service did not answer.",
            "Wait {retry_after} seconds and try again; the Retry-After header says how long.",
        )
    )
    t.append(_entry(ErrorCode.ROUTE_NOT_FOUND, "There is no such operation.", _CHECK_THE_REQUEST))
    return t^


def _lookup(table: List[CatalogueEntry], code: ErrorCode) -> Optional[Template]:
    for i in range(len(table)):
        if table[i].code == code:
            return Optional[Template](table[i].template.copy())
    return Optional[Template]()


def read_auth_template(code: ErrorCode) -> Optional[Template]:
    """The template of `code` for the read and auth routes (`templateFor`:
    the read table, then the auth one)."""
    var t = _lookup(read_catalogue(), code)
    if t:
        return t^
    return _lookup(auth_catalogue(), code)


def publish_template(code: ErrorCode) -> Optional[Template]:
    """The template of `code` for the publish routes."""
    return _lookup(publish_catalogue(), code)


def _is_word_byte(b: UInt8) -> Bool:
    """`[A-Za-z0-9_]`."""
    return (
        (b >= 0x41 and b <= 0x5A)
        or (b >= 0x61 and b <= 0x7A)
        or (b >= 0x30 and b <= 0x39)
        or b == 0x5F
    )


def render(template: String, detail: Detail) -> String:
    """`template` with each `{word}` replaced by its value in `detail`, or by
    nothing when `detail` lacks it. Text that is not a complete placeholder is
    kept as it is, and a substituted value is not scanned again. Works on
    bytes: `{`, `}` and the word bytes are ASCII, so every other byte, UTF-8
    included, is copied unchanged."""
    var b = template.as_bytes()
    var n = len(b)
    var out = List[UInt8](capacity=n)
    var i = 0
    while i < n:
        var c = b[i]
        if c != 0x7B:  # '{'
            out.append(c)
            i += 1
            continue
        var j = i + 1
        while j < n and _is_word_byte(b[j]):
            j += 1
        if j > i + 1 and j < n and b[j] == 0x7D:  # '}'
            var value = detail.get(String(template[byte = i + 1 : j]))
            if value:
                out.extend(Span(value.value().as_bytes()))
            i = j + 1
        else:
            out.append(c)
            i += 1
    # Every byte is a byte of `template` (cut only next to an ASCII brace) or
    # a whole value of `detail`, so the buffer is UTF-8.
    return String(unsafe_from_utf8=Span(out))


@fieldwise_init
struct ErrorBody(Copyable, Movable):
    """The `error` object of a response body."""

    var code: String
    var message: String
    var hint: String


@fieldwise_init
struct ErrorView(Copyable, Movable):
    """What a route answers for an error: the status, the body, and
    `Retry-After` when there is one."""

    var status: Int
    var body: ErrorBody
    var retry_after: Optional[UInt64]


def _view(
    code: ErrorCode,
    t: Template,
    status: Int,
    detail: Detail,
    retry_after: Optional[UInt64],
) -> ErrorView:
    return ErrorView(
        status,
        ErrorBody(code.as_str(), render(t.message, detail), render(t.hint, detail)),
        retry_after.copy(),
    )


def internal_error_view() -> ErrorView:
    """`internal_error` as the publish routes answer it (an error nobody
    classified): 500, the publish table's texts (written here, so the answer
    to an unclassified error never depends on a lookup; a test holds them to
    the table's), no `Retry-After`."""
    return _view(
        ErrorCode.INTERNAL_ERROR,
        Template(String(_INTERNAL_MESSAGE), String(_INTERNAL_HINT)),
        500,
        Detail(),
        Optional[UInt64](),
    )


def publish_error_view(err: RegistryError) -> ErrorView:
    """The answer of the publish routes (`errorView`): the status and texts
    come from the publish table, with the error's `Retry-After`; a code it
    lacks is `internal_error`, with no detail."""
    var t = publish_template(err.code)
    if not t:
        return internal_error_view()
    return _view(err.code, t.value(), err.status(), err.detail, err.retry_after)


def read_auth_error_view(err: RegistryError) -> ErrorView:
    """The answer of the read and auth routes: the status of the error's own
    code, the texts from `templateFor`, never a `Retry-After`; a code without
    a template is `internal_error` (500) with no detail."""
    var t = read_auth_template(err.code)
    if t:
        return _view(err.code, t.value(), err.status(), err.detail, Optional[UInt64]())
    # The read table's `internal_error`, the publish table's texts too (a test holds the three equal).
    return _view(
        ErrorCode.INTERNAL_ERROR,
        Template(String(_INTERNAL_MESSAGE), String(_INTERNAL_HINT)),
        ErrorCode.INTERNAL_ERROR.status(),
        Detail(),
        Optional[UInt64](),
    )
