//! The embedded JSON reader: what it reads, in a `const` item and at run time, and each refusal by its message.

use std::panic::{catch_unwind, UnwindSafe};

use super::{same, Json};

const DOC: &[u8] = b" {\"n\": 600, \"neg\": -42, \"zero\": 0,\n\t\"max\": 9223372036854775807, \"min\": -9223372036854775808,\r\n  \"s\": \"read:user\", \"empty\": \"\", \"u\": \"\xc3\xa9\",\n  \"list\": [\"a\", {\"k\": [1, 2]}, [], {}], \"obj\": {} } \n";

/// Read in `const` items, as the functions read their files.
const SCOPE: &str = Json::new(DOC).get("s").as_str();
const SECONDS: i64 = Json::new(DOC).get("n").as_i64();
const ELEMENTS: usize = Json::new(DOC).get("list").count();

#[test]
fn a_const_item_holds_the_value_of_the_document() {
    assert_eq!((SCOPE, SECONDS, ELEMENTS), ("read:user", 600, 4));
}

#[test]
fn members_elements_strings_and_whole_numbers_are_read_through_white_space() {
    let doc = Json::new(DOC);
    let numbers: Vec<i64> = ["n", "neg", "zero", "max", "min"]
        .iter()
        .map(|k| doc.get(k).as_i64())
        .collect();
    assert_eq!(numbers, vec![600, -42, 0, i64::MAX, i64::MIN]);
    let texts: Vec<&str> = ["s", "empty", "u"]
        .iter()
        .map(|k| doc.get(k).as_str())
        .collect();
    assert_eq!(texts, vec!["read:user", "", "é"]);
    let list = doc.get("list");
    assert_eq!(list.at(0).as_str(), "a");
    assert_eq!(list.at(1).get("k").at(1).as_i64(), 2);
    assert_eq!(list.at(1).get("k").count(), 2);
    assert_eq!((list.at(2).count(), list.at(3).count()), (0, 0));
    assert_eq!(doc.get("obj").count(), 0);
    assert_eq!(doc.count(), 10);
}

#[test]
fn a_member_is_found_by_its_whole_name() {
    let doc = Json::new(br#"{"ab": 1, "a": 2, "abc": 3}"#);
    assert_eq!(
        (
            doc.get("a").as_i64(),
            doc.get("ab").as_i64(),
            doc.get("abc").as_i64()
        ),
        (2, 1, 3)
    );
}

#[test]
fn same_compares_whole_texts() {
    assert!(same("created", "created"));
    assert!(!same("created", "create"));
    assert!(!same("created", "creates"));
    assert!(same("", ""));
}

/// The message `f` panics with.
fn refusal(f: impl FnOnce() + UnwindSafe) -> String {
    let payload = catch_unwind(f).expect_err("a refusal");
    if let Some(s) = payload.downcast_ref::<&str>() {
        return (*s).to_string();
    }
    payload
        .downcast_ref::<String>()
        .cloned()
        .unwrap_or_default()
}

#[test]
fn a_document_that_is_not_the_json_the_reader_takes_is_refused_by_name() {
    let cases: [(&'static [u8], &str); 16] = [
        (b"", "embedded JSON: the text ends before a value"),
        (b"  ", "embedded JSON: the text ends before a value"),
        (b"{\"a\":", "embedded JSON: the text ends before a value"),
        (b"1 2", "embedded JSON: text after the value"),
        (
            b"true",
            "embedded JSON: a value that is not an object, an array, a string or a whole number",
        ),
        (b"\"a\\nb\"", "embedded JSON: an escape in a string"),
        (
            b"\"a\x01\"",
            "embedded JSON: a control character in a string",
        ),
        (b"\"abc", "embedded JSON: the text ends inside a string"),
        (
            b"{1: 2}",
            "embedded JSON: a member name that is not a string",
        ),
        (b"{\"a\" 1}", "embedded JSON: no colon after a member name"),
        (
            b"[1",
            "embedded JSON: the text ends inside an object or an array",
        ),
        (
            b"[1 2]",
            "embedded JSON: no comma between two members or elements",
        ),
        (b"-", "embedded JSON: a minus sign without digits"),
        (b"01", "embedded JSON: a number with a leading zero"),
        (b"1.5", "embedded JSON: a number that is not whole"),
        (b"1e3", "embedded JSON: a number that is not whole"),
    ];
    for (doc, message) in cases {
        assert_eq!(
            refusal(move || {
                Json::new(doc);
            }),
            message,
            "{}",
            String::from_utf8_lossy(doc)
        );
    }
}

#[test]
fn a_value_asked_for_that_is_not_there_or_not_of_its_type_is_refused_by_name() {
    let cases: [(fn(), &str); 12] = [
        (
            || {
                let _ = Json::new(b"[1]").get("a");
            },
            "embedded JSON: not an object",
        ),
        (
            || {
                let _ = Json::new(br#"{"a": 1}"#).get("b");
            },
            "embedded JSON: no such member",
        ),
        (
            || {
                let _ = Json::new(br#"{"a": 1, "a": 2}"#).get("a");
            },
            "embedded JSON: a member written twice",
        ),
        (
            || {
                let _ = Json::new(b"1").count();
            },
            "embedded JSON: not an object or an array",
        ),
        (
            || {
                let _ = Json::new(b"{}").at(0);
            },
            "embedded JSON: not an array",
        ),
        (
            || {
                let _ = Json::new(b"[1]").at(1);
            },
            "embedded JSON: no such element",
        ),
        (
            || {
                let _ = Json::new(b"[]").at(0);
            },
            "embedded JSON: no such element",
        ),
        (
            || {
                let _ = Json::new(b"1").as_str();
            },
            "embedded JSON: not a string",
        ),
        (
            || {
                let _ = Json::new(b"\"\xff\"").as_str();
            },
            "embedded JSON: a string that is not UTF-8",
        ),
        (
            || {
                let _ = Json::new(b"\"1\"").as_i64();
            },
            "embedded JSON: not a whole number",
        ),
        (
            || {
                let _ = Json::new(b"9223372036854775808").as_i64();
            },
            "embedded JSON: a whole number out of range",
        ),
        (
            || {
                let _ = Json::new(b"-92233720368547758080").as_i64();
            },
            "embedded JSON: a whole number out of range",
        ),
    ];
    for (i, (f, message)) in cases.into_iter().enumerate() {
        assert_eq!(refusal(f), message, "case {i}");
    }
}

#[test]
fn a_member_written_twice_that_is_not_asked_for_does_not_stop_a_read() {
    let doc = Json::new(br#"{"a": 1, "b": 2, "a": 3}"#);
    assert_eq!(doc.get("b").as_i64(), 2);
}
