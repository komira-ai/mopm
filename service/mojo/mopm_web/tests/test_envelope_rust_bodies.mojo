# =============================================================================
# test_envelope_rust_bodies.mojo: the error bodies the Rust crate's own tests
# hold (service/lambda/web/src/envelope.rs, `mod tests`), byte for byte.
#
# Each test gives `error_body` the code and the two texts the Rust
# `error_response` renders for that error, and expects the exact body the Rust
# test expects: the members `code`, `message`, `hint` in that order inside
# `error`, compact, with no newline at the end.
# =============================================================================

from std.testing import assert_equal

from mopm_web import error_body


def test_session_required_is_the_rust_body() raises:
    assert_equal(
        error_body(
            "session_required",
            "You are not signed in to the website.",
            "Sign in with GitHub, then try again.",
        ),
        '{"error":{"code":"session_required","message":"You are not signed in to the website.","hint":"Sign in with GitHub, then try again."}}',
    )


def test_route_not_found_is_the_rust_body() raises:
    assert_equal(
        error_body(
            "route_not_found",
            "There is no such operation.",
            "Check the request against the API documentation; update mopm if it is old.",
        ),
        '{"error":{"code":"route_not_found","message":"There is no such operation.","hint":"Check the request against the API documentation; update mopm if it is old."}}',
    )


def test_csrf_failed_is_the_rust_body() raises:
    assert_equal(
        error_body(
            "csrf_failed",
            "The request did not come from a page of the website.",
            "Reload the page and try again.",
        ),
        '{"error":{"code":"csrf_failed","message":"The request did not come from a page of the website.","hint":"Reload the page and try again."}}',
    )


def test_an_authorization_header_refusal_is_the_rust_body() raises:
    """The message carries an apostrophe, which JSON leaves as it is."""
    assert_equal(
        error_body(
            "invalid_request",
            "The request is not valid: the website's routes take no Authorization header.",
            "Check the request against the API documentation; update mopm if it is old.",
        ),
        '{"error":{"code":"invalid_request","message":"The request is not valid: the website\'s routes take no Authorization header.","hint":"Check the request against the API documentation; update mopm if it is old."}}',
    )


def test_tutorial_unavailable_is_the_rust_body() raises:
    assert_equal(
        error_body(
            "tutorial_unavailable",
            "The sandbox service did not answer.",
            "Wait 30 seconds and try again; the Retry-After header says how long.",
        ),
        '{"error":{"code":"tutorial_unavailable","message":"The sandbox service did not answer.","hint":"Wait 30 seconds and try again; the Retry-After header says how long."}}',
    )


def test_internal_error_is_the_rust_body() raises:
    assert_equal(
        error_body(
            "internal_error",
            "Something went wrong on our side.",
            "Try again; report the request id if it persists.",
        ),
        '{"error":{"code":"internal_error","message":"Something went wrong on our side.","hint":"Try again; report the request id if it persists."}}',
    )


def main() raises:
    test_session_required_is_the_rust_body()
    test_route_not_found_is_the_rust_body()
    test_csrf_failed_is_the_rust_body()
    test_an_authorization_header_refusal_is_the_rust_body()
    test_tutorial_unavailable_is_the_rust_body()
    test_internal_error_is_the_rust_body()
    print("test_envelope_rust_bodies: ALL PASS")
