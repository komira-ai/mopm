# =============================================================================
# token.mojo: token secrets, their hash and display prefix, and the row fields
# of the session a web login creates.
#
# The port of service/lambda/core/src/token.rs (itself the port of
# service/api/src/auth/tokens.ts):
#
#   - a secret is `mopm_` and 32 to 64 of `a-z2-7` (`TOKEN_PATTERN`); one is
#     minted from 25 random bytes the caller supplies, as `mopm_` and their
#     base32 (RFC 4648's alphabet in lower case, no padding): 40 characters;
#   - its hash is SHA-256 of its UTF-8 bytes in lowercase hex, the key of the
#     `tokens` table; its display prefix is its first 11 characters;
#   - a web session's row is named `web login`, is created and fresh until
#     `now`, and expires 168 hours later; times are written as JavaScript's
#     `toISOString` writes them, `YYYY-MM-DDTHH:MM:SS.mmmZ`.
#
# The same random bytes give the same secret, hash and prefix as the Rust and
# the TypeScript: service/lambda/core/tests/fixtures/token_vectors.json, which
# both of them and this package's tests hold.
#
# No cryptography is written here (Decision D9): SHA-256 and the hex are
# komira `crypto`'s, the base32 komira `encoding`'s, the time text komira
# `datetime`'s.
# =============================================================================

from std.collections import Optional

from crypto import hex_lower, sha256_string
from datetime import Timestamp, format_rfc3339
from encoding import base32_encode_nopad

comptime TOKEN_PREFIX = "mopm_"
"""What every secret starts with (`TOKEN_PREFIX`)."""

comptime SECRET_BYTES = 25
"""How many random bytes a minted secret encodes: 200 bits, 40 base32
characters."""

comptime DISPLAY_PREFIX_LEN = 11
"""How many characters of a secret a token row keeps as its `prefix`
(`TOKEN_PREFIX.length + 6`)."""

comptime _PREFIX_LEN = 5
"""The bytes of `TOKEN_PREFIX`."""

comptime _BODY_MIN = 32
"""The fewest base32 characters after the prefix `TOKEN_PATTERN` accepts."""

comptime _BODY_MAX = 64
"""The most base32 characters after the prefix `TOKEN_PATTERN` accepts."""

comptime WEB_SESSION_NAME = "web login"
"""The `name` of the row a web login creates."""

comptime _WEB_SESSION_LIFETIME_S = 7 * 24 * 3600
"""How long a web session lasts, absolute, from its creation: 168 hours."""

comptime _LAST_SECOND = 2932895 * 86400 + 22 * 3600
"""The whole seconds of the last instant the Rust can hold, jiff's
`Timestamp::MAX`, 9999-12-30T22:00:00.999999999Z (22:00 on day 2932895
of the Unix epoch): a session that would expire after it is refused, as the
Rust refuses it."""


def is_token(s: String) -> Bool:
    """`TOKEN_PATTERN.test(s)`: `^mopm_[a-z2-7]{32,64}$`."""
    if not s.startswith(TOKEN_PREFIX):
        return False
    var b = s.as_bytes()
    var body = len(b) - _PREFIX_LEN
    if body < _BODY_MIN or body > _BODY_MAX:
        return False
    for i in range(_PREFIX_LEN, len(b)):
        var c = b[i]
        if not ((c >= 0x61 and c <= 0x7A) or (c >= 0x32 and c <= 0x37)):
            return False
    return True


def hash_token(secret: String) -> String:
    """`hashToken`: SHA-256 of `secret`'s UTF-8 bytes, lowercase hex. Any
    string, as in TypeScript; a caller looking a presented value up checks
    `is_token` first."""
    var digest = sha256_string(secret)
    return hex_lower(Span[UInt8](digest))


def _base32_lower(data: Span[UInt8, _]) -> String:
    """`base32` of `tokens.ts`: RFC 4648's alphabet in lower case, most
    significant bit first, the last group padded with zero bits, no `=`.
    komira's encoder writes the upper case; its letters are lowered here."""
    var upper = base32_encode_nopad(data)
    var b = upper.as_bytes()
    var out = List[UInt8](capacity=len(b))
    for i in range(len(b)):
        var c = b[i]
        if c >= 0x41 and c <= 0x5A:  # 'A'..'Z'
            c += 0x20
        out.append(c)
    # base32 is ASCII, and so is its lower case.
    return String(unsafe_from_utf8=Span(out))


