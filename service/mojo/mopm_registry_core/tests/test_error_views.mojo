# =============================================================================
# test_error_views.mojo: `render` and the answers the routes give for an
# error, the cases of the Rust crate's service/lambda/core/src/error_tests.rs
# ("render and the views").
#
# `render` fills word placeholders and nothing else (an empty `{}`, a space,
# an unclosed brace, doubled braces, a lone `}`), leaves a missing value
# empty, does not scan a substituted value again, and keeps UTF-8 whole. The
# publish view renders the publish table and carries `Retry-After`; a code
# that table lacks is `internal_error`. The read and auth view takes the read
# table, then the auth one, never carries `Retry-After`, and answers a code
# in neither as `internal_error`. The `internal_error` texts the two
# fallbacks write are the tables' own.
# =============================================================================

from std.collections import Optional
from std.testing import assert_equal, assert_false, assert_true

from mopm_registry_core import (
    Detail,
    ErrorCode,
    ErrorView,
    RegistryError,
    auth_catalogue,
    internal_error_view,
    invalid_request,
    oidc_invalid,
    publish_error_view,
    publish_template,
    read_auth_error_view,
    read_auth_template,
    read_catalogue,
    render,
    version_exists,
    version_not_found,
)


def _detail(names: List[String], values: List[String]) -> Detail:
    var d = Detail()
    for i in range(len(names)):
        d.set(names[i], values[i])
    return d^


def _one(name: String, value: String) -> Detail:
    var d = Detail()
    d.set(name, value)
    return d^


def _no_retry(v: ErrorView) -> Bool:
    if v.retry_after:
        return False
    return True


def _assert_internal(v: ErrorView) raises:
    assert_equal(v.status, 500)
    assert_equal(v.body.code, "internal_error")
    assert_equal(v.body.message, "Something went wrong on our side.")
    assert_equal(v.body.hint, "Try again; report the request id if it persists.")
    assert_true(_no_retry(v))


def test_render_fills_word_placeholders_and_nothing_else() raises:
    var names = List[String]()
    var values = List[String]()
    names.append(String("name"))
    values.append(String("p"))
    names.append(String("version"))
    values.append(String("1.0.0"))
    names.append(String("a_1"))
    values.append(String("x"))
    var d = _detail(names, values)
    assert_equal(render("'{name}' {version}", d), "'p' 1.0.0")
    assert_equal(render("{a_1}{a_1}", d), "xx")
    assert_equal(render("{missing}.", d), ".", "a value that is not there is nothing")
    assert_equal(render("{}", d), "{}")
    assert_equal(render("{a b}", d), "{a b}")
    assert_equal(render("{name", d), "{name")
    assert_equal(render("{{name}}", d), "{p}")
    assert_equal(render("}{", d), "}{")
    assert_equal(render("no braces", d), "no braces")
    assert_equal(render("", d), "")


def test_a_substituted_value_is_not_scanned_again() raises:
    var names = List[String]()
    var values = List[String]()
    names.append(String("detail"))
    values.append(String("{name}"))
    names.append(String("name"))
    values.append(String("NO"))
    var d = _detail(names, values)
    assert_equal(render("The request is not valid: {detail}.", d), "The request is not valid: {name}.")


def test_render_is_utf8_safe() raises:
    var d = _one("name", String("é") + chr(0x1F600))
    assert_equal(render("é{name}é", d), String("éé") + chr(0x1F600) + "é")


def test_the_publish_view_renders_the_publish_table() raises:
    var v = publish_error_view(version_exists("p", "1.0.0", "abc"))
    assert_equal(v.status, 409)
    assert_equal(v.body.code, "version_exists")
    assert_equal(v.body.message, "'p' 1.0.0 already exists (sha256 abc); versions are immutable.")
    assert_equal(v.body.hint, "Publish a new version.")
    assert_true(_no_retry(v))


def test_the_publish_view_carries_retry_after_and_fills_the_hint_with_it() raises:
    var e = RegistryError(ErrorCode.RATE_LIMITED, "x", _one("retry_after", "30"))
    e.retry_after = Optional[UInt64](30)
    var v = publish_error_view(e)
    assert_equal(v.status, 429)
    assert_equal(v.body.message, "Too many requests.")
    assert_equal(v.body.hint, "Wait 30 seconds; the Retry-After header says how long.")
    assert_false(_no_retry(v))
    assert_equal(v.retry_after.value(), UInt64(30))


