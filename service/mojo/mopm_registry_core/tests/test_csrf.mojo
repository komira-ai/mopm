# =============================================================================
# test_csrf.mojo: a web session's CSRF value and its check, the cases of the
# Rust crate's service/lambda/core/src/csrf.rs (`mod tests`).
#
# The value of a known secret (computed independently with Node's crypto by
# service/api/test/auth/token-vectors.test.ts); its shape (43 characters of
# base64url, no padding); that it is not the row's hash; and that the check
# accepts the session's own value and refuses another session's value, the
# empty value, a value one character short or long, the padded spelling and
# a value differing in its last character.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto import hex_lower
from encoding import base64_url_decode_nopad

from mopm_registry_core import SECRET_BYTES, TokenSecret, csrf_matches, csrf_value

comptime ZERO_CSRF = "xWcCkV1r9oST5Nrqj9DOsFbfC_KAZXaHtwzE9xsTu3A"
"""The value for the all-zero secret, `mopm_` and 40 `a`s."""


def _session(b: UInt8) -> TokenSecret:
    return TokenSecret.mint(InlineArray[UInt8, SECRET_BYTES](fill=b))


def test_the_value_of_a_known_secret() raises:
    assert_equal(_session(0).expose(), "mopm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    assert_equal(csrf_value(_session(0)), ZERO_CSRF)


def test_the_value_is_43_url_safe_characters() raises:
    """For four fills, 43 bytes, each of `A-Za-z0-9-_`: no `+`, `/` or `=`."""
    var fills = List[UInt8]()
    fills.append(0)
    fills.append(1)
    fills.append(0x7F)
    fills.append(0xFF)
    for i in range(len(fills)):
        var v = csrf_value(_session(fills[i]))
        assert_equal(v.byte_length(), 43, v)
        var b = v.as_bytes()
        for j in range(len(b)):
            var c = b[j]
            var ok = (
                (c >= 0x41 and c <= 0x5A)
                or (c >= 0x61 and c <= 0x7A)
                or (c >= 0x30 and c <= 0x39)
                or c == 0x2D
                or c == 0x5F
            )
            assert_true(ok, v)


def test_the_value_is_not_the_rows_hash() raises:
    """The `mopm-csrf\\0` domain makes the digest another SHA-256 of the token
    than the row's `hash`."""
    var s = _session(0)
    var digest = base64_url_decode_nopad(csrf_value(s))
    assert_equal(len(digest), 32)
    assert_true(hex_lower(Span(digest)) != s.hash())


def test_the_sessions_own_value_matches() raises:
    var s = _session(9)
    assert_true(csrf_matches(s, csrf_value(s)))


def test_another_sessions_value_is_refused() raises:
    assert_false(csrf_matches(_session(1), csrf_value(_session(2))))


def test_an_empty_value_is_refused() raises:
    assert_false(csrf_matches(_session(1), ""))


def test_a_value_of_another_length_is_refused() raises:
    """One character short, one long, and the padded spelling of the same
    digest."""
    var s = _session(1)
    var v = csrf_value(s)
    assert_false(csrf_matches(s, String(v[byte=0:42])))
    assert_false(csrf_matches(s, v + "A"))
    assert_false(csrf_matches(s, v + "="))


def test_a_value_differing_in_one_character_is_refused() raises:
    var s = _session(1)
    var v = csrf_value(s)
    var last = String("B") if v.endswith("A") else String("A")
    assert_false(csrf_matches(s, String(v[byte=0:42]) + last))


def main() raises:
    test_the_value_of_a_known_secret()
    test_the_value_is_43_url_safe_characters()
    test_the_value_is_not_the_rows_hash()
    test_the_sessions_own_value_matches()
    test_another_sessions_value_is_refused()
    test_an_empty_value_is_refused()
    test_a_value_of_another_length_is_refused()
    test_a_value_differing_in_one_character_is_refused()
    print("test_csrf: ALL PASS")