struct TokenSecret(Copyable, Equatable, Movable, Writable):
    """A token secret in `TOKEN_PATTERN`'s grammar, made only by `mint` or
    `parse`. It writes as `TokenSecret(<display prefix>...)`, so a secret in a
    logged value does not leak; `expose` is the one way to its text."""

    var _value: String

    def __init__(out self, *, _checked: String):
        """Private: `mint` and `parse` are the constructors."""
        self._value = _checked.copy()

    @staticmethod
    def mint(random: InlineArray[UInt8, SECRET_BYTES]) -> TokenSecret:
        """`generateTokenSecret` with the caller's random bytes: `mopm_` and
        their base32."""
        return TokenSecret(
            _checked=String(TOKEN_PREFIX) + _base32_lower(Span[UInt8](random))
        )

    @staticmethod
    def parse(s: String) -> Optional[TokenSecret]:
        """The secret `s`, when it is in the grammar (`TOKEN_PATTERN.test(s)`),
        kept as it is."""
        if not is_token(s):
            return Optional[TokenSecret]()
        return Optional[TokenSecret](TokenSecret(_checked=s))

    def expose(self) -> String:
        """The secret itself: for the one response or cookie that carries
        it, never for a log."""
        return self._value.copy()

    def hash(self) -> String:
        """`hashToken`: SHA-256 of the whole secret, lowercase hex."""
        return hash_token(self._value)

    def display_prefix(self) -> String:
        """The row's `prefix`: the first `DISPLAY_PREFIX_LEN` characters
        (`mopm_` and six more). Every secret is ASCII and longer than that."""
        return String(self._value[byte=0:DISPLAY_PREFIX_LEN])

    def write_to[W: Writer](self, mut writer: W):
        writer.write("TokenSecret(")
        writer.write(self.display_prefix())
        writer.write("...)")

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct WebSessionFields(Copyable, Movable):
    """The fields of the `tokens` row a web login writes for its session,
    other than the row's id and account (the caller's). The rest of the row is
    fixed: `kind: session`, no scopes, no packages, `all_current: false`."""

    var name: String
    """`WEB_SESSION_NAME`."""
    var hash: String
    """SHA-256 of the secret, lowercase hex."""
    var prefix: String
    """`TokenSecret.display_prefix()`."""
    var created_at: String
    """`now`, as `toISOString` writes it."""
    var fresh_until: String
    """Equal to `created_at`: a web session is never fresh, so it cannot
    create an API token on the TypeScript routes."""
    var expires_at: String
    """`now` plus seven days (168 hours)."""


def _iso_millis(ts: Timestamp) raises -> String:
    """`Date.prototype.toISOString`: `YYYY-MM-DDTHH:MM:SS.mmmZ`, below a
    millisecond cut. Raises for a year outside 0000..9999."""
    return format_rfc3339(ts, 3)


def web_session_fields(secret: TokenSecret, now: Timestamp) raises -> WebSessionFields:
    """The row fields of a web session for `secret`, created at `now`.

    Raises `a session created at <created_at> would expire after the last
    representable time` when `now` plus 168 hours is past the Rust's last
    instant (9999-12-30T22:00:00.999999999Z), as the Rust's `ExpiryOutOfRange`
    does; and `a session cannot be created at a time outside the years 0000
    to 9999` for a `now` komira's `format_rfc3339` refuses (a year outside
    0000..9999, or `nanos` outside one second), which no clock gives. The
    Rust writes a year before 0000 (jiff reaches back to -9999); this port
    refuses it by name instead, the one input on which the two differ."""
    var created_at = String()
    try:
        created_at = _iso_millis(now)
    except:
        raise Error("a session cannot be created at a time outside the years 0000 to 9999")
    var expires = Timestamp(now.seconds + _WEB_SESSION_LIFETIME_S, now.nanos)
    if expires.seconds > _LAST_SECOND:
        raise Error(
            String("a session created at ")
            + created_at
            + " would expire after the last representable time"
        )
    # At or before _LAST_SECOND the year is 9999 at most, and `now` was written above, so it is 0000 at least.
    var expires_at = _iso_millis(expires)
    return WebSessionFields(
        String(WEB_SESSION_NAME),
        secret.hash(),
        secret.display_prefix(),
        created_at.copy(),
        created_at.copy(),
        expires_at^,
    )
