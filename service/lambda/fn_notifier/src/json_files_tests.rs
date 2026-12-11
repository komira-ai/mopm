//! The tables this crate embeds from `alarm.json` and `account.json` are the rows serde_json reads from the same files,
//! which the stacks' test of the registration records reads too; a severity or a kind the code reads that is not there
//! is refused by name.

use std::panic::catch_unwind;

use serde_json::{json, Value};

use crate::account::{kind_index, KINDS};
use crate::alarm::{Severity, ALARMS};

fn file(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}

fn refusal(f: fn()) -> String {
    let payload = catch_unwind(f).expect_err("a refusal");
    payload
        .downcast_ref::<&str>()
        .copied()
        .unwrap_or_default()
        .to_string()
}

#[test]
fn the_alarms_are_the_rows_of_the_file_in_its_order() {
    let rows: Vec<Value> = ALARMS
        .iter()
        .map(|a| {
            json!({"name": a.name, "kind": a.kind, "severity": a.severity.as_str(), "title": a.title, "body": a.body})
        })
        .collect();
    assert_eq!(file(include_str!("alarm.json")), json!({ "alarms": rows }));
}

#[test]
fn the_account_notice_kinds_are_the_rows_of_the_file_in_its_order() {
    let rows: Vec<Value> = KINDS
        .iter()
        .map(|k| json!({"name": k.name, "severity": k.severity.as_str(), "title": k.title, "body": k.body}))
        .collect();
    assert_eq!(file(include_str!("account.json")), json!({ "kinds": rows }));
}

#[test]
fn a_severity_is_read_by_its_spelling_and_any_other_text_is_refused() {
    let all = [
        Severity::Info,
        Severity::Warning,
        Severity::Error,
        Severity::Critical,
    ];
    assert_eq!(all.map(|s| Severity::read(s.as_str())), all);
    for text in ["Info", "", "fatal", "errors"] {
        let payload = catch_unwind(move || {
            Severity::read(text);
        })
        .expect_err("a refusal");
        assert_eq!(
            payload.downcast_ref::<&str>().copied(),
            Some("a severity that is not info, warning, error or critical"),
            "{text}"
        );
    }
}

#[test]
fn a_kind_is_found_by_its_name_and_a_name_that_is_not_there_is_refused() {
    let found: Vec<usize> = KINDS.iter().map(|k| kind_index(&KINDS, k.name)).collect();
    assert_eq!(found, vec![0, 1, 2]);
    assert_eq!(
        refusal(|| {
            kind_index(&KINDS, "api_token_revoked");
        }),
        "account.json: a kind the notifier reads is not there"
    );
    assert_eq!(
        refusal(|| {
            kind_index(&[], "api_token_created");
        }),
        "account.json: a kind the notifier reads is not there"
    );
}
