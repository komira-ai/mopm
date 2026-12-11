# =============================================================================
# error.mojo: the registry's error codes, their statuses, and the one error
# value the core raises.
#
# The port of service/lambda/core/src/error.rs, its first half: `ErrorCode`
# (the code as a response body spells it and the HTTP status it is answered
# with), `Detail` (the values a message template names) and `RegistryError`
# (a code, the message it was raised with, its detail, and the seconds of
# `Retry-After` for `rate_limited`), with the constructors the Rust has. The
# template tables and the views of an error are catalogue.mojo.
#
# The codes are one namespace across the API's families of routes, and a
# code's status is the same wherever it is answered. `ErrorCode.all_codes()`
# lists them in the Rust declaration order, so the two builds agree on the
# order too.
# =============================================================================

from std.collections import Optional

comptime _CODE_COUNT = 34
"""How many codes there are: the length of `ErrorCode.all_codes()`."""


def _write_text[W: Writer](index: Int, mut writer: W):
    """Write the text of the code numbered `index` (its order in the Rust
    declaration). Each arm writes; none selects and returns a literal (the
    pattern of komira's `HttpMethod._write_name`)."""
    if index == 0:
        writer.write("invalid_request")
    elif index == 1:
        writer.write("invalid_name")
    elif index == 2:
        writer.write("invalid_version")
    elif index == 3:
        writer.write("upload_invalid")
    elif index == 4:
        writer.write("token_missing")
    elif index == 5:
        writer.write("token_unknown")
    elif index == 6:
        writer.write("token_expired")
    elif index == 7:
        writer.write("token_revoked")
    elif index == 8:
        writer.write("stale_session")
    elif index == 9:
        writer.write("oidc_token_invalid")
    elif index == 10:
        writer.write("scope_missing")
    elif index == 11:
        writer.write("not_owner")
    elif index == 12:
        writer.write("oidc_not_trusted")
    elif index == 13:
        writer.write("limit_exceeded")
    elif index == 14:
        writer.write("package_not_found")
    elif index == 15:
        writer.write("version_not_found")
    elif index == 16:
        writer.write("owner_not_found")
    elif index == 17:
        writer.write("publish_not_found")
    elif index == 18:
        writer.write("device_code_unknown")
    elif index == 19:
        writer.write("token_not_found")
    elif index == 20:
        writer.write("route_not_found")
    elif index == 21:
        writer.write("version_exists")
    elif index == 22:
        writer.write("invalid_transition")
    elif index == 23:
        writer.write("name_taken")
    elif index == 24:
        writer.write("already_owner")
    elif index == 25:
        writer.write("upload_used")
    elif index == 26:
        writer.write("payload_too_large")
    elif index == 27:
        writer.write("rate_limited")
    elif index == 28:
        writer.write("internal_error")
    elif index == 29:
        writer.write("read_only_mode")
    elif index == 30:
        writer.write("unavailable")
    elif index == 31:
        writer.write("session_required")
    elif index == 32:
        writer.write("csrf_failed")
    else:
        writer.write("tutorial_unavailable")


def _status_of(index: Int) -> Int:
    """The HTTP status of the code numbered `index`."""
    if index <= 3:
        return 400
    if index <= 9:
        return 401
    if index <= 13:
        return 403
    if index <= 20:
        return 404
    if index <= 25:
        return 409
    if index == 26:
        return 413
    if index == 27:
        return 429
    if index == 28:
        return 500
    if index <= 30:
        return 503
    if index == 31:
        return 401
    if index == 32:
        return 403
    return 503


