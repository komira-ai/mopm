# =============================================================================
# test_token.mojo: token secrets and the web session's row fields, the cases
# of the Rust crate's service/lambda/core/src/token_tests.rs.
#
# The grammar (`^mopm_[a-z2-7]{32,64}$`) at both bounds and every way out of
# it; minting from known bytes (all zero, all one, one bit at each end); the
# base32 of short inputs (RFC 4648's vectors in lower case); the hash (FIPS
# 180-2's vectors); the prefix; what a secret writes (its prefix only); and
# the row's times: 168 hours across a month and a year, written as
# `toISOString` writes them, and the refusal past the Rust's last instant.
# =============================================================================

from std.collections import Optional
from std.testing import assert_equal, assert_false, assert_raises, assert_true

from datetime import Timestamp, parse_rfc3339

from mopm_registry_core import (
    DISPLAY_PREFIX_LEN,
    SECRET_BYTES,
    TOKEN_PREFIX,
    TokenSecret,
    hash_token,
    is_token,
    web_session_fields,
)
from mopm_registry_core.token import _base32_lower, _LAST_SECOND, _WEB_SESSION_LIFETIME_S


def _fill(b: UInt8) -> InlineArray[UInt8, SECRET_BYTES]:
    return InlineArray[UInt8, SECRET_BYTES](fill=b)


