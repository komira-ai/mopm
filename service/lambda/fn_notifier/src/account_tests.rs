//! The account events of section 4.2: the three kinds and their fixed text, the queue's message and each refusal of it.

use serde_json::json;

use crate::account::{parse, Event, EventError, KINDS};
use crate::alarm::Severity;
use crate::recipients::Person;

const TOKEN_ID: &str = "tok_0123456789abcdef01234567";
const AT: &str = "2026-12-05T10:00:00.000Z";

fn member(kind: &str) -> String {
    json!({"kind": kind, "namespace": "acme", "member": 101, "actor": 202, "at": AT}).to_string()
}

fn token() -> String {
    json!({"kind": "api_token_created", "token_id": TOKEN_ID, "github_id": 101}).to_string()
}

#[test]
fn each_kind_has_the_severity_title_and_body_of_the_design_table() {
    let table: Vec<(&str, &str, &str, &str)> = KINDS
        .iter()
        .map(|k| (k.name, k.severity.as_str(), k.title, k.body))
        .collect();
    assert_eq!(
        table,
        vec![
            (
                "namespace_member_added",
                "info",
                "A member was added to a namespace",
                "An owner of a mopm organization namespace added a member to it. You are that member or another owner of the namespace.",
            ),
            (
                "namespace_member_removed",
                "info",
                "A member was removed from a namespace",
                "An owner of a mopm organization namespace removed a member from it. You are that member or another owner of the namespace.",
            ),
            (
                "api_token_created",
                "info",
                "An API token was created for your account",
                "A new mopm API token was created for your account. If you did not create it, revoke it.",
            ),
        ]
    );
    assert_eq!(Severity::Info.as_str(), "info");
    // The notification service's limits: a title of 1 to 200 bytes on one line, a body of at most 4000 bytes.
    for k in &KINDS {
        assert!(
            (1..=200).contains(&k.title.len()) && !k.title.contains('\n'),
            "{}",
            k.name
        );
        assert!(k.body.len() <= 4000, "{}", k.name);
    }
}

#[test]
fn a_member_event_names_the_namespace_the_member_the_actor_and_the_time() {
    for kind in ["namespace_member_added", "namespace_member_removed"] {
        let event = parse(&member(kind)).unwrap();
        assert_eq!(event.kind().name, kind);
        assert_eq!(event.namespace(), Some("acme"));
        assert_eq!(event.subject(), 101);
        assert_eq!(event.actor(), Some(202));
        assert_eq!(event.source_ref(), "acme");
        assert_eq!(event.dedupe_key(), format!("{kind}:acme:101:{AT}"));
    }
}

#[test]
fn a_token_event_names_the_token_and_its_account() {
    let event = parse(&token()).unwrap();
    assert_eq!(
        event,
        Event::Token {
            token_id: TOKEN_ID.to_string(),
            github_id: 101
        }
    );
    assert_eq!(event.kind().name, "api_token_created");
    assert_eq!(event.namespace(), None);
    assert_eq!(event.subject(), 101);
    assert_eq!(event.actor(), None);
    assert_eq!(event.source_ref(), TOKEN_ID);
    assert_eq!(event.dedupe_key(), format!("api_token_created:{TOKEN_ID}"));
}

#[test]
fn members_the_notifier_does_not_read_are_ignored() {
    let extra = json!({"kind": "api_token_created", "token_id": TOKEN_ID, "github_id": 101, "later": {"a": [1]}});
    assert_eq!(parse(&extra.to_string()), parse(&token()));
    let extra = json!({"kind": "namespace_member_added", "namespace": "acme", "member": 101, "actor": 202, "at": AT, "role": "owner"});
    assert_eq!(
        parse(&extra.to_string()),
        parse(&member("namespace_member_added"))
    );
}

#[test]
fn the_request_body_names_the_recipients_in_the_order_given_and_has_no_link() {
    let people = [
        Person {
            iss: "https://login.example.com".to_string(),
            sub: "sub-1".to_string(),
        },
        Person {
            iss: "https://login.example.com".to_string(),
            sub: "sub-2".to_string(),
        },
    ];
    let body = parse(&member("namespace_member_added"))
        .unwrap()
        .to_json(&people);
    assert_eq!(
        body,
        json!({
            "kind": "namespace_member_added",
            "severity": "info",
            "title": "A member was added to a namespace",
            "body": "An owner of a mopm organization namespace added a member to it. You are that member or another owner of the namespace.",
            "sourceRef": "acme",
            "dedupeKey": format!("namespace_member_added:acme:101:{AT}"),
            "resolve": false,
            "recipients": [
                {"iss": "https://login.example.com", "sub": "sub-1"},
                {"iss": "https://login.example.com", "sub": "sub-2"}
            ]
        })
    );
}

#[test]
fn a_message_that_is_not_an_account_event_is_refused() {
    let refused = |body: &str| parse(body).unwrap_err();
    assert!(matches!(
        refused("not json"),
        EventError::NotAnEvent(why) if !why.is_empty()
    ));
    assert_eq!(
        refused(r#"{"namespace":"acme"}"#),
        EventError::UnknownKind(String::new())
    );
    assert_eq!(refused("[]"), EventError::UnknownKind(String::new()));
    assert_eq!(
        refused(r#"{"kind":"namespace_renamed"}"#),
        EventError::UnknownKind("namespace_renamed".to_string())
    );
    assert_eq!(
        refused(r#"{"kind":5}"#),
        EventError::UnknownKind(String::new())
    );
}

#[test]
fn an_event_without_a_member_of_its_kind_is_refused_by_name() {
    let full = [
        json!({"kind": "namespace_member_added", "namespace": "acme", "member": 101, "actor": 202, "at": AT}),
        json!({"kind": "namespace_member_removed", "namespace": "acme", "member": 101, "actor": 202, "at": AT}),
        json!({"kind": "api_token_created", "token_id": TOKEN_ID, "github_id": 101}),
    ];
    for event in &full {
        let kind = event["kind"].as_str().unwrap().to_string();
        for field in event.as_object().unwrap().keys().filter(|k| *k != "kind") {
            let mut missing = event.clone();
            missing.as_object_mut().unwrap().remove(field);
            let mut wrong = event.clone();
            wrong[field] = if event[field].is_string() {
                json!(5)
            } else {
                json!("101")
            };
            for body in [missing, wrong] {
                let got = parse(&body.to_string()).unwrap_err();
                assert_eq!(
                    got.to_string(),
                    format!("the {kind} event has no usable {field}")
                );
            }
        }
    }
    // An account id is a whole non-negative number.
    for id in [json!(-1), json!(1.5), json!(null)] {
        let body = json!({"kind": "api_token_created", "token_id": TOKEN_ID, "github_id": id});
        assert!(parse(&body.to_string()).is_err(), "{id}");
    }
}

#[test]
fn each_refusal_reads_as_one_sentence() {
    assert_eq!(
        EventError::UnknownKind("x".to_string()).to_string(),
        r#"the kind "x" is not an account event"#
    );
    assert_eq!(
        EventError::NotAnEvent("eof".to_string()).to_string(),
        "the message is not a JSON object: eof"
    );
}

#[test]
fn the_key_of_the_longest_namespace_and_account_id_fits_the_services_limit() {
    let namespace = "n".repeat(39);
    let body = json!({"kind": "namespace_member_removed", "namespace": namespace, "member": u64::MAX, "actor": u64::MAX, "at": AT});
    let key = parse(&body.to_string()).unwrap().dedupe_key();
    assert_eq!(u64::MAX.to_string().len(), 20);
    assert!(key.len() < 200, "{}", key.len());
}