struct ErrorCode(Equatable, ImplicitlyCopyable, Movable, Writable):
    """A stable error code of the API. The values are the constants below;
    `parse` reads one from its text."""

    var _index: Int

    comptime INVALID_REQUEST = ErrorCode(_index=0)
    comptime INVALID_NAME = ErrorCode(_index=1)
    comptime INVALID_VERSION = ErrorCode(_index=2)
    comptime UPLOAD_INVALID = ErrorCode(_index=3)
    comptime TOKEN_MISSING = ErrorCode(_index=4)
    comptime TOKEN_UNKNOWN = ErrorCode(_index=5)
    comptime TOKEN_EXPIRED = ErrorCode(_index=6)
    comptime TOKEN_REVOKED = ErrorCode(_index=7)
    comptime STALE_SESSION = ErrorCode(_index=8)
    comptime OIDC_TOKEN_INVALID = ErrorCode(_index=9)
    comptime SCOPE_MISSING = ErrorCode(_index=10)
    comptime NOT_OWNER = ErrorCode(_index=11)
    comptime OIDC_NOT_TRUSTED = ErrorCode(_index=12)
    comptime LIMIT_EXCEEDED = ErrorCode(_index=13)
    comptime PACKAGE_NOT_FOUND = ErrorCode(_index=14)
    comptime VERSION_NOT_FOUND = ErrorCode(_index=15)
    comptime OWNER_NOT_FOUND = ErrorCode(_index=16)
    comptime PUBLISH_NOT_FOUND = ErrorCode(_index=17)
    comptime DEVICE_CODE_UNKNOWN = ErrorCode(_index=18)
    comptime TOKEN_NOT_FOUND = ErrorCode(_index=19)
    comptime ROUTE_NOT_FOUND = ErrorCode(_index=20)
    comptime VERSION_EXISTS = ErrorCode(_index=21)
    comptime INVALID_TRANSITION = ErrorCode(_index=22)
    comptime NAME_TAKEN = ErrorCode(_index=23)
    comptime ALREADY_OWNER = ErrorCode(_index=24)
    comptime UPLOAD_USED = ErrorCode(_index=25)
    comptime PAYLOAD_TOO_LARGE = ErrorCode(_index=26)
    comptime RATE_LIMITED = ErrorCode(_index=27)
    comptime INTERNAL_ERROR = ErrorCode(_index=28)
    comptime READ_ONLY_MODE = ErrorCode(_index=29)
    comptime UNAVAILABLE = ErrorCode(_index=30)
    comptime SESSION_REQUIRED = ErrorCode(_index=31)
    comptime CSRF_FAILED = ErrorCode(_index=32)
    comptime TUTORIAL_UNAVAILABLE = ErrorCode(_index=33)

    def __init__(out self, *, _index: Int):
        """Private: a code is one of the constants above, or `parse`'s."""
        self._index = _index

    @staticmethod
    def all_codes() -> List[ErrorCode]:
        """Every code, in the order the Rust declares them (`ErrorCode::ALL`)."""
        var out = List[ErrorCode]()
        for i in range(_CODE_COUNT):
            out.append(ErrorCode(_index=i))
        return out^

    @staticmethod
    def parse(text: String) -> Optional[ErrorCode]:
        """The code spelled `text`, if there is one. Exact: no other case, no
        surrounding space."""
        for i in range(_CODE_COUNT):
            var code = ErrorCode(_index=i)
            if code.as_str() == text:
                return Optional[ErrorCode](code)
        return Optional[ErrorCode]()

    def as_str(self) -> String:
        """The code as it appears in a response body."""
        var out = String()
        _write_text(self._index, out)
        return out^

    def status(self) -> Int:
        """The HTTP status the code is answered with."""
        return _status_of(self._index)

    def write_to[W: Writer](self, mut writer: W):
        """Writes `as_str()`."""
        _write_text(self._index, writer)

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index


