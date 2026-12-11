# =============================================================================
# test_envelope_escaping.mojo: each text of an error body is escaped as the
# Rust crate escapes it (serde_json's string literal), and reads back to the
# same text.
#
# serde_json writes `"` and `\` with a backslash; backspace, form feed, LF, CR
# and tab with their two-character escapes; every other byte below 0x20 as
# `\u00XX` in lowercase hex; and every other byte as it is: DEL (0x7f), U+2028
# and all of UTF-8 pass through unescaped (the Rust crate's test
# `escapes_strings_as_json_stringify_does` in service/lambda/core/src/
# canonical_json.rs holds the same rules).
# =============================================================================

from std.testing import assert_equal

from json import parse_json_value

from mopm_web import error_body


def test_the_rust_tests_quoted_message_is_escaped() raises:
    """The message of the Rust test `a_message_is_escaped_as_json`: a quote, a
    backslash and a newline each get their escape."""
    var message = String('The request is not valid: a "quoted" \\ value\n.')
    assert_equal(
        error_body("invalid_request", message, "h"),
        '{"error":{"code":"invalid_request","message":"The request is not valid: a \\"quoted\\" \\\\ value\\n.","hint":"h"}}',
    )


def test_control_bytes_get_short_or_hex_escapes() raises:
    """Backspace, form feed, CR and tab get their short escapes; NUL, 0x01 and
    0x1f (the first, second and last of the other control bytes) get
    `\\u00XX` in lowercase hex."""
    var hint = chr(8) + chr(12) + String("\r\t") + chr(0) + chr(1) + chr(0x1F)
    assert_equal(
        error_body("c", "m", hint),
        '{"error":{"code":"c","message":"m","hint":"\\b\\f\\r\\t\\u0000\\u0001\\u001f"}}',
    )


def test_del_line_separator_and_utf8_pass_through() raises:
    """0x7f, U+2028, a two-byte and a four-byte UTF-8 character are written as
    they are, as serde_json writes them (unlike JavaScript's escaping of
    U+2028 in some writers, which the Rust does not do)."""
    var message = chr(0x7F) + chr(0x2028) + String("é") + chr(0x1F600)
    assert_equal(
        error_body("c", message, "h"),
        String('{"error":{"code":"c","message":"') + message + String('","hint":"h"}}'),
    )


def test_empty_texts_are_empty_strings() raises:
    """An empty code, message or hint is `""`, never left out."""
    assert_equal(error_body("", "", ""), '{"error":{"code":"","message":"","hint":""}}')


def test_every_text_reads_back_unchanged() raises:
    """The body is JSON a strict reader accepts, and the three texts come back
    byte for byte, every escape above included, in the order code, message,
    hint."""
    var code = String('c"\\')
    var message = String('q"b\\\n') + chr(0) + chr(0x1F) + chr(0x7F) + chr(0x2028) + String("é") + chr(0x1F600)
    var hint = chr(8) + chr(12) + String("\r\t")
    var doc = parse_json_value(error_body(code, message, hint))
    assert_equal(doc.num_members(), 1)
    assert_equal(doc.key_at(0), "error")
    var err = doc.get("error")
    assert_equal(err.num_members(), 3)
    assert_equal(err.key_at(0), "code")
    assert_equal(err.key_at(1), "message")
    assert_equal(err.key_at(2), "hint")
    assert_equal(err.get("code").as_string(), code)
    assert_equal(err.get("message").as_string(), message)
    assert_equal(err.get("hint").as_string(), hint)


def main() raises:
    test_the_rust_tests_quoted_message_is_escaped()
    test_control_bytes_get_short_or_hex_escapes()
    test_del_line_separator_and_utf8_pass_through()
    test_empty_texts_are_empty_strings()
    test_every_text_reads_back_unchanged()
    print("test_envelope_escaping: ALL PASS")
