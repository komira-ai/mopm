# =============================================================================
# test_version.mojo: the version grammar and order, the cases of the Rust
# crate's service/lambda/core/src/version.rs (`mod tests`), which are those of
# service/api/test/version.test.ts.
#
# Every accepted and refused spelling of the TypeScript list; the length
# bound at 128 and 129 bytes; one spelling per version; the order across
# digit counts (9 and 10, 99 and 100, twenty-digit numbers) in both
# directions; and the refusal of comparing a string that is not a version,
# with the error's code, status, message and detail.
# =============================================================================

from std.collections import Optional
from std.testing import assert_equal, assert_false, assert_raises, assert_true

from mopm_registry_core import (
    ErrorCode,
    MAX_VERSION_LENGTH,
    ParsedVersion,
    canonical_version,
    compare_versions,
    invalid_version,
    is_valid_version,
    parse_version,
    versions_equivalent,
)


def _rep(s: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += s
    return out^


def _some(o: Optional[ParsedVersion]) -> Bool:
    if o:
        return True
    return False


def _some_string(o: Optional[String]) -> Bool:
    if o:
        return True
    return False


def _accepted() -> List[String]:
    var v = List[String]()
    v.append(String("0.0.0"))
    v.append(String("1.0.0"))
    v.append(String("0.4.0"))
    v.append(String("10.20.30"))
    v.append(String("1.10.100"))
    v.append(String("99999999999999999999.0.1"))
    return v^


def _refused() -> List[String]:
    var v = List[String]()
    v.append(String(""))
    v.append(String("0"))
    v.append(String("1"))
    v.append(String("1.0"))
    v.append(String("1.2.3.4"))
    v.append(String("1.0.0.0"))
    v.append(String("1."))
    v.append(String(".1"))
    v.append(String("1..0"))
    v.append(String("1.0."))
    v.append(String("1.0rc1"))
    v.append(String("1.0.0rc1"))
    v.append(String("1.0.0-rc.1"))
    v.append(String("1.0.0-rc1"))
    v.append(String("1.0a1"))
    v.append(String("1.0.0a1"))
    v.append(String("1.0.0b2"))
    v.append(String("1.0.0dev"))
    v.append(String("1.0.0.dev1"))
    v.append(String("1.0.0.post1"))
    v.append(String("1.0.0+local"))
    v.append(String("1!2.0.0"))
    v.append(String("dev"))
    v.append(String("v1.0.0"))
    v.append(String("1.0.x"))
    v.append(String("1.0.0A1"))
    v.append(String("01.0.0"))
    v.append(String("1.00.0"))
    v.append(String("1.0.00"))
    v.append(String(" 1.0.0"))
    v.append(String("1.0.0 "))
    v.append(String("1.0.0\n"))
    # An Arabic-Indic digit (U+0663) is not an ASCII digit.
    v.append(String("1.0.") + chr(0x663))
    return v^


def test_accepts_exactly_three_plain_numbers() raises:
    var a = _accepted()
    for i in range(len(a)):
        assert_true(is_valid_version(a[i]), a[i])
        var p = parse_version(a[i])
        assert_true(_some(p), a[i])
        assert_equal(p.value().canonical, a[i])


def test_refuses_every_other_spelling_with_invalid_version() raises:
    """Each refused spelling: not valid, no parse, and the error the caller
    answers with is `invalid_version` (400) with the Rust's message and
    detail; the raising functions raise that error's text."""
    var r = _refused()
    for i in range(len(r)):
        var v = r[i].copy()
        assert_false(is_valid_version(v), v)
        assert_false(_some(parse_version(v)), v)
        var err = invalid_version(v)
        assert_true(err.code == ErrorCode.INVALID_VERSION, v)
        assert_equal(err.status(), 400)
        assert_equal(err.message, String("'") + v + "' is not a valid version.")
        var detail = err.detail.get("version")
        assert_true(_some_string(detail), v)
        assert_equal(detail.value(), v)
        var raised = String()
        try:
            _ = canonical_version(v)
        except e:
            raised = String(e)
        assert_equal(raised, String("invalid_version: '") + v + "' is not a valid version.")


def test_refuses_a_version_over_the_length_limit() raises:
    """128 bytes pass, 129 do not."""
    assert_false(is_valid_version(String("1.0.") + _rep("9", 200)))
    var at = String("1.0.") + _rep("9", MAX_VERSION_LENGTH - 4)
    assert_equal(at.byte_length(), MAX_VERSION_LENGTH)
    assert_true(is_valid_version(at))
    assert_false(is_valid_version(at + "9"))


def test_a_version_has_one_spelling() raises:
    assert_equal(canonical_version("1.2.3"), "1.2.3")
    with assert_raises(contains="invalid_version: '1.2' is not a valid version."):
        _ = canonical_version("1.2")


def test_orders_numerically_by_major_minor_patch() raises:
    """Each pair in both directions, and equivalence exactly when equal."""
    var a = List[String]()
    var b = List[String]()
    var want = List[Int]()
    a.append(String("1.0.0"))
    b.append(String("1.0.0"))
    want.append(0)
    a.append(String("1.0.0"))
    b.append(String("1.0.1"))
    want.append(-1)
    a.append(String("1.9.0"))
    b.append(String("1.10.0"))
    want.append(-1)
    a.append(String("1.0.9"))
    b.append(String("1.0.10"))
    want.append(-1)
    a.append(String("2.0.0"))
    b.append(String("1.99.99"))
    want.append(1)
    a.append(String("99999999999999999999.0.0"))
    b.append(String("99999999999999999998.0.0"))
    want.append(1)
    for i in range(len(a)):
        assert_equal(compare_versions(a[i], b[i]), want[i], a[i] + " " + b[i])
        assert_equal(compare_versions(b[i], a[i]), -want[i], b[i] + " " + a[i])
        assert_equal(versions_equivalent(a[i], b[i]), want[i] == 0)


def test_comparing_an_invalid_version_is_an_error() raises:
    """Either side; the error names the side that is not a version."""
    with assert_raises(contains="invalid_version: '1.0' is not a valid version."):
        _ = compare_versions("1.0", "1.0.0")
    with assert_raises(contains="invalid_version: 'x' is not a valid version."):
        _ = compare_versions("1.0.0", "x")
    with assert_raises(contains="invalid_version: 'x' is not a valid version."):
        _ = versions_equivalent("x", "1.0.0")


def _sign(x: Int) -> Int:
    if x < 0:
        return -1
    if x > 0:
        return 1
    return 0


def test_the_order_agrees_with_comparing_the_three_integers() raises:
    """Every pair of a grid that crosses digit counts (9 and 10, 99 and
    100)."""
    var third = List[Int]()
    third.append(0)
    third.append(1)
    third.append(9)
    third.append(10)
    third.append(11)
    third.append(100)
    var xs = List[Int]()
    for a in range(4):
        for b in range(12):
            for k in range(len(third)):
                xs.append(a * 1_000_000 + b * 1_000 + third[k])
    for i in range(len(xs)):
        var x = xs[i]
        var tx = String(x // 1_000_000) + "." + String((x // 1_000) % 1_000) + "." + String(x % 1_000)
        for j in range(len(xs)):
            var y = xs[j]
            var ty = String(y // 1_000_000) + "." + String((y // 1_000) % 1_000) + "." + String(y % 1_000)
            assert_equal(compare_versions(tx, ty), _sign(x - y), tx + " " + ty)


def main() raises:
    test_accepts_exactly_three_plain_numbers()
    test_refuses_every_other_spelling_with_invalid_version()
    test_refuses_a_version_over_the_length_limit()
    test_a_version_has_one_spelling()
    test_orders_numerically_by_major_minor_patch()
    test_comparing_an_invalid_version_is_an_error()
    test_the_order_agrees_with_comparing_the_three_integers()
    print("test_version: ALL PASS")