def _rep(s: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += s
    return out^


def _b32(s: String) -> String:
    return _base32_lower(s.as_bytes())


def _secret(b: UInt8) -> TokenSecret:
    return TokenSecret.mint(_fill(b))


def _some(o: Optional[TokenSecret]) -> Bool:
    if o:
        return True
    return False


def test_a_minted_secret_is_mopm_and_40_base32_characters() raises:
    var fills = List[UInt8]()
    fills.append(0)
    fills.append(1)
    fills.append(0x55)
    fills.append(0xAA)
    fills.append(0xFF)
    for i in range(len(fills)):
        var s = _secret(fills[i])
        assert_equal(s.expose().byte_length(), 5 + 40)
        assert_true(is_token(s.expose()), s.expose())


def test_minting_encodes_most_significant_bits_first() raises:
    """0x00.. is all `a`, 0xff.. all `7`, 0x08 then zeros starts with `b`, and
    the last byte's low bit is the last character's (25 bytes are exactly 40
    groups, no padding). Catches a reversed bit order or alphabet."""
    assert_equal(_secret(0).expose(), String("mopm_") + _rep("a", 40))
    assert_equal(_secret(0xFF).expose(), String("mopm_") + _rep("7", 40))
    var r = _fill(0)
    r[0] = 0x08
    assert_equal(TokenSecret.mint(r).expose(), String("mopm_b") + _rep("a", 39))
    var last = _fill(0)
    last[SECRET_BYTES - 1] = 1
    assert_equal(TokenSecret.mint(last).expose(), String("mopm_") + _rep("a", 39) + "b")


def test_base32_pads_a_short_last_group_with_zero_bits() raises:
    """tokens.ts's encoder on lengths that do not fill a last group: RFC
    4648's values, lower case, no `=`."""
    assert_equal(_b32(""), "")
    assert_equal(_b32("f"), "my")
    assert_equal(_b32("fo"), "mzxq")
    assert_equal(_b32("foo"), "mzxw6")
    assert_equal(_b32("foob"), "mzxw6yq")
    assert_equal(_b32("fooba"), "mzxw6ytb")
    assert_equal(_b32("foobar"), "mzxw6ytboi")


def test_the_display_prefix_is_mopm_and_six() raises:
    var s = _secret(0x55)
    assert_equal(DISPLAY_PREFIX_LEN, 11)
    var text = s.expose()
    assert_equal(s.display_prefix(), String(text[byte=0:11]))
    assert_true(s.display_prefix().startswith(TOKEN_PREFIX))


def test_a_secret_writes_only_its_prefix() raises:
    """What a secret writes (a log line, `print`) is `TokenSecret(<prefix>...)`,
    never the secret."""
    var s = _secret(0x55)
    var written = String()
    s.write_to(written)
    assert_equal(written, String("TokenSecret(") + s.display_prefix() + "...)")
    assert_true(written.find(s.expose()) < 0)


def test_the_hash_is_sha256_lowercase_hex() raises:
    """sha256("") and sha256("abc"), the FIPS 180-2 examples; a secret's hash
    is that of its text."""
    assert_equal(hash_token(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    assert_equal(hash_token("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var s = _secret(0)
    assert_equal(s.hash(), hash_token(s.expose()))


def test_the_grammar_accepts_32_to_64_base32_characters() raises:
    assert_true(is_token(String("mopm_") + _rep("a", 32)))
    assert_true(is_token(String("mopm_") + _rep("7", 64)))
    assert_true(is_token("mopm_abcdefghijklmnopqrstuvwxyz234567"))


def test_the_grammar_refuses_everything_else() raises:
    """Empty; the prefix alone; 31 and 65 characters; another prefix case,
    separator or a leading byte; an upper-case letter, `1`, `8`, `=`, a space,
    a newline or a non-ASCII letter in the body. `parse` refuses each too."""
    var a39 = _rep("a", 39)
    var refused = List[String]()
    refused.append(String(""))
    refused.append(String("mopm_"))
    refused.append(String("mopm_") + _rep("a", 31))
    refused.append(String("mopm_") + _rep("a", 65))
    refused.append(String("MOPM_") + _rep("a", 40))
    refused.append(String("mopm-") + _rep("a", 40))
    refused.append(String("xmopm_") + _rep("a", 40))
    refused.append(String("mopm_") + a39 + "A")
    refused.append(String("mopm_") + a39 + "1")
    refused.append(String("mopm_") + a39 + "8")
    refused.append(String("mopm_") + a39 + "=")
    refused.append(String("mopm_") + a39 + " ")
    refused.append(String("mopm_") + a39 + "\n")
    refused.append(String("mopm_") + _rep("a", 38) + "é")
    for i in range(len(refused)):
        assert_false(is_token(refused[i]), refused[i])
        assert_false(_some(TokenSecret.parse(refused[i])), refused[i])


def test_parse_keeps_a_valid_secret_as_it_is() raises:
    var s = _secret(7)
    var parsed = TokenSecret.parse(s.expose())
    assert_true(_some(parsed))
    assert_true(parsed.value() == s)
    assert_false(parsed.value() != s)
    assert_true(_secret(1) != _secret(2))
    assert_false(_secret(1) == _secret(2))
    var short = String("mopm_") + _rep("q", 32)
    var p = TokenSecret.parse(short)
    assert_equal(p.value().display_prefix(), "mopm_qqqqqq")
    assert_equal(p.value().expose(), short)


def test_a_web_session_is_never_fresh_and_lasts_seven_days() raises:
    var s = _secret(3)
    var f = web_session_fields(s, parse_rfc3339("2026-11-20T10:00:00.123Z"))
    assert_equal(f.name, "web login")
    assert_equal(f.hash, s.hash())
    assert_equal(f.prefix, s.display_prefix())
    assert_equal(f.created_at, "2026-11-20T10:00:00.123Z")
    assert_equal(f.fresh_until, "2026-11-20T10:00:00.123Z")
    assert_equal(f.expires_at, "2026-11-27T10:00:00.123Z")


def test_the_seven_days_are_168_hours_across_a_month_and_a_year() raises:
    var f = web_session_fields(_secret(3), parse_rfc3339("2026-12-28T23:59:59.999Z"))
    assert_equal(f.expires_at, "2027-01-04T23:59:59.999Z")
    assert_equal(_WEB_SESSION_LIFETIME_S, 604800)


def test_times_are_written_as_to_iso_string_does() raises:
    """Whole seconds still have three decimals; below a millisecond is cut,
    as JavaScript's Date holds no more."""
    var s = _secret(3)
    assert_equal(web_session_fields(s, parse_rfc3339("2026-11-20T10:00:00Z")).created_at, "2026-11-20T10:00:00.000Z")
    assert_equal(
        web_session_fields(s, parse_rfc3339("2026-11-20T10:00:00.000999999Z")).created_at,
        "2026-11-20T10:00:00.000Z",
    )


def test_an_expiry_past_the_last_time_is_an_error() raises:
    """The Rust case: an hour before the last instant (jiff's
    `Timestamp::MAX`, 9999-12-30T22:00:00.999999999Z). The message names the
    creation time, as `ExpiryOutOfRange` does."""
    var late = Timestamp(_LAST_SECOND - 3600, 999999999)
    var message = String()
    try:
        _ = web_session_fields(_secret(3), late)
    except e:
        message = String(e)
    assert_equal(
        message,
        "a session created at 9999-12-30T21:00:00.999Z would expire after the last representable time",
    )


def test_the_last_expiry_is_kept_and_one_second_later_is_refused() raises:
    """The boundary: expiring at the last instant's second is a row; a
    second later is the error. Catches a bound of 9999-12-31 (komira's
    largest year) instead of the Rust's."""
    var at = Timestamp(_LAST_SECOND - 604800, 999999999)
    var f = web_session_fields(_secret(3), at)
    assert_equal(f.expires_at, "9999-12-30T22:00:00.999Z")
    with assert_raises(contains="would expire after the last representable time"):
        _ = web_session_fields(_secret(3), Timestamp(_LAST_SECOND - 604800 + 1, 0))


def test_a_creation_time_outside_four_digit_years_is_refused() raises:
    """A `now` before the year 0000 has no `toISOString` text here; it is
    refused by name, never written."""
    with assert_raises(contains="a session cannot be created at a time outside the years 0000 to 9999"):
        _ = web_session_fields(_secret(3), Timestamp(-62167219200 - 1, 0))


def main() raises:
    test_a_minted_secret_is_mopm_and_40_base32_characters()
    test_minting_encodes_most_significant_bits_first()
    test_base32_pads_a_short_last_group_with_zero_bits()
    test_the_display_prefix_is_mopm_and_six()
    test_a_secret_writes_only_its_prefix()
    test_the_hash_is_sha256_lowercase_hex()
    test_the_grammar_accepts_32_to_64_base32_characters()
    test_the_grammar_refuses_everything_else()
    test_parse_keeps_a_valid_secret_as_it_is()
    test_a_web_session_is_never_fresh_and_lasts_seven_days()
    test_the_seven_days_are_168_hours_across_a_month_and_a_year()
    test_times_are_written_as_to_iso_string_does()
    test_an_expiry_past_the_last_time_is_an_error()
    test_the_last_expiry_is_kept_and_one_second_later_is_refused()
    test_a_creation_time_outside_four_digit_years_is_refused()
    print("test_token: ALL PASS")
