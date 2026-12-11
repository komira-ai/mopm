# =============================================================================
# test_error_catalogue.mojo: the template tables against the files the
# TypeScript registry holds itself to, the cases of the Rust crate's
# service/lambda/core/src/error_tests.rs that read them.
#
# The files, staged at their path in the repository by BUCK's `test_data`:
#
#   - spec/api/openapi.yaml and openapi-v2.yaml, whose `x-mopm-errors` table
#     gives each code its status, message and hint (one line per code,
#     `  code: { status: N, message: "...", hint: "..." }`, read here as the
#     Rust reads it);
#   - tests/contract/api/errors.json, the contract fixtures' rendered errors
#     (`{"error": {"code", "message", "hint"}}` with the values filled).
#
# Every entry of the read, auth and publish tables has the v1 table's texts
# and its code the v1 status; every entry of the website table has the v2
# table's; every code either table lists has its status; and every rendered
# error of the fixtures is its template with values filled, for at least 25
# errors and five named codes. The comparison and the matcher each have a
# case that must fail, so neither passes vacuously.
# =============================================================================

from std.collections import Optional
from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from mopm_registry_core import (
    CatalogueEntry,
    ErrorCode,
    Template,
    auth_catalogue,
    publish_catalogue,
    publish_template,
    read_auth_template,
    read_catalogue,
    web_catalogue,
)


def _read(path: String) raises -> String:
    var text = String()
    with open(path, "r") as f:
        text = f.read()
    # An empty read would make every comparison below vacuous.
    assert_true(text.byte_length() > 0, String("file is empty: ") + path)
    return text^


# ---- the specification's table ---------------------------------------------


@fieldwise_init
struct SpecRow(Copyable, Movable):
    var code: String
    var status: Int
    var message: String
    var hint: String


