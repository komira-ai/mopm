//! The notifier's account path (section 4.2): an SQS event of the notify queue becomes one notification to the people
//! it concerns, against a scripted login service and notification service, a fake DynamoDB held to the role's grants
//! and a fake SQS.

use serde_json::{json, Value};

use crate::account::parse;
use crate::handler::{Failed, Outcome};
use crate::test_support::{
    alarm_message, body_json, dead_letters, header, record, reply, sqs_event, sqs_record, token,
    Rig, FIRST, ISSUER, PUBLISH_URL,
};

const AT: &str = "2026-12-05T10:00:00.000Z";
const TOKEN_ID: &str = "tok_0123456789abcdef01234567";
const SERVICE_DOWN: &str = "the notification service answered 503";

fn added() -> Value {
    json!({"kind": "namespace_member_added", "namespace": "acme", "member": 101, "actor": 202, "at": AT})
}

fn removed() -> Value {
    json!({"kind": "namespace_member_removed", "namespace": "acme", "member": 101, "actor": 202, "at": AT})
}

fn token_created() -> Value {
    json!({"kind": "api_token_created", "token_id": TOKEN_ID, "github_id": 101})
}

fn person(account: u64) -> Value {
    json!({"iss": ISSUER, "sub": format!("sub-{account}")})
}

/// The accounts a notice reaches in the tests, each linked to the person `sub-<account>`.
fn link(rig: &Rig, accounts: &[u64]) {
    for account in accounts {
        rig.linked(*account, &format!("{ISSUER}#sub-{account}"));
    }
}

fn published(key: &str) -> Result<Vec<Outcome>, Failed> {
    Ok(vec![Outcome::Published {
        key: key.to_string(),
        resolve: false,
    }])
}

/// The one publish request's body, after the token request.
fn publish_body(rig: &Rig) -> Value {
    let sent = rig.http.requests();
    assert_eq!(sent.len(), 2, "one token and one publish");
    assert_eq!(sent[1].url, PUBLISH_URL);
    assert_eq!(header(&sent[1], "authorization"), Some("Bearer svc-1"));
    assert_eq!(header(&sent[1], "content-type"), Some("application/json"));
    body_json(&sent[1])
}

fn operations(rig: &Rig) -> Vec<String> {
    rig.dynamo
        .requests()
        .iter()
        .map(|r| r.operation.clone())
        .collect()
}

#[tokio::test]
async fn an_added_member_is_told_with_every_other_owner_in_account_order() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    // Five rows, three pages of the fake: the member, the actor, two other owners (99 sorts after 202 as text) and a
    // removed owner.
    rig.member("acme", 101, "member");
    rig.member("acme", 202, "owner");
    rig.member("acme", 99, "owner");
    rig.member("acme", 404, "owner");
    rig.member("acme", 505, "removed");
    rig.member("other", 303, "owner");
    link(&rig, &[99, 101, 202, 303, 404, 505]);
    let key = format!("namespace_member_added:acme:101:{AT}");
    assert_eq!(
        rig.notifier.handle_event(&sqs_event(&added())).await,
        published(&key)
    );
    assert_eq!(
        publish_body(&rig),
        json!({
            "kind": "namespace_member_added",
            "severity": "info",
            "title": "A member was added to a namespace",
            "body": "An owner of a mopm organization namespace added a member to it. You are that member or another owner of the namespace.",
            "sourceRef": "acme",
            "dedupeKey": key,
            "resolve": false,
            "recipients": [person(99), person(101), person(404)]
        })
    );
    assert!(dead_letters(&rig.sqs).is_empty());
    let ops = operations(&rig);
    assert_eq!(
        ops.iter().filter(|o| *o == "Query").count(),
        3,
        "every page of the partition is read: {ops:?}"
    );
    assert_eq!(ops.iter().filter(|o| *o == "GetItem").count(), 3);
    for r in rig.dynamo.requests() {
        assert_eq!(r.body["ConsistentRead"], true, "{}", r.operation);
    }
}

