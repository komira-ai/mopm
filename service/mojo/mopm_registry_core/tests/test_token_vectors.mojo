# =============================================================================
# test_token_vectors.mojo: the token vectors and the web session row that the
# Rust and the TypeScript hold too.
#
# The files are service/lambda/core/tests/fixtures/token_vectors.json and
# web_session_record.json, staged at their path in the repository by BUCK's
# `test_data`: the files service/lambda/core/tests/token_vectors.rs (mopm_core)
# and service/api/test/auth/token-vectors.test.ts (tokens.ts) read. The same
# random bytes give the same secret, hash, prefix and CSRF value in the three
# languages, and the same `now` the same row fields.
# =============================================================================

from std.testing import assert_equal, assert_true

from datetime import parse_rfc3339
from encoding import hex_decode
from json import JsonValue, parse_json_value

from mopm_registry_core import (
    SECRET_BYTES,
    TokenSecret,
    csrf_matches,
    csrf_value,
    is_token,
    web_session_fields,
)

comptime FIXTURES = "service/lambda/core/tests/fixtures/"


def _read(name: String) raises -> JsonValue:
    var text = String()
    with open(String(FIXTURES) + name, "r") as f:
        text = f.read()
    # An empty read would make every comparison below vacuous.
    assert_true(text.byte_length() > 0, String("fixture is empty: ") + name)
    return parse_json_value(text)


def _random(hex: String) raises -> InlineArray[UInt8, SECRET_BYTES]:
    var bytes = hex_decode(hex)
    assert_equal(len(bytes), SECRET_BYTES, String("random_hex is not 25 bytes: ") + hex)
    var out = InlineArray[UInt8, SECRET_BYTES](fill=UInt8(0))
    for i in range(SECRET_BYTES):
        out[i] = bytes[i]
    return out^


def test_every_vector_is_what_tokens_ts_makes_of_its_bytes() raises:
    """For each of the four vectors: the minted secret, that it is in the
    grammar, its hash, its prefix, its CSRF value, and that the value
    matches. Catches a base32 that differs from tokens.ts (alphabet, bit
    order, case), a hash of other bytes, a prefix of another length, or a
    CSRF value of another input or encoding."""
    var vectors = _read("token_vectors.json").get("vectors")
    assert_equal(vectors.array_len(), 4)
    for i in range(vectors.array_len()):
        var v = vectors.element_at(i)
        var secret = TokenSecret.mint(_random(v.get("random_hex").as_string()))
        var token = v.get("token").as_string()
        assert_equal(secret.expose(), token)
        assert_true(is_token(secret.expose()), token)
        assert_equal(secret.hash(), v.get("hash").as_string(), token)
        assert_equal(secret.display_prefix(), v.get("prefix").as_string(), token)
        assert_equal(csrf_value(secret), v.get("csrf").as_string(), token)
        assert_true(csrf_matches(secret, v.get("csrf").as_string()), token)


def test_the_web_session_row_has_the_fields_the_builder_writes() raises:
    """The record of web_session_record.json, which the Rust writes and the
    TypeScript Authenticator accepts: name, hash, prefix, created_at,
    fresh_until and expires_at, for its random bytes at its `now`."""
    var doc = _read("web_session_record.json")
    var secret = TokenSecret.mint(_random(doc.get("random_hex").as_string()))
    assert_equal(secret.expose(), doc.get("token").as_string())
    var f = web_session_fields(secret, parse_rfc3339(doc.get("now").as_string()))
    var r = doc.get("record")
    assert_equal(f.name, r.get("name").as_string())
    assert_equal(f.hash, r.get("hash").as_string())
    assert_equal(f.prefix, r.get("prefix").as_string())
    assert_equal(f.created_at, r.get("created_at").as_string())
    assert_equal(f.fresh_until, r.get("fresh_until").as_string())
    assert_equal(f.expires_at, r.get("expires_at").as_string())


def main() raises:
    test_every_vector_is_what_tokens_ts_makes_of_its_bytes()
    test_the_web_session_row_has_the_fields_the_builder_writes()
    print("test_token_vectors: ALL PASS")