def _is_word(s: String) -> Bool:
    var b = s.as_bytes()
    if len(b) == 0:
        return False
    for i in range(len(b)):
        var c = b[i]
        if not ((c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F):
            return False
    return True


def _string_end(s: String) -> Int:
    """The end (exclusive) of the JSON string literal that starts at byte 0,
    or -1."""
    var b = s.as_bytes()
    if len(b) == 0 or b[0] != 0x22:
        return -1
    var i = 1
    while i < len(b):
        if b[i] == 0x5C:
            i += 2
        elif b[i] == 0x22:
            return i + 1
        else:
            i += 1
    return -1


def _after(s: String, prefix: String) -> Optional[String]:
    """`s` without `prefix`, when it starts with it."""
    if not s.startswith(prefix):
        return Optional[String]()
    return Optional[String](String(s[byte = prefix.byte_length() :]))


def _spec_line(line: String) -> Optional[SpecRow]:
    """One line of the table, or nothing for a line that is not one."""
    var r0 = _after(line, "  ")
    if not r0:
        return Optional[SpecRow]()
    var rest = r0.value().copy()
    var colon = rest.find(":")
    if colon < 0:
        return Optional[SpecRow]()
    var code = String(rest[byte=0:colon])
    if not _is_word(code):
        return Optional[SpecRow]()
    var b = rest.as_bytes()
    var k = colon + 1
    while k < len(b) and b[k] == 0x20:
        k += 1
    var r1 = _after(String(rest[byte=k:]), "{ status: ")
    if not r1:
        return Optional[SpecRow]()
    rest = r1.value().copy()
    var comma = rest.find(",")
    if comma < 1:
        return Optional[SpecRow]()
    var status = 0
    var digits = rest.as_bytes()
    for i in range(comma):
        if digits[i] < 0x30 or digits[i] > 0x39:
            return Optional[SpecRow]()
        status = status * 10 + Int(digits[i] - 0x30)
    var r2 = _after(String(rest[byte=comma:]), ", message: ")
    if not r2:
        return Optional[SpecRow]()
    rest = r2.value().copy()
    var end = _string_end(rest)
    if end < 0:
        return Optional[SpecRow]()
    var message = String()
    try:
        message = parse_json_value(String(rest[byte=0:end])).as_string()
    except:
        return Optional[SpecRow]()
    var r3 = _after(String(rest[byte=end:]), ", hint: ")
    if not r3:
        return Optional[SpecRow]()
    rest = r3.value().copy()
    end = _string_end(rest)
    if end < 0:
        return Optional[SpecRow]()
    var hint = String()
    try:
        hint = parse_json_value(String(rest[byte=0:end])).as_string()
    except:
        return Optional[SpecRow]()
    var tail = String(rest[byte=end:])
    if String(tail.strip()) != "}":
        return Optional[SpecRow]()
    return Optional[SpecRow](SpecRow(code, status, message, hint))


def _spec_table(path: String) raises -> List[SpecRow]:
    """Every table line after `x-mopm-errors:`, as the Rust's `spec_table`
    reads them (lines that are not table lines are skipped)."""
    var text = _read(path)
    var at = text.find("\nx-mopm-errors:")
    assert_true(at >= 0, String("the spec has no table: ") + path)
    var b = text.as_bytes()
    var i = at + 1
    # Skip the `x-mopm-errors:` line itself.
    while i < len(b) and b[i] != 0x0A:
        i += 1
    var rows = List[SpecRow]()
    var start = i + 1
    for j in range(start, len(b) + 1):
        if j == len(b) or b[j] == 0x0A:
            if j > start:
                var row = _spec_line(String(text[byte=start:j]))
                if row:
                    rows.append(row.value().copy())
            start = j + 1
    return rows^


def _find(rows: List[SpecRow], code: String) -> Int:
    for i in range(len(rows)):
        if rows[i].code == code:
            return i
    return -1


def _web_problems(spec: List[SpecRow]) -> List[String]:
    """What differs between the website table and a spec's table: a code
    the spec lacks, or one whose status, message or hint is not the
    table's. Empty when they agree."""
    var problems = List[String]()
    var web = web_catalogue()
    for i in range(len(web)):
        var code = web[i].code.as_str()
        var at = _find(spec, code)
        if at < 0:
            problems.append(String("web ") + code + ": the spec lacks it")
            continue
        var status = web[i].code.status()
        if status != spec[at].status:
            problems.append(String("web ") + code + " status: " + String(status) + " != " + String(spec[at].status))
        if web[i].template.message != spec[at].message:
            problems.append(String("web ") + code + " message: " + web[i].template.message + " != " + spec[at].message)
        if web[i].template.hint != spec[at].hint:
            problems.append(String("web ") + code + " hint: " + web[i].template.hint + " != " + spec[at].hint)
    return problems^


def test_the_spec_table_is_read() raises:
    var spec = _spec_table("spec/api/openapi.yaml")
    assert_true(len(spec) > 30, String(len(spec)))
    var at = _find(spec, "token_missing")
    assert_true(at >= 0)
    assert_equal(spec[at].status, 401)
    assert_equal(spec[at].message, "This request needs a token.")
    assert_equal(spec[at].hint, "Run 'mopm login' or pass a token.")


def _check_table(name: String, table: List[CatalogueEntry], spec: List[SpecRow]) raises:
    assert_true(len(table) > 0, name)
    for i in range(len(table)):
        var code = table[i].code.as_str()
        var at = _find(spec, code)
        assert_true(at >= 0, name + ": the spec lacks " + code)
        assert_equal(table[i].template.message, spec[at].message, name + " " + code + " message")
        assert_equal(table[i].template.hint, spec[at].hint, name + " " + code + " hint")
        assert_equal(table[i].code.status(), spec[at].status, name + " " + code + " status")


def test_every_template_has_the_spec_text_and_its_code_the_spec_status() raises:
    """The read, auth and publish tables against `x-mopm-errors` of
    openapi.yaml. Catches a template whose text drifted from the contract."""
    var spec = _spec_table("spec/api/openapi.yaml")
    _check_table("read", read_catalogue(), spec)
    _check_table("auth", auth_catalogue(), spec)
    _check_table("publish", publish_catalogue(), spec)


def test_every_website_template_has_the_v2_spec_text_and_its_code_the_v2_status() raises:
    """The website table holds the three v2-only codes, and agrees with
    `x-mopm-errors` of openapi-v2.yaml entry by entry."""
    var spec = _spec_table("spec/api/openapi-v2.yaml")
    var web = web_catalogue()
    var codes = List[ErrorCode]()
    codes.append(ErrorCode.SESSION_REQUIRED)
    codes.append(ErrorCode.CSRF_FAILED)
    codes.append(ErrorCode.TUTORIAL_UNAVAILABLE)
    for k in range(len(codes)):
        var found = False
        for i in range(len(web)):
            if web[i].code == codes[k]:
                found = True
        assert_true(found, codes[k].as_str() + " is not in the website table")
    var problems = _web_problems(spec)
    assert_equal(len(problems), 0, problems[0].copy() if len(problems) > 0 else String())


def test_the_website_comparison_fails_on_a_status_a_hint_a_message_or_a_missing_code() raises:
    """The comparison above, given a spec changed in one place, names
    exactly that change."""
    var spec = _spec_table("spec/api/openapi-v2.yaml")
    spec[_find(spec, "tutorial_unavailable")].status = 500
    var p = _web_problems(spec)
    assert_equal(len(p), 1)
    assert_equal(p[0], "web tutorial_unavailable status: 503 != 500")

    spec = _spec_table("spec/api/openapi-v2.yaml")
    spec[_find(spec, "csrf_failed")].hint = String("Try later.")
    p = _web_problems(spec)
    assert_equal(len(p), 1)
    assert_equal(p[0], "web csrf_failed hint: Reload the page and try again. != Try later.")

    spec = _spec_table("spec/api/openapi-v2.yaml")
    spec[_find(spec, "session_required")].message = String("Nope.")
    p = _web_problems(spec)
    assert_equal(len(p), 1)
    assert_equal(p[0], "web session_required message: You are not signed in to the website. != Nope.")

    spec = _spec_table("spec/api/openapi-v2.yaml")
    _ = spec.pop(_find(spec, "session_required"))
    p = _web_problems(spec)
    assert_equal(len(p), 1)
    assert_equal(p[0], "web session_required: the spec lacks it")


def test_every_code_has_the_status_of_the_spec_when_the_spec_lists_it() raises:
    """Against the v1 table, which lists at least 28 of the codes; and every
    code it does not list against the v2 table, which lists all of them."""
    var spec = _spec_table("spec/api/openapi.yaml")
    var spec_v2 = _spec_table("spec/api/openapi-v2.yaml")
    var codes = ErrorCode.all_codes()
    var listed = 0
    for i in range(len(codes)):
        var at = _find(spec, codes[i].as_str())
        if at >= 0:
            assert_equal(codes[i].status(), spec[at].status, codes[i].as_str())
            listed += 1
        else:
            var at2 = _find(spec_v2, codes[i].as_str())
            assert_true(at2 >= 0, codes[i].as_str() + " is in neither spec table")
            assert_equal(codes[i].status(), spec_v2[at2].status, codes[i].as_str() + " v2 status")
    assert_true(listed >= 28, String(listed) + " of " + String(len(codes)) + " codes are in the spec table")


# ---- the contract fixtures ----------------------------------------------------


def _pieces(template: String) -> List[String]:
    """The literal pieces of `template` around its `{word}` placeholders."""
    var pieces = List[String]()
    var rest = template.copy()
    while True:
        var open = rest.find("{")
        if open < 0:
            break
        var after = String(rest[byte = open + 1 :])
        var close = after.find("}")
        if close > 0 and _is_word(String(after[byte=0:close])):
            pieces.append(String(rest[byte=0:open]))
            rest = String(after[byte = close + 1 :])
        else:
            pieces.append(String(rest[byte = 0 : open + 1]))
            rest = after^
    pieces.append(rest^)
    return pieces^


def _fits(template: String, rendered: String) -> Bool:
    """Whether `rendered` can be `template` with its placeholders filled: the
    literal pieces appear in order, the first at the start and the last at
    the end."""
    var pieces = _pieces(template)
    if len(pieces) == 1:
        return rendered == template
    var first = pieces[0].copy()
    var last = pieces[len(pieces) - 1].copy()
    if not rendered.startswith(first) or not rendered.endswith(last):
        return False
    if rendered.byte_length() < first.byte_length() + last.byte_length():
        return False
    var at = first.byte_length()
    var end = rendered.byte_length() - last.byte_length()
    for i in range(1, len(pieces) - 1):
        var window = String(rendered[byte=at:end])
        var found = window.find(pieces[i])
        if found < 0:
            return False
        at += found + pieces[i].byte_length()
    return True


def test_the_template_matcher_can_fail() raises:
    assert_true(_fits("There is no package '{name}'.", "There is no package 'nosuch'."))
    assert_true(_fits("Cannot {action} '{name}' {version}: it is {state}.", "Cannot yank 'p' 1.0.0: it is pending."))
    assert_true(_fits("This request needs a token.", "This request needs a token."))
    assert_false(_fits("There is no package '{name}'.", "There is no package 'nosuch'"))
    assert_false(_fits("There is no package '{name}'.", "There is no such package 'x'."))
    assert_false(_fits("This request needs a token.", "This request needs a token!"))
    assert_false(_fits("Cannot {action} '{name}' {version}: it is {state}.", "Cannot yank 'p' 1.0.0: it was pending."))


def _is_some(o: Optional[Template]) -> Bool:
    if o:
        return True
    return False


def test_the_rendered_errors_of_the_contract_fixtures_are_the_templates_with_values_filled() raises:
    """Every error body of tests/contract/api/errors.json whose code is a
    code here and has a template: the status is the code's, and the message
    and hint fit the template (the publish table's, else the read and auth
    one's). Cases meant to fail the contract (`expect: invalid`) are no
    oracle and are skipped, as are codes of work not ported (claims,
    invitations). At least 25 errors are checked, five named codes among
    them, so a fixture file that lost its errors cannot pass."""
    var doc = parse_json_value(_read("tests/contract/api/errors.json"))
    var cases = doc.get("cases")
    var checked = 0
    var by_code = List[String]()
    for i in range(cases.array_len()):
        var example = cases.element_at(i)
        if example.has("expect") and example.get("expect").is_string() and example.get("expect").as_string() == "invalid":
            continue
        var response = example.get("response")
        if not response.has("body"):
            continue
        var body = response.get("body")
        if not body.is_object() or not body.has("error"):
            continue
        var err = body.get("error")
        var code = ErrorCode.parse(err.get("code").as_string())
        if not code:
            continue
        var name = example.get("name").as_string()
        var t = publish_template(code.value())
        if not _is_some(t):
            t = read_auth_template(code.value())
        if not _is_some(t):
            continue
        var status = Int(response.get("status").as_int64())
        assert_equal(code.value().status(), status, name + ": status")
        var message = err.get("message").as_string()
        var hint = err.get("hint").as_string()
        assert_true(_fits(t.value().message, message), name + ": message " + message + " does not fit " + t.value().message)
        assert_true(_fits(t.value().hint, hint), name + ": hint " + hint + " does not fit " + t.value().hint)
        checked += 1
        by_code.append(code.value().as_str())
    assert_true(checked >= 25, String("only ") + String(checked) + " fixture errors were checked")
    var named = List[String]()
    named.append(String("invalid_transition"))
    named.append(String("version_exists"))
    named.append(String("rate_limited"))
    named.append(String("limit_exceeded"))
    named.append(String("token_expired"))
    for k in range(len(named)):
        var covered = False
        for i in range(len(by_code)):
            if by_code[i] == named[k]:
                covered = True
        assert_true(covered, named[k] + " is not covered by a fixture")


def main() raises:
    test_the_spec_table_is_read()
    test_every_template_has_the_spec_text_and_its_code_the_spec_status()
    test_every_website_template_has_the_v2_spec_text_and_its_code_the_v2_status()
    test_the_website_comparison_fails_on_a_status_a_hint_a_message_or_a_missing_code()
    test_every_code_has_the_status_of_the_spec_when_the_spec_lists_it()
    test_the_template_matcher_can_fail()
    test_the_rendered_errors_of_the_contract_fixtures_are_the_templates_with_values_filled()
    print("test_error_catalogue: ALL PASS")
