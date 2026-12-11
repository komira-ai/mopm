# =============================================================================
# csrf.mojo: the CSRF value of a web session.
#
# The port of service/lambda/core/src/csrf.rs (docs/design/tutorial-sign-in.md,
# section 2): every cookie-authenticated `POST` carries `X-Mopm-CSRF` equal to
# `base64url(SHA-256("mopm-csrf\0" + session token))`, unpadded: 43 characters
# of `A-Za-z0-9-_`. It is derived from the session token, so nothing new is
# stored for it, and the token cannot be recovered from it. The `mopm-csrf\0`
# domain makes it no other SHA-256 of the token (the row's `hash` is one).
#
# SHA-256 and the constant-time compare are komira `crypto`'s, base64url is
# komira `encoding`'s (Decision D9).
# =============================================================================

from crypto import constant_time_eq_n, sha256
from encoding import base64_url_encode_nopad

from .token import TokenSecret


def csrf_value(session: TokenSecret) -> String:
    """The CSRF value of `session`: 43 characters of `A-Za-z0-9-_`."""
    var domain = String("mopm-csrf")
    var input = List[UInt8]()
    input.extend(Span(domain.as_bytes()))
    input.append(0)  # the NUL that ends the domain
    var token = session.expose()
    input.extend(Span(token.as_bytes()))
    var digest = sha256(Span(input))
    return base64_url_encode_nopad(Span[UInt8](digest))


def csrf_matches(session: TokenSecret, presented: String) -> Bool:
    """Whether `presented` (the request's `X-Mopm-CSRF`) is `session`'s CSRF
    value. The bytes are compared in constant time; a value of another
    length, the empty one included, is refused."""
    var want = csrf_value(session)
    return constant_time_eq_n(want.as_bytes(), presented.as_bytes())
