# =============================================================================
# test_envelope_contract.mojo: every error body of the website's contract
# examples is the body `error_body` writes for its code, message and hint.
#
# The examples are tests/contract/api-v2/web-auth.json and
# tutorial-sandbox.json (staged at their path in the repository by BUCK's
# `test_data`), the files the Rust crate's contract tests and the TypeScript
# tests read. An example's body is compact JSON once written back with
# komira's `json` (members in their order, nothing added), so equality here
# (for each example the contract accepts: a case with `expect` is one it refuses)
# also means the body has no member but `error`, and `error` none but `code`,
# `message` and `hint`, in that order.
# =============================================================================

from std.testing import assert_equal, assert_true

from json import JsonValue, parse_json_value

from mopm_web import error_body

comptime CONTRACT = "tests/contract/api-v2/"


def _cases(name: String) raises -> JsonValue:
    var text = String()
    with open(String(CONTRACT) + name, "r") as f:
        text = f.read()
    # An empty read would make every comparison below vacuous.
    assert_true(text.byte_length() > 0, String("contract file is empty: ") + name)
    return parse_json_value(text).get("cases")


def _check_error_bodies(name: String) raises -> Int:
    """Compares every error body of `name` with `error_body`; returns how many
    it compared."""
    var cases = _cases(name)
    var compared = 0
    for i in range(cases.array_len()):
        var example = cases.element_at(i)
        # A case with `expect` is an answer the contract check must refuse, not an answer a function gives.
        if example.has("expect"):
            continue
        var response = example.get("response")
        if not response.has("body"):
            continue
        var body = response.get("body")
        if not body.is_object() or not body.has("error"):
            continue
        var err = body.get("error")
        assert_equal(
            error_body(
                err.get("code").as_string(),
                err.get("message").as_string(),
                err.get("hint").as_string(),
            ),
            body.serialize(),
            String(name) + ": " + example.get("name").as_string(),
        )
        compared += 1
    return compared


def test_the_web_auth_error_bodies() raises:
    """`session_required`, `csrf_failed` and the Authorization refusal of the
    session routes."""
    assert_true(_check_error_bodies("web-auth.json") > 0, "web-auth.json has no error body")


def test_the_tutorial_sandbox_error_bodies() raises:
    """The sandbox route's refusals, `tutorial_unavailable` included."""
    assert_true(_check_error_bodies("tutorial-sandbox.json") > 0, "tutorial-sandbox.json has no error body")


def main() raises:
    test_the_web_auth_error_bodies()
    test_the_tutorial_sandbox_error_bodies()
    print("test_envelope_contract: ALL PASS")
