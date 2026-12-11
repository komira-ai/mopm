# =============================================================================
# test_return_to.mojo: where a web login may send the browser back to, the
# cases of the Rust crate's service/lambda/core/src/return_to.rs
# (`mod tests`).
#
# Every page route of the site is kept as it is; everything else becomes
# `/tutorial`: what is not a path, a protocol-relative or backslash start, a
# backslash anywhere, a control character (C0, DEL and C1), a value still
# percent-encoded, more than 256 characters, and each way a route can leave
# the grammar (a trailing slash, a query or fragment, a wrong case, a double
# hyphen or underscore, a version that is not one, a segment too many or too
# few). The bounds of the namespace (39), the name (64), the docs slug (64),
# the version (128) and the whole value (256) are each tried at the bound and
# one past it.
# =============================================================================

from std.testing import assert_equal

from mopm_registry_core import RETURN_TO_FALLBACK, RETURN_TO_MAX, validate_return_to


def _rep(s: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += s
    return out^


def _kept(v: String) raises:
    assert_equal(validate_return_to(v), v, String("should be kept: ") + v)


def _refused(v: String) raises:
    assert_equal(validate_return_to(v), String(RETURN_TO_FALLBACK), String("should fall back: ") + v)


def test_the_pages_of_the_site_are_kept() raises:
    _kept("/")
    _kept("/search")
    _kept("/tutorial")
    _kept("/tutorial/hello")
    _kept("/tutorial/hello-world-2")
    _kept("/tutorial/2")
    _kept("/docs")
    _kept("/docs/")
    _kept("/docs/why")
    _kept("/docs/getting-started/")
    _kept("/packages/komira-ai/http_client")
    _kept("/packages/komira-ai/http2_client")
    _kept("/packages/9lives/a1")
    _kept("/docs/step-2/")
    _kept("/docs/2")
    _kept("/packages/a/ab")
    _kept("/packages/komira-ai/http_client/1.0.0")
    _kept("/packages/komira-ai/http_client/10.20.300")
    _kept("/packages/komira-ai/http_client/versions")
    _kept("/packages/a/versions/versions")


def test_what_is_not_a_path_on_this_site_falls_back() raises:
    _refused("")
    _refused("x")
    _refused("tutorial")
    _refused("https://evil.example/")
    _refused("%2F%2Fx")
    _refused("javascript:alert(1)")


def test_a_protocol_relative_or_backslash_start_falls_back() raises:
    _refused("//x")
    _refused("//evil.example/tutorial")
    _refused("/\\x")
    _refused("/\\evil.example")
    _refused("///tutorial")


def test_a_backslash_anywhere_falls_back() raises:
    _refused("/tutorial\\hello")
    _refused("/tutorial/hello\\")


def test_a_control_character_falls_back() raises:
    """LF, CR, tab, NUL, DEL and U+0085 (a C1 control, two bytes in UTF-8)."""
    _refused("/tutorial\n")
    _refused("/tutorial/hel\rlo")
    _refused("/\t/x")
    _refused(String("/tutorial") + chr(0))
    _refused(String("/tutorial") + chr(0x7F))
    _refused(String("/tutorial") + chr(0x85))


def test_an_encoded_value_is_not_decoded_again() raises:
    _refused("/%2F%2Fx")
    _refused("/%2f%2fx")
    _refused("/tutorial/%68ello")
    _refused("/%5Cx")
    _refused("/packages/komira-ai/http%5Fclient")


def test_at_most_256_characters_are_kept() raises:
    var at_limit = String("/tutorial/") + _rep("a", RETURN_TO_MAX - 10)
    assert_equal(at_limit.byte_length(), 256)
    _kept(at_limit)
    var over = at_limit + "a"
    assert_equal(over.byte_length(), 257)
    _refused(over)


def test_a_route_outside_the_grammar_falls_back() raises:
    _refused("/account")
    _refused("/search/")
    _refused("/search?q=x")
    _refused("/tutorial/")
    _refused("/tutorial/hello/")
    _refused("/tutorial/hello/extra")
    _refused("/tutorial/Hello")
    _refused("/tutorial/-hello")
    _refused("/tutorial/hello-")
    _refused("/tutorial/hello--world")
    _refused("/tutorial/hello_world")
    _refused("/tutorial/hello#x")
    _refused("/tutorial/../x")
    _refused("/docs/a/b")
    _refused("/docs/Bad_Slug")
    _refused("/docs/../x")
    _refused("/docs//")
    _refused("/packages")
    _refused("/packages/")
    _refused("/packages/http_client")
    _refused("/packages/komira-ai")
    _refused("/packages/komira-ai/")
    _refused("/packages/komira-ai/http_client/")
    _refused("/packages/komira-ai/http_client/1.0")
    _refused("/packages/komira-ai/http_client/01.0.0")
    _refused("/packages/komira-ai/http_client/1.0.0/x")
    _refused("/packages/komira-ai/http_client/Versions")
    _refused("/packages/komira-ai/http_client/version")
    _refused("/packages/komira-ai/http_client/versions/")
    _refused("/packages/komira-ai/http_client/versions/1.0.0")
    _refused("/packages/komira-ai/Http_client/versions")
    _refused("/packages/Komira-AI/http_client/versions")
    _refused("/packages/Komira-AI/http_client")
    _refused("/packages/komira--ai/http_client")
    _refused("/packages/komira-ai/Http_client")
    _refused("/packages/komira-ai/http__client")
    _refused("/packages/komira-ai/http-client")
    _refused("/packages/komira-ai/1abc")
    _refused("/packages/komira-ai/a")


def test_the_namespace_slug_and_name_bounds() raises:
    var ns39 = _rep("a", 39)
    _kept(String("/packages/") + ns39 + "/ab")
    _refused(String("/packages/") + ns39 + "a/ab")
    var name64 = String("a") + _rep("b", 63)
    _kept(String("/packages/a/") + name64)
    _refused(String("/packages/a/") + name64 + "b")
    var slug64 = _rep("a", 64)
    _kept(String("/docs/") + slug64 + "/")
    _refused(String("/docs/") + slug64 + "a/")
    _refused("/docs//x")


def test_the_version_bound_is_the_registrys() raises:
    var long = String("1.0.") + _rep("1", 124)
    assert_equal(long.byte_length(), 128)
    _kept(String("/packages/a/ab/") + long)
    _refused(String("/packages/a/ab/") + long + "1")


def main() raises:
    test_the_pages_of_the_site_are_kept()
    test_what_is_not_a_path_on_this_site_falls_back()
    test_a_protocol_relative_or_backslash_start_falls_back()
    test_a_backslash_anywhere_falls_back()
    test_a_control_character_falls_back()
    test_an_encoded_value_is_not_decoded_again()
    test_at_most_256_characters_are_kept()
    test_a_route_outside_the_grammar_falls_back()
    test_the_namespace_slug_and_name_bounds()
    test_the_version_bound_is_the_registrys()
    print("test_return_to: ALL PASS")
