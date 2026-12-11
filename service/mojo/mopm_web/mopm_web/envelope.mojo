# =============================================================================
# envelope.mojo: the body of an error answer of the website's routes.
#
# Every refusal answers `{"error": {"code", "message", "hint"}}`. The Rust
# crate writes it in service/lambda/web/src/envelope.rs (`error_response`):
#
#   - compact JSON, no whitespace, no newline at the end;
#   - the one member `error`, and in it `code`, `message`, `hint`, in that
#     order;
#   - each text a JSON string as serde_json writes it: `"` and `\` with a
#     backslash; backspace, form feed, LF, CR and tab with their two-character
#     escapes; any other byte below 0x20 as `\u00XX` in lowercase hex; every
#     other byte, DEL, U+2028 and all of UTF-8 included, as it is. komira's
#     `write_json_string` escapes alike (its write.mojo).
#
# Which code, message and hint an error has (the catalogue of the website's
# routes) is not here yet: the caller passes the three texts.
# =============================================================================

from json import write_json_string


def _append(mut buf: List[UInt8], s: String):
    """Append the bytes of `s` as they are."""
    buf.extend(Span(s.as_bytes()))


def error_body(code: String, message: String, hint: String) -> String:
    """The body `{"error":{"code":...,"message":...,"hint":...}}` for the three
    texts, byte for byte as the Rust crate writes it (see the module header).
    """
    var buf = List[UInt8]()
    _append(buf, String('{"error":{"code":'))
    write_json_string(buf, code)
    _append(buf, String(',"message":'))
    write_json_string(buf, message)
    _append(buf, String(',"hint":'))
    write_json_string(buf, hint)
    _append(buf, String("}}"))
    # Every byte is an ASCII byte written above or a byte of the three texts copied as it is, so the buffer is
    # UTF-8 and the lossy decode changes nothing.
    return String(from_utf8_lossy=Span(buf))
