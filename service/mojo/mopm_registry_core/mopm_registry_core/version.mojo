# =============================================================================
# version.mojo: the version grammar and order.
#
# The port of service/lambda/core/src/version.rs. A version is
# `MAJOR.MINOR.PATCH`: exactly three decimal numbers of ASCII digits separated
# by dots, no leading zeros (`0` itself is a number), nothing else, at most
# `MAX_VERSION_LENGTH` bytes (`Version` in spec/api/openapi.yaml; the bound is
# the registry's, since the sort key is stored in DynamoDB). There is one
# spelling of a version, so equality is string equality. Versions are ordered
# numerically by major, then minor, then patch, at any number of digits.
#
# Every refusal is `invalid_version` ("'<input>' is not a valid version.",
# error.mojo). `parse_version` answers with an empty `Optional` and the caller
# makes that error with `invalid_version(input)`; the functions that return a
# value raise an `Error` whose text is the error as it writes,
# `invalid_version: '<input>' is not a valid version.`.
# =============================================================================

from std.collections import Optional

from .error import invalid_version

comptime MAX_VERSION_LENGTH = 128
"""The most bytes a version has."""


@fieldwise_init
struct ParsedVersion(Copyable, Movable):
    """A version that passed the grammar: its three numbers, as their
    digits, and the version itself (its one spelling)."""

    var major: String
    var minor: String
    var patch: String
    var canonical: String

    def compare(self, other: ParsedVersion) -> Int:
        """-1, 0 or 1 as `self` is lower than, equal to or higher than
        `other`: numerically by major, then minor, then patch."""
        var c = _compare_numbers(self.major, other.major)
        if c != 0:
            return c
        c = _compare_numbers(self.minor, other.minor)
        if c != 0:
            return c
        return _compare_numbers(self.patch, other.patch)


def _compare_numbers(a: String, b: String) -> Int:
    """Numeric order of two numbers without leading zeros: a longer one is a
    larger one, and of equal lengths the digits decide."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    if len(x) != len(y):
        return -1 if len(x) < len(y) else 1
    for i in range(len(x)):
        if x[i] != y[i]:
            return -1 if x[i] < y[i] else 1
    return 0


def _is_number(b: Span[UInt8, _], start: Int, end: Int) -> Bool:
    """Whether `b[start:end]` is a number: one or more ASCII digits, and `0`
    or no leading zero."""
    if end <= start:
        return False
    for i in range(start, end):
        if b[i] < 0x30 or b[i] > 0x39:
            return False
    return end - start == 1 or b[start] != 0x30


def parse_version(input: String) -> Optional[ParsedVersion]:
    """`input` as a version, or nothing when it is not in the grammar."""
    var b = input.as_bytes()
    var n = len(b)
    if n > MAX_VERSION_LENGTH:
        return Optional[ParsedVersion]()
    var first = -1
    var second = -1
    for i in range(n):
        if b[i] == 0x2E:  # '.'
            if first < 0:
                first = i
            elif second < 0:
                second = i
            else:
                # A fourth part.
                return Optional[ParsedVersion]()
    if second < 0:
        return Optional[ParsedVersion]()
    if not (_is_number(b, 0, first) and _is_number(b, first + 1, second) and _is_number(b, second + 1, n)):
        return Optional[ParsedVersion]()
    return Optional[ParsedVersion](
        ParsedVersion(
            String(input[byte=0:first]),
            String(input[byte = first + 1 : second]),
            String(input[byte = second + 1 : n]),
            input.copy(),
        )
    )


def _parsed_or_raise(input: String) raises -> ParsedVersion:
    var v = parse_version(input)
    if not v:
        var text = String()
        invalid_version(input).write_to(text)
        raise Error(text)
    return v.take()


def is_valid_version(s: String) -> Bool:
    """Whether `s` is a version."""
    if parse_version(s):
        return True
    return False


def canonical_version(s: String) raises -> String:
    """The key a version is stored under (its only spelling). Raises
    `invalid_version` when `s` is not one."""
    return _parsed_or_raise(s).canonical.copy()


def compare_versions(a: String, b: String) raises -> Int:
    """-1, 0 or 1 as `a` is lower than, equal to or higher than `b`. Raises
    `invalid_version` for the first of the two that is not a version."""
    var x = _parsed_or_raise(a)
    var y = _parsed_or_raise(b)
    return x.compare(y)


def versions_equivalent(a: String, b: String) raises -> Bool:
    """Whether `a` and `b` are the same version. Raises as
    `compare_versions` does."""
    return compare_versions(a, b) == 0
