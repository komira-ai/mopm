# =============================================================================
# return_to.mojo: where a web login sends the browser back to.
#
# The port of service/lambda/core/src/return_to.rs (`return_to` of
# `GET /api/v2/auth/web/start`; appendix C.1 of
# docs/design/mopm-dev-appendix.md, with docs/design/tutorial-sign-in.md
# section 1's fallback).
#
# The value is the query parameter as the HTTP layer decoded it, once. It is
# kept only when it is a path of a page of the site: it starts with `/` but
# not `//` or `/\`, holds no control character (Unicode's `Cc`: U+0000 to
# U+001F and U+007F to U+009F) and no backslash, is at most `RETURN_TO_MAX`
# characters (Unicode scalar values), and is one of these routes:
#
#   - `/` and `/search` (no query string, no fragment);
#   - `/packages/<namespace>/<name>`, `/packages/<namespace>/<name>/versions`
#     and `/packages/<namespace>/<name>/<version>`, the app routes of
#     site/src/routes.ts (`parseRoute`): a namespace, a canonical name and a
#     version as that file spells them;
#   - `/docs`, `/docs/`, `/docs/<slug>` and `/docs/<slug>/`, the pages the
#     site's edge router serves;
#   - `/tutorial` and `/tutorial/<lesson>`, the lesson
#     `^[a-z0-9]+(-[a-z0-9]+)*$`; `/tutorial/` and `/tutorial/<lesson>/` are
#     the 404 page and fall back.
#
# Anything else becomes `RETURN_TO_FALLBACK`. A `%` is in no route (a valid
# segment needs no encoding), so a value that is still encoded (`/%2F%2Fx`)
# falls back too and is never decoded a second time. Every route is ASCII,
# so any other character falls back as well.
# =============================================================================

from .version import is_valid_version

comptime RETURN_TO_FALLBACK = "/tutorial"
"""What any value outside the grammar becomes."""

comptime RETURN_TO_MAX = 256
"""The most characters a kept value has."""

comptime _VERSIONS_SEGMENT = "versions"
"""`routes.ts` VERSIONS_SEGMENT: the last segment of a package's full version
list."""

comptime _NAMESPACE_MAX = 39
"""`routes.ts` NAMESPACE_MAX."""

comptime _DOC_SLUG_MAX = 64
"""`routes.ts` DOC_SLUG's bound."""


def validate_return_to(value: String) -> String:
    """`value` when it is a path the login may return to, otherwise
    `RETURN_TO_FALLBACK`."""
    if _is_return_path(value):
        return value.copy()
    return String(RETURN_TO_FALLBACK)


def _is_lower(c: UInt8) -> Bool:
    return c >= 0x61 and c <= 0x7A


def _is_digit(c: UInt8) -> Bool:
    return c >= 0x30 and c <= 0x39


def _is_return_path(v: String) -> Bool:
    var b = v.as_bytes()
    var n = len(b)
    if n == 0 or b[0] != 0x2F:  # '/'
        return False
    if n > 1 and (b[1] == 0x2F or b[1] == 0x5C):  # '//' or '/\'
        return False
    var chars = 0
    for i in range(n):
        var c = b[i]
        if c < 0x20 or c == 0x7F or c == 0x5C:
            return False
        # U+0080..U+009F, the C1 controls, are 0xC2 0x80..0x9F in UTF-8.
        if c == 0xC2 and i + 1 < n and b[i + 1] >= 0x80 and b[i + 1] <= 0x9F:
            return False
        # Count characters: every byte but a UTF-8 continuation byte starts one.
        if (c & 0xC0) != 0x80:
            chars += 1
    if chars > RETURN_TO_MAX:
        return False
    return _is_site_route(v)


def _segments(v: String) -> List[String]:
    """The parts of `v` between its `/`s, after the leading one: `/a//b/` is
    `a`, ``, `b`, ``."""
    var b = v.as_bytes()
    var out = List[String]()
    var start = 1
    for i in range(1, len(b) + 1):
        if i == len(b) or b[i] == 0x2F:
            out.append(String(v[byte=start:i]))
            start = i + 1
    return out^


def _is_site_route(v: String) -> Bool:
    var p = _segments(v)
    var n = len(p)
    if n == 1:
        return (
            p[0] == ""
            or p[0] == "search"
            or p[0] == "tutorial"
            or p[0] == "docs"
        )
    if n == 2 and p[0] == "docs" and p[1] == "":
        return True
    if n == 2 and p[0] == "tutorial":
        return _is_hyphenated(p[1])
    if (n == 2 or (n == 3 and p[2] == "")) and p[0] == "docs":
        return _is_doc_slug(p[1])
    if n == 3 and p[0] == "packages":
        return _is_namespace(p[1]) and _is_canonical_name(p[2])
    if n == 4 and p[0] == "packages":
        return (
            _is_namespace(p[1])
            and _is_canonical_name(p[2])
            and (p[3] == _VERSIONS_SEGMENT or is_valid_version(p[3]))
        )
    return False


def _is_hyphenated(s: String) -> Bool:
    """`^[a-z0-9]+(-[a-z0-9]+)*$`: runs of lowercase letters and digits
    joined by single hyphens."""
    var b = s.as_bytes()
    var n = len(b)
    if n == 0:
        return False
    var run = 0
    for i in range(n):
        var c = b[i]
        if c == 0x2D:  # '-'
            if run == 0:
                return False
            run = 0
        elif _is_lower(c) or _is_digit(c):
            run += 1
        else:
            return False
    return run > 0


def _is_namespace(s: String) -> Bool:
    """`routes.ts` isNamespace."""
    return s.byte_length() <= _NAMESPACE_MAX and _is_hyphenated(s)


def _is_canonical_name(s: String) -> Bool:
    """`routes.ts` isCanonicalName: NAME (`^[a-z][a-z0-9_]{1,63}$`) and
    already normalised, which for a string NAME accepts means no run of two
    `_`."""
    var b = s.as_bytes()
    var n = len(b)
    if n < 2 or n > 64 or not _is_lower(b[0]):
        return False
    for i in range(n):
        var c = b[i]
        if not (_is_lower(c) or _is_digit(c) or c == 0x5F):
            return False
        if c == 0x5F and i > 0 and b[i - 1] == 0x5F:
            return False
    return True


def _is_doc_slug(s: String) -> Bool:
    """`routes.ts` DOC_SLUG: `^[a-z0-9-]{1,64}$`."""
    var b = s.as_bytes()
    var n = len(b)
    if n < 1 or n > _DOC_SLUG_MAX:
        return False
    for i in range(n):
        var c = b[i]
        if not (_is_lower(c) or _is_digit(c) or c == 0x2D):
            return False
    return True
