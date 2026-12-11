# =============================================================================
# test_return_to_routes.mojo: `return_to` against the site's own route
# vectors, the cases of the Rust crate's
# service/lambda/core/tests/return_to_routes.rs.
#
# The vectors are site/test/fixtures/routes.json (staged at its path in the
# repository by BUCK's `test_data`), which `parseRoute` and the site's edge
# router are tested against. A path is kept exactly when the edge router
# serves a page for it (the home page, the app shell, a docs page or a
# tutorial page), and every other vector, a redirect, a search or a pass to
# the bucket, falls back. A lesson id the build has no page for is kept, so
# the vectors name none.
# =============================================================================

from std.testing import assert_equal, assert_true

from json import JsonValue, parse_json_value

from mopm_registry_core import RETURN_TO_FALLBACK, validate_return_to

comptime ROUTES = "site/test/fixtures/routes.json"


def _vectors() raises -> JsonValue:
    var text = String()
    with open(String(ROUTES), "r") as f:
        text = f.read()
    # An empty read would make every comparison below vacuous.
    assert_true(text.byte_length() > 0, "routes.json is empty")
    return parse_json_value(text).get("vectors")


def _serves_a_page(edge: String) -> Bool:
    return (
        edge == "/index.html"
        or edge == "/app.html"
        or ((edge.startswith("/docs/") or edge.startswith("/tutorial/")) and edge.endswith("index.html"))
    )


def test_a_path_is_kept_exactly_when_the_site_serves_a_page_for_it() raises:
    """Every vector. Both outcomes occur, so neither half of the rule is
    vacuous. Catches a page route that falls back (a login that loses its
    way home) and a non-page that is kept (a redirect target or a file of
    the bucket)."""
    var vectors = _vectors()
    var kept = 0
    for i in range(vectors.array_len()):
        var v = vectors.element_at(i)
        var path = v.get("path").as_string()
        var edge = v.get("edge").as_string()
        var want = path.copy() if _serves_a_page(edge) else String(RETURN_TO_FALLBACK)
        assert_equal(validate_return_to(path), want, path + " (edge " + edge + ")")
        if want == path:
            kept += 1
    assert_true(kept > 0 and kept < vectors.array_len(), String(kept) + " of " + String(vectors.array_len()))


def test_the_tutorial_pages_the_vectors_serve_are_kept() raises:
    """The vectors the edge router serves from the tutorial are exactly
    `/tutorial` and `/tutorial/hello`, and both are kept."""
    var vectors = _vectors()
    var served = List[String]()
    for i in range(vectors.array_len()):
        var v = vectors.element_at(i)
        if v.get("edge").as_string().startswith("/tutorial/"):
            served.append(v.get("path").as_string())
    assert_equal(len(served), 2)
    assert_equal(served[0], "/tutorial")
    assert_equal(served[1], "/tutorial/hello")
    for i in range(len(served)):
        assert_equal(validate_return_to(served[i]), served[i])


def main() raises:
    test_a_path_is_kept_exactly_when_the_site_serves_a_page_for_it()
    test_the_tutorial_pages_the_vectors_serve_are_kept()
    print("test_return_to_routes: ALL PASS")
