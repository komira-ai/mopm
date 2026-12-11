# =============================================================================
# test_error_codes.mojo: the error codes, their statuses and texts, and the
# error value and its constructors; the cases of the Rust crate's
# service/lambda/core/src/error_tests.rs that read no file.
#
# The status of every code against the TypeScript registry's own tables
# (`HTTP_STATUS` of errors.ts, `AUTH_HTTP_STATUS` of auth/errors.ts, and the
# publish table's statuses), and every other code being one of the three of
# the v2 API only; each code read back from its text, and unknown text (other
# case, empty) read as no code; what an error writes; and the message and
# detail each constructor makes. The texts against the specification's
# tables and the contract fixtures are test_error_catalogue.mojo.
# =============================================================================

from std.collections import Optional
from std.testing import assert_equal, assert_false, assert_true

from mopm_registry_core import (
    Detail,
    ErrorCode,
    RegistryError,
    already_owner,
    invalid_request,
    name_taken,
    oidc_invalid,
    owner_not_found,
    upload_invalid,
    version_exists,
    version_not_found,
)


def _is_some(o: Optional[ErrorCode]) -> Bool:
    if o:
        return True
    return False


def _written(e: RegistryError) -> String:
    var out = String()
    e.write_to(out)
    return out^


def _detail_of(e: RegistryError, name: String) raises -> String:
    var v = e.detail.get(name)
    assert_true(v.__bool__(), String("no detail ") + name)
    return v.value().copy()


struct _Row(Copyable, Movable):
    var text: String
    var status: Int

    def __init__(out self, text: String, status: Int):
        self.text = text.copy()
        self.status = status


def _typescript_statuses() -> List[_Row]:
    """`HTTP_STATUS` (errors.ts), `AUTH_HTTP_STATUS` (auth/errors.ts) and the
    publish table's statuses, as the Rust test lists them."""
    var t = List[_Row]()
    t.append(_Row("invalid_request", 400))
    t.append(_Row("invalid_name", 400))
    t.append(_Row("invalid_version", 400))
    t.append(_Row("version_exists", 409))
    t.append(_Row("version_not_found", 404))
    t.append(_Row("invalid_transition", 409))
    t.append(_Row("package_not_found", 404))
    t.append(_Row("name_taken", 409))
    t.append(_Row("owner_not_found", 404))
    t.append(_Row("already_owner", 409))
    t.append(_Row("internal_error", 500))
    t.append(_Row("unavailable", 503))
    t.append(_Row("route_not_found", 404))
    t.append(_Row("token_missing", 401))
    t.append(_Row("token_unknown", 401))
    t.append(_Row("token_expired", 401))
    t.append(_Row("token_revoked", 401))
    t.append(_Row("stale_session", 401))
    t.append(_Row("oidc_token_invalid", 401))
    t.append(_Row("scope_missing", 403))
    t.append(_Row("not_owner", 403))
    t.append(_Row("oidc_not_trusted", 403))
    t.append(_Row("device_code_unknown", 404))
    t.append(_Row("token_not_found", 404))
    t.append(_Row("upload_invalid", 400))
    t.append(_Row("publish_not_found", 404))
    t.append(_Row("upload_used", 409))
    t.append(_Row("payload_too_large", 413))
    t.append(_Row("limit_exceeded", 403))
    t.append(_Row("rate_limited", 429))
    t.append(_Row("read_only_mode", 503))
    return t^


def test_the_status_tables_of_the_typescript_registry() raises:
    """Each TypeScript code is a code here with the same status and text;
    every other code is one of the three of the v2 API only (their statuses
    against the v2 table are test_error_catalogue.mojo's); and every code is
    in exactly one of the two lists. Catches a status that drifted, a
    renamed code, and a code added here that the registry does not know."""
    var ts = _typescript_statuses()
    for i in range(len(ts)):
        var code = ErrorCode.parse(ts[i].text)
        assert_true(_is_some(code), String("no code ") + ts[i].text)
        assert_equal(code.value().status(), ts[i].status, ts[i].text)
        assert_equal(code.value().as_str(), ts[i].text)
    var v2_only = List[String]()
    var codes = ErrorCode.all_codes()
    for i in range(len(codes)):
        var text = codes[i].as_str()
        var in_ts = False
        for j in range(len(ts)):
            if ts[j].text == text:
                in_ts = True
        if not in_ts:
            v2_only.append(text)
    assert_equal(len(v2_only), 3)
    assert_equal(v2_only[0], "session_required")
    assert_equal(v2_only[1], "csrf_failed")
    assert_equal(v2_only[2], "tutorial_unavailable")
    assert_equal(len(ts) + len(v2_only), len(codes), "every code of the registry is in one list, and no other")


def test_the_website_codes_are_answered_with_their_own_statuses() raises:
    assert_equal(ErrorCode.SESSION_REQUIRED.status(), 401)
    assert_equal(ErrorCode.CSRF_FAILED.status(), 403)
    assert_equal(ErrorCode.TUTORIAL_UNAVAILABLE.status(), 503)