#[tokio::test]
async fn a_removed_member_is_told_with_every_remaining_owner() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    // The member's row is written back as removed: they are told as the member, not as an owner.
    rig.member("acme", 101, "removed");
    rig.member("acme", 202, "owner");
    rig.member("acme", 303, "owner");
    link(&rig, &[101, 202, 303]);
    let key = format!("namespace_member_removed:acme:101:{AT}");
    assert_eq!(
        rig.notifier.handle_event(&sqs_event(&removed())).await,
        published(&key)
    );
    assert_eq!(
        publish_body(&rig),
        json!({
            "kind": "namespace_member_removed",
            "severity": "info",
            "title": "A member was removed from a namespace",
            "body": "An owner of a mopm organization namespace removed a member from it. You are that member or another owner of the namespace.",
            "sourceRef": "acme",
            "dedupeKey": key,
            "resolve": false,
            "recipients": [person(101), person(303)]
        })
    );
}

#[tokio::test]
async fn a_created_token_is_told_to_its_account_alone() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    rig.member("acme", 202, "owner");
    link(&rig, &[101, 202]);
    let key = format!("api_token_created:{TOKEN_ID}");
    assert_eq!(
        rig.notifier
            .handle_event(&sqs_event(&token_created()))
            .await,
        published(&key)
    );
    assert_eq!(
        publish_body(&rig),
        json!({
            "kind": "api_token_created",
            "severity": "info",
            "title": "An API token was created for your account",
            "body": "A new mopm API token was created for your account. If you did not create it, revoke it.",
            "sourceRef": TOKEN_ID,
            "dedupeKey": key,
            "resolve": false,
            "recipients": [person(101)]
        })
    );
    assert_eq!(operations(&rig), vec!["GetItem"], "no namespace is read");
}

#[tokio::test]
async fn the_owner_who_acted_is_not_told_of_their_own_addition() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    rig.member("acme", 202, "owner");
    rig.member("acme", 303, "owner");
    link(&rig, &[101, 202, 303]);
    rig.notifier
        .handle_event(&sqs_event(&added()))
        .await
        .unwrap();
    assert_eq!(
        publish_body(&rig)["recipients"],
        json!([person(101), person(303)])
    );
    // The actor's account is not even read.
    for r in rig
        .dynamo
        .requests()
        .iter()
        .filter(|r| r.operation == "GetItem")
    {
        assert_ne!(r.body["Key"]["github_id"]["S"], "202");
    }
}

#[tokio::test]
async fn an_owner_who_removes_themselves_is_not_told_but_the_other_owners_are() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    rig.member("acme", 202, "removed");
    rig.member("acme", 99, "owner");
    rig.member("acme", 303, "owner");
    link(&rig, &[99, 202, 303]);
    let body = json!({"kind": "namespace_member_removed", "namespace": "acme", "member": 202, "actor": 202, "at": AT});
    rig.notifier.handle_event(&sqs_event(&body)).await.unwrap();
    assert_eq!(
        publish_body(&rig)["recipients"],
        json!([person(99), person(303)])
    );
}

#[tokio::test]
async fn an_unlinked_account_and_a_removed_link_are_skipped() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    rig.member("acme", 11, "owner");
    rig.member("acme", 12, "owner");
    rig.member("acme", 13, "owner");
    rig.member("acme", 14, "owner");
    // 11 has no users row; 12 has a row with no login; 13's link was removed; 14 and 101 are linked, and 14's login
    // has a `#` in its subject, which stays in it.
    rig.dynamo.seed(
        "mopm-beta-users",
        json!({"github_id": {"S": "12"}, "name": {"S": "twelve"}}),
    );
    rig.dynamo.seed(
        "mopm-beta-users",
        json!({"github_id": {"S": "13"}, "login": {"S": format!("{ISSUER}#sub-13")}, "login_removed_at": {"S": AT}}),
    );
    rig.linked(14, &format!("{ISSUER}#sub-14#more"));
    link(&rig, &[101]);
    rig.notifier
        .handle_event(&sqs_event(&added()))
        .await
        .unwrap();
    assert_eq!(
        publish_body(&rig)["recipients"],
        json!([
            {"iss": ISSUER, "sub": "sub-14#more"},
            person(101)
        ])
    );
}