def test_a_code_the_publish_table_lacks_is_internal_error_there() raises:
    """`stale_session` is an auth-route code; the publish routes answer 500
    for it, with no detail and no `Retry-After` even when the error has
    one."""
    var e = RegistryError(ErrorCode.STALE_SESSION, "x", Detail())
    e.retry_after = Optional[UInt64](5)
    _assert_internal(publish_error_view(e))
    _assert_internal(internal_error_view())


def test_the_read_and_auth_view_uses_the_read_table_then_the_auth_one() raises:
    var v = read_auth_error_view(RegistryError(ErrorCode.STALE_SESSION, "x", Detail()))
    assert_equal(v.status, 401)
    assert_equal(v.body.code, "stale_session")
    assert_equal(v.body.message, "This action needs a login from the last 15 minutes.")
    var expired = RegistryError(ErrorCode.TOKEN_EXPIRED, "x", _one("expires_at", "2026-10-13T00:00:00Z"))
    assert_equal(read_auth_error_view(expired).body.message, "The token expired at 2026-10-13T00:00:00Z.")
    assert_equal(read_auth_error_view(version_not_found("p", "1.0.0")).body.message, "'p' has no version '1.0.0'.")
    # A code only the publish table knows is internal_error here.
    _assert_internal(read_auth_error_view(RegistryError(ErrorCode.UPLOAD_USED, "x", _one("upload_id", "u"))))
    # And one in no table at all.
    _assert_internal(read_auth_error_view(RegistryError(ErrorCode.NAME_TAKEN, "x", Detail())))


def test_the_read_and_auth_view_never_carries_retry_after() raises:
    """The read and auth routes have no `Retry-After`, as the Rust's view
    sets none, whatever the error holds."""
    var e = RegistryError(ErrorCode.UNAVAILABLE, "x", Detail())
    e.retry_after = Optional[UInt64](30)
    var v = read_auth_error_view(e)
    assert_equal(v.status, 503)
    assert_true(_no_retry(v))


def test_the_constructors_render_through_the_views() raises:
    assert_equal(read_auth_error_view(oidc_invalid("bad aud")).body.message, "The CI identity token was rejected: bad aud.")
    var v = publish_error_view(invalid_request("cursor is not recognised"))
    assert_equal(v.status, 400)
    assert_equal(v.body.message, "The request is not valid: cursor is not recognised.")


def test_the_internal_error_fallbacks_are_the_tables_texts() raises:
    """The two fallbacks write the `internal_error` texts themselves; they
    are the publish table's and the read table's entry, so a table changed
    alone fails here."""
    var p = publish_template(ErrorCode.INTERNAL_ERROR)
    var r = read_auth_template(ErrorCode.INTERNAL_ERROR)
    var view = internal_error_view()
    assert_equal(p.value().message, view.body.message)
    assert_equal(p.value().hint, view.body.hint)
    assert_equal(r.value().message, view.body.message)
    assert_equal(r.value().hint, view.body.hint)


def test_the_auth_table_shares_the_read_tables_invalid_version() raises:
    """`AUTH_CATALOGUE`'s `invalid_version` is the read one's, and the read
    table answers first."""
    var read = read_catalogue()
    var auth = auth_catalogue()
    assert_true(read[2].code == ErrorCode.INVALID_VERSION)
    assert_true(auth[0].code == ErrorCode.INVALID_VERSION)
    assert_equal(read[2].template.message, auth[0].template.message)
    assert_equal(read[2].template.hint, auth[0].template.hint)
    var v = read_auth_error_view(RegistryError(ErrorCode.INVALID_VERSION, "x", _one("version", "1.0")))
    assert_equal(v.body.message, "'1.0' is not a valid version.")


def main() raises:
    test_render_fills_word_placeholders_and_nothing_else()
    test_a_substituted_value_is_not_scanned_again()
    test_render_is_utf8_safe()
    test_the_publish_view_renders_the_publish_table()
    test_the_publish_view_carries_retry_after_and_fills_the_hint_with_it()
    test_a_code_the_publish_table_lacks_is_internal_error_there()
    test_the_read_and_auth_view_uses_the_read_table_then_the_auth_one()
    test_the_read_and_auth_view_never_carries_retry_after()
    test_the_constructors_render_through_the_views()
    test_the_internal_error_fallbacks_are_the_tables_texts()
    test_the_auth_table_shares_the_read_tables_invalid_version()
    print("test_error_views: ALL PASS")