def test_codes_round_trip_through_their_text_and_unknown_text_is_no_code() raises:
    """Every code reads back from its text and writes its text; the three
    website codes by name; another case, the empty text and an unknown word
    are no code."""
    var codes = ErrorCode.all_codes()
    assert_equal(len(codes), 34)
    for i in range(len(codes)):
        var parsed = ErrorCode.parse(codes[i].as_str())
        assert_true(_is_some(parsed), codes[i].as_str())
        assert_true(parsed.value() == codes[i], codes[i].as_str())
        var written = String()
        codes[i].write_to(written)
        assert_equal(written, codes[i].as_str())
        for j in range(len(codes)):
            assert_equal(codes[i] == codes[j], i == j)
            assert_equal(codes[i] != codes[j], i != j)
    assert_true(ErrorCode.parse("session_required").value() == ErrorCode.SESSION_REQUIRED)
    assert_true(ErrorCode.parse("csrf_failed").value() == ErrorCode.CSRF_FAILED)
    assert_true(ErrorCode.parse("tutorial_unavailable").value() == ErrorCode.TUTORIAL_UNAVAILABLE)
    assert_false(_is_some(ErrorCode.parse("gone_fishing")))
    assert_false(_is_some(ErrorCode.parse("Invalid_Request")))
    assert_false(_is_some(ErrorCode.parse("")))
    assert_false(_is_some(ErrorCode.parse(" invalid_request")))


def test_the_error_writes_its_code_and_message() raises:
    assert_equal(_written(invalid_request("x")), "invalid_request: The request is not valid: x.")


def test_a_new_error_has_no_retry_after() raises:
    var e = RegistryError(ErrorCode.RATE_LIMITED, "x", Detail())
    assert_false(e.retry_after.__bool__())
    assert_equal(e.status(), 429)


def test_a_detail_holds_one_value_per_name() raises:
    """Setting a name again replaces its value, as the Rust map does; a name
    never set has none."""
    var d = Detail()
    d.set("name", "a")
    d.set("version", "1.0.0")
    d.set("name", "b")
    assert_equal(len(d), 2)
    assert_equal(d.get("name").value(), "b")
    assert_equal(d.get("version").value(), "1.0.0")
    assert_false(d.get("sha256").__bool__())


def test_the_constructors_make_the_typescript_messages_and_details() raises:
    var e = invalid_request("cursor is not recognised")
    assert_true(e.code == ErrorCode.INVALID_REQUEST)
    assert_equal(e.message, "The request is not valid: cursor is not recognised.")
    assert_equal(_detail_of(e, "detail"), "cursor is not recognised")
    e = upload_invalid("size differs")
    assert_true(e.code == ErrorCode.UPLOAD_INVALID)
    assert_equal(e.message, "The upload does not match what was declared: size differs.")
    assert_equal(_detail_of(e, "detail"), "size differs")
    e = oidc_invalid("bad aud")
    assert_true(e.code == ErrorCode.OIDC_TOKEN_INVALID)
    assert_equal(e.message, "The CI identity token was rejected: bad aud.")
    assert_equal(_detail_of(e, "detail"), "bad aud")
    e = version_exists("p", "1.0.0", "abc")
    assert_true(e.code == ErrorCode.VERSION_EXISTS)
    assert_equal(e.message, "'p' 1.0.0 already exists (sha256 abc); versions are immutable.")
    assert_equal(_detail_of(e, "name"), "p")
    assert_equal(_detail_of(e, "version"), "1.0.0")
    assert_equal(_detail_of(e, "sha256"), "abc")
    assert_equal(len(e.detail), 3)


def test_the_store_errors_have_the_typescript_messages_and_details() raises:
    var e = name_taken("p")
    assert_true(e.code == ErrorCode.NAME_TAKEN)
    assert_equal(e.message, "'p' is already taken.")
    assert_equal(e.status(), 409)
    assert_equal(_detail_of(e, "name"), "p")
    e = version_not_found("p", "1.0.0")
    assert_true(e.code == ErrorCode.VERSION_NOT_FOUND)
    assert_equal(e.message, "'p' has no version '1.0.0'.")
    assert_equal(e.status(), 404)
    assert_equal(_detail_of(e, "version"), "1.0.0")
    e = already_owner("octocat", "p")
    assert_true(e.code == ErrorCode.ALREADY_OWNER)
    assert_equal(e.message, "'octocat' already owns 'p'.")
    assert_equal(_detail_of(e, "name"), "p")
    assert_equal(len(e.detail), 1)
    e = owner_not_found("p")
    assert_true(e.code == ErrorCode.OWNER_NOT_FOUND)
    assert_equal(e.message, "That account is not an owner of the package.")
    assert_equal(e.status(), 404)
    assert_equal(_detail_of(e, "name"), "p")


def main() raises:
    test_the_status_tables_of_the_typescript_registry()
    test_the_website_codes_are_answered_with_their_own_statuses()
    test_codes_round_trip_through_their_text_and_unknown_text_is_no_code()
    test_the_error_writes_its_code_and_message()
    test_a_new_error_has_no_retry_after()
    test_a_detail_holds_one_value_per_name()
    test_the_constructors_make_the_typescript_messages_and_details()
    test_the_store_errors_have_the_typescript_messages_and_details()
    print("test_error_codes: ALL PASS")