#[tokio::test]
async fn with_no_linked_recipient_nothing_is_published_and_no_service_is_called() {
    let rig = Rig::new(vec![]).await;
    rig.member("acme", 202, "owner");
    rig.member("acme", 303, "owner");
    // 101 and 303 have no link; 202 is the actor.
    link(&rig, &[202]);
    let key = format!("namespace_member_added:acme:101:{AT}");
    let got = rig.notifier.handle_event(&sqs_event(&added())).await;
    assert_eq!(got, Ok(vec![Outcome::NoRecipients { key: key.clone() }]));
    assert!(rig.http.requests().is_empty());
    assert!(dead_letters(&rig.sqs).is_empty());
    assert_eq!(
        Outcome::NoRecipients { key: key.clone() }.to_string(),
        format!("{key} has no linked recipient: nothing is published")
    );
}

#[tokio::test]
async fn a_503_fails_the_event_so_the_queue_delivers_it_again() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(503, "")]).await;
    link(&rig, &[101]);
    assert_eq!(
        rig.notifier
            .handle_event(&sqs_event(&token_created()))
            .await,
        Err(Failed(SERVICE_DOWN.to_string()))
    );
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_422_sends_the_record_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(422, "{}")]).await;
    link(&rig, &[101]);
    let event = sqs_event(&token_created());
    assert_eq!(
        rig.notifier.handle_event(&event).await,
        Ok(vec![Outcome::DeadLettered {
            reason: "the notification service answered 422".to_string()
        }])
    );
    assert_eq!(
        dead_letters(&rig.sqs),
        vec![json!({"Records": [event["Records"][0].clone()]}).to_string()]
    );
}

#[tokio::test]
async fn a_fault_of_the_users_table_fails_the_event() {
    // The role may read the members but not the users.
    let rig = Rig::build(
        vec![],
        200,
        r#"{"namespace_members": {"actions": ["dynamodb:Query"]}}"#,
    )
    .await;
    rig.member("acme", 202, "owner");
    let got = rig
        .notifier
        .handle_event(&sqs_event(&added()))
        .await
        .unwrap_err();
    assert!(
        got.0
            .starts_with("the recipients: infrastructure fault: get user: "),
        "{got}"
    );
    assert!(rig.http.requests().is_empty());
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_fault_of_the_members_table_fails_the_event() {
    let rig = Rig::build(
        vec![],
        200,
        r#"{"users": {"actions": ["dynamodb:GetItem"]}}"#,
    )
    .await;
    let got = rig
        .notifier
        .handle_event(&sqs_event(&added()))
        .await
        .unwrap_err();
    assert!(
        got.0
            .starts_with("the recipients: infrastructure fault: query namespace members: "),
        "{got}"
    );
    assert!(rig.http.requests().is_empty());
}

#[tokio::test]
async fn rows_that_hold_no_account_fail_the_event_by_name() {
    let rig = Rig::new(vec![]).await;
    rig.dynamo.seed(
        "mopm-beta-namespace_members",
        json!({"namespace": {"S": "acme"}, "member": {"S": "not-a-number"}, "role": {"S": "owner"}}),
    );
    let faulty = "the recipients: infrastructure fault: an owner row of the namespace acme has no account id as its member";
    assert_eq!(
        rig.notifier.handle_event(&sqs_event(&added())).await,
        Err(Failed(faulty.to_string()))
    );
    // A login that is not `<iss>#<sub>`.
    let rig = Rig::new(vec![]).await;
    rig.linked(101, "no-separator");
    assert_eq!(
        rig.notifier
            .handle_event(&sqs_event(&token_created()))
            .await,
        Err(Failed(
            "the recipients: infrastructure fault: the login of the account 101 is not <iss>#<sub>"
                .to_string()
        ))
    );
}

#[tokio::test]
async fn a_message_that_is_not_an_account_event_goes_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![]).await;
    let cases = [
        (
            r#"{"kind":"namespace_renamed"}"#,
            r#"the kind "namespace_renamed" is not an account event"#,
        ),
        (
            r#"{"kind":"namespace_member_added","namespace":"acme","actor":202,"at":"x"}"#,
            "the namespace_member_added event has no usable member",
        ),
        (
            r#"{"kind":"api_token_created","token_id":"tok_1"}"#,
            "the api_token_created event has no usable github_id",
        ),
    ];
    let not_json = parse("not json").unwrap_err().to_string();
    let event = json!({"Records": [sqs_record("not json")]});
    assert_eq!(
        rig.notifier.handle_event(&event).await,
        Ok(vec![Outcome::DeadLettered { reason: not_json }])
    );
    for (body, reason) in &cases {
        let event = json!({"Records": [sqs_record(body)]});
        assert_eq!(
            rig.notifier.handle_event(&event).await,
            Ok(vec![Outcome::DeadLettered {
                reason: reason.to_string()
            }]),
            "{body}"
        );
    }
    assert_eq!(dead_letters(&rig.sqs).len(), cases.len() + 1);
    assert!(rig.http.requests().is_empty());
    assert!(rig.dynamo.requests().is_empty());
}

