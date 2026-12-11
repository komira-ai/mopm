//! A line of `log.json`: its keys are written in the file's order with the values given in the code's order, and a
//! line whose keys are not exactly the code's values is refused. The four lines themselves are held byte for byte by
//! `start_tests.rs` and `handler_tests.rs`.

use std::panic::catch_unwind;

use mopm_web::embedded::Json;

use super::Line;

fn values(v: [&str; 3]) -> [String; 3] {
    v.map(str::to_string)
}

#[test]
fn the_keys_are_written_in_the_order_of_the_file_with_the_values_in_the_order_of_the_code() {
    let line = Line::of(
        Json::new(br#"{"outcome": "x", "keys": ["c", "a", "b"]}"#),
        ["a", "b", "c"],
    );
    assert_eq!(line.outcome, "x");
    assert_eq!(
        line.write(values(["1", "\"two\"", "3"])),
        r#"{"c":3,"a":1,"b":"two"}"#
    );
}

#[test]
fn a_line_whose_keys_are_not_exactly_the_values_of_the_code_is_refused_by_name() {
    let cases: [(&'static [u8], &str); 4] = [
        (
            br#"{"outcome": "x", "keys": ["a", "b"]}"#,
            "log.json: a line has other keys than its values",
        ),
        (
            br#"{"outcome": "x", "keys": ["a", "b", "c", "d"]}"#,
            "log.json: a line has other keys than its values",
        ),
        (
            br#"{"outcome": "x", "keys": ["a", "b", "d"]}"#,
            "log.json: a line has a key it has no value for",
        ),
        (
            br#"{"outcome": "x", "keys": ["a", "b", "a"]}"#,
            "log.json: a line has a key twice",
        ),
    ];
    for (doc, message) in cases {
        let payload = catch_unwind(move || {
            Line::of(Json::new(doc), ["a", "b", "c"]);
        })
        .expect_err("a refusal");
        let got = payload.downcast_ref::<&str>().copied().unwrap_or_default();
        assert_eq!(got, message, "{}", String::from_utf8_lossy(doc));
    }
}