struct Detail(Copyable, Movable, Sized):
    """The values a message template names (`{name}`, `{version}`,
    `{detail}`, ...): one value per name, as the Rust `BTreeMap` holds them."""

    var _names: List[String]
    var _values: List[String]

    def __init__(out self):
        self._names = List[String]()
        self._values = List[String]()

    def __len__(self) -> Int:
        return len(self._names)

    def set(mut self, name: String, value: String):
        """Set the value of `name`, replacing the one it had."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                self._values[i] = value.copy()
                return
        self._names.append(name.copy())
        self._values.append(value.copy())

    def get(self, name: String) -> Optional[String]:
        """The value of `name`, if it has one."""
        for i in range(len(self._names)):
            if self._names[i] == name:
                return Optional[String](self._values[i].copy())
        return Optional[String]()


struct RegistryError(Copyable, Movable, Writable):
    """An error with a stable code, the message it was raised with (for logs
    and tests: the text a client sees comes from the template tables), the
    values of its template, and the seconds of `Retry-After` for
    `rate_limited`. It writes as `<code>: <message>`, as the Rust `Display`
    does."""

    var code: ErrorCode
    var message: String
    var detail: Detail
    var retry_after: Optional[UInt64]

    def __init__(out self, code: ErrorCode, message: String, detail: Detail):
        self.code = code
        self.message = message.copy()
        self.detail = detail.copy()
        self.retry_after = Optional[UInt64]()

    def status(self) -> Int:
        """The HTTP status of the code."""
        return self.code.status()

    def write_to[W: Writer](self, mut writer: W):
        self.code.write_to(writer)
        writer.write(": ")
        writer.write(self.message)


def _detail1(name: String, value: String) -> Detail:
    var d = Detail()
    d.set(name, value)
    return d^


def invalid_request(why: String) -> RegistryError:
    """`invalid_request`: "The request is not valid: <why>."."""
    return RegistryError(
        ErrorCode.INVALID_REQUEST,
        String("The request is not valid: ") + why + ".",
        _detail1("detail", why),
    )


def upload_invalid(why: String) -> RegistryError:
    """`upload_invalid`: the upload is not what was declared."""
    return RegistryError(
        ErrorCode.UPLOAD_INVALID,
        String("The upload does not match what was declared: ") + why + ".",
        _detail1("detail", why),
    )


def oidc_invalid(why: String) -> RegistryError:
    """`oidc_token_invalid`: the CI identity token was rejected."""
    return RegistryError(
        ErrorCode.OIDC_TOKEN_INVALID,
        String("The CI identity token was rejected: ") + why + ".",
        _detail1("detail", why),
    )


def version_exists(name: String, version: String, sha256: String) -> RegistryError:
    """`version_exists`: versions are immutable."""
    var d = Detail()
    d.set("name", name)
    d.set("version", version)
    d.set("sha256", sha256)
    return RegistryError(
        ErrorCode.VERSION_EXISTS,
        String("'")
        + name
        + "' "
        + version
        + " already exists (sha256 "
        + sha256
        + "); versions are immutable.",
        d,
    )


def name_taken(name: String) -> RegistryError:
    """`name_taken`."""
    return RegistryError(
        ErrorCode.NAME_TAKEN,
        String("'") + name + "' is already taken.",
        _detail1("name", name),
    )


def version_not_found(name: String, version: String) -> RegistryError:
    """`version_not_found`."""
    var d = Detail()
    d.set("name", name)
    d.set("version", version)
    return RegistryError(
        ErrorCode.VERSION_NOT_FOUND,
        String("'") + name + "' has no version '" + version + "'.",
        d,
    )


def already_owner(handle: String, name: String) -> RegistryError:
    """`already_owner`: its detail names the package only, as the Rust's."""
    return RegistryError(
        ErrorCode.ALREADY_OWNER,
        String("'") + handle + "' already owns '" + name + "'.",
        _detail1("name", name),
    )


def owner_not_found(name: String) -> RegistryError:
    """`owner_not_found`."""
    return RegistryError(
        ErrorCode.OWNER_NOT_FOUND,
        String("That account is not an owner of the package."),
        _detail1("name", name),
    )


def invalid_version(input: String) -> RegistryError:
    """`invalid_version`: "'<input>' is not a valid version."; the error of
    every refusal of version.mojo."""
    return RegistryError(
        ErrorCode.INVALID_VERSION,
        String("'") + input + "' is not a valid version.",
        _detail1("version", input),
    )