#[tokio::test]
async fn a_record_that_is_neither_sns_nor_sqs_goes_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![]).await;
    let reason = "the record is neither an SNS nor an SQS message";
    let records = [
        json!({}),
        json!({"eventSource": "aws:sqs", "body": 5}),
        json!({"eventSource": "aws:sqs"}),
        json!({"eventSource": "aws:kinesis", "body": token_created().to_string()}),
        json!({"body": token_created().to_string()}),
    ];
    for r in &records {
        assert_eq!(
            rig.notifier.handle_event(&json!({"Records": [r]})).await,
            Ok(vec![Outcome::DeadLettered {
                reason: reason.to_string()
            }]),
            "{r}"
        );
    }
    assert_eq!(dead_letters(&rig.sqs).len(), records.len());
    assert!(rig.http.requests().is_empty());
}

#[tokio::test]
async fn the_notification_has_the_fixed_text_and_none_of_the_message_or_the_token() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    link(&rig, &[101]);
    let secret = "mopm_0123456789abcdef0123456789abcdef";
    let body = json!({
        "kind": "api_token_created",
        "token_id": TOKEN_ID,
        "github_id": 101,
        "token": secret,
        "token_hash": "ab12cd34",
        "token_prefix": "mopm_0123"
    });
    rig.notifier.handle_event(&sqs_event(&body)).await.unwrap();
    let sent = rig.http.requests();
    let text = String::from_utf8(sent[1].body.clone()).unwrap();
    for (part, leaked) in [
        ("the secret", secret),
        ("the hash", "ab12cd34"),
        ("the prefix", "mopm_0123"),
    ] {
        assert!(
            !text.contains(leaked),
            "the notification holds {part} of the token"
        );
    }
    let n = body_json(&sent[1]);
    assert_eq!(n["title"], "An API token was created for your account");
    assert_eq!(
        n["body"],
        "A new mopm API token was created for your account. If you did not create it, revoke it."
    );
    assert!(n.get("link").is_none());
}

#[tokio::test]
async fn the_key_of_the_longest_namespace_and_account_id_fits_under_200_bytes() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    let member = u64::MAX;
    rig.linked(member, &format!("{ISSUER}#sub-max"));
    let body = json!({"kind": "namespace_member_removed", "namespace": "n".repeat(39), "member": member, "actor": 1, "at": AT});
    rig.notifier.handle_event(&sqs_event(&body)).await.unwrap();
    let key = publish_body(&rig)["dedupeKey"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(
        key,
        format!(
            "namespace_member_removed:{}:18446744073709551615:{AT}",
            "n".repeat(39)
        )
    );
    assert!(key.len() < 200, "{}", key.len());
}

#[tokio::test]
async fn an_event_of_both_sources_is_handled_record_by_record() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(201, "{}"),
    ])
    .await;
    link(&rig, &[101]);
    let alarm = alarm_message("mopm-beta-group-dlq-depth", "ALARM", FIRST.0);
    let event = json!({"Records": [sqs_record(&token_created().to_string()), record(&alarm)]});
    let got = rig.notifier.handle_event(&event).await.unwrap();
    assert_eq!(
        got,
        vec![
            Outcome::Published {
                key: format!("api_token_created:{TOKEN_ID}"),
                resolve: false
            },
            Outcome::Published {
                key: "dead_letters:group-dlq-depth:1796465730123000".to_string(),
                resolve: false
            }
        ]
    );
    let sent = rig.http.requests();
    assert_eq!(sent.len(), 3);
    assert_eq!(body_json(&sent[1])["recipients"], json!([person(101)]));
    assert!(body_json(&sent[2]).get("recipients").is_none());
}
