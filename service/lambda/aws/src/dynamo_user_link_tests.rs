//! A sign-in rewrites the account's `users` row, and that row may hold the account's login link (`login`, and once an
//! operator removed it, `login_removed_at` and `login_removed_by`; docs/design/central-login-and-notifications.md,
//! section 3.3). The rewrite keeps those attributes as it read them, and only while they are still what it read, as the
//! TypeScript adapter does (`service/api/test/auth-login-links.test.ts`).

use mopm_ports::auth::AuthStore;
use mopm_testing::fake_dynamo::{FakeConfig, Grants};
use serde_json::{json, Value};

use crate::dynamo_specifics::{auth_rig, lambda_grants};

const P: &str = "https://login.example.invalid#person-p";
const T0: &str = "2026-10-01T00:00:00.000Z";
const T1: &str = "2026-11-01T00:00:00.000Z";

fn user_row(extra: Value) -> Value {
    let mut row = json!({"github_id": {"S": "7"}, "github_id_num": {"N": "7"}, "handle": {"S": "octocat"}, "created_at": {"S": T0}, "last_login_at": {"S": T0}});
    for (k, v) in extra.as_object().unwrap() {
        row[k] = v.clone();
    }
    row
}

/// The condition, names and values of the one `PutItem` on the users table.
fn user_put(fake: &mopm_testing::fake_dynamo::FakeDynamo) -> (Value, Value, Value) {
    let puts: Vec<_> = fake
        .requests()
        .into_iter()
        .filter(|r| r.operation == "PutItem" && r.body["TableName"] == "mopm-t-users")
        .collect();
    assert_eq!(puts.len(), 1);
    let b = &puts[0].body;
    (
        b["ConditionExpression"].clone(),
        b["ExpressionAttributeNames"].clone(),
        b["ExpressionAttributeValues"].clone(),
    )
}

#[tokio::test]
async fn a_sign_in_keeps_a_live_login_link_and_writes_only_while_it_is_still_live() {
    let (s, fake) = auth_rig(lambda_grants());
    fake.seed("mopm-t-users", user_row(json!({"login": {"S": P}})));
    s.upsert_user(7, "renamed", T1, Some(true)).await.unwrap();
    assert_eq!(
        fake.dump("mopm-t-users")[0],
        user_row(
            json!({"handle": {"S": "renamed"}, "last_login_at": {"S": T1}, "two_factor": {"BOOL": true}, "login": {"S": P}})
        )
    );
    assert_eq!(
        user_put(&fake),
        (
            json!("#l = :l AND attribute_not_exists(#r)"),
            json!({"#l": "login", "#r": "login_removed_at"}),
            json!({":l": {"S": P}})
        )
    );
}

#[tokio::test]
async fn a_sign_in_keeps_a_removed_login_link_and_its_marks() {
    let (s, fake) = auth_rig(lambda_grants());
    let removed = json!({"login": {"S": P}, "login_removed_at": {"S": T1}, "login_removed_by": {"S": "operator-a"}});
    fake.seed("mopm-t-users", user_row(removed.clone()));
    s.upsert_user(7, "octocat", T1, None).await.unwrap();
    let mut want = user_row(removed);
    want["last_login_at"] = json!({"S": T1});
    assert_eq!(fake.dump("mopm-t-users")[0], want);
    assert_eq!(
        user_put(&fake),
        (
            json!("#l = :l AND #r = :r"),
            json!({"#l": "login", "#r": "login_removed_at"}),
            json!({":l": {"S": P}, ":r": {"S": T1}})
        )
    );
}

#[tokio::test]
async fn a_sign_in_of_an_account_without_a_link_writes_none_and_only_while_none_is_there() {
    let (s, fake) = auth_rig(FakeConfig::registry("t"));
    s.upsert_user(7, "octocat", T0, None).await.unwrap();
    assert_eq!(fake.dump("mopm-t-users")[0], user_row(json!({})));
    let (cond, names, values) = user_put(&fake);
    assert_eq!(cond, json!("attribute_not_exists(#l)"));
    assert_eq!(names, json!({"#l": "login"}));
    assert_eq!(values, Value::Null);
}

#[tokio::test]
async fn a_sign_in_reads_the_users_row_strongly_consistent() {
    let (s, fake) = auth_rig(FakeConfig::registry("t"));
    s.upsert_user(7, "octocat", T0, None).await.unwrap();
    let gets: Vec<_> = fake
        .requests()
        .into_iter()
        .filter(|r| r.operation == "GetItem")
        .collect();
    assert_eq!(gets.len(), 1);
    assert_eq!(gets[0].body["ConsistentRead"], json!(true));
}

fn users_grant(actions: &str) -> FakeConfig {
    let grants = format!(r#"{{"users": {{"actions": [{actions}]}}}}"#);
    FakeConfig::registry("t").with_grants("mopm-t-", Grants::parse(&grants).unwrap())
}

#[tokio::test]
async fn a_sign_in_whose_read_is_refused_is_an_error_and_writes_nothing() {
    let (s, fake) = auth_rig(users_grant(r#""dynamodb:PutItem""#));
    assert!(s.upsert_user(7, "octocat", T0, None).await.is_err());
    assert!(fake.dump("mopm-t-users").is_empty());
}

#[tokio::test]
async fn a_sign_in_over_a_row_that_is_not_a_user_record_is_an_error_and_writes_nothing() {
    let (s, fake) = auth_rig(FakeConfig::registry("t"));
    let broken = json!({"github_id": {"S": "7"}, "github_id_num": {"N": "7"}, "login": {"S": P}});
    fake.seed("mopm-t-users", broken.clone());
    assert!(s.upsert_user(7, "octocat", T1, None).await.is_err());
    assert_eq!(fake.dump("mopm-t-users"), vec![broken]);
}

#[tokio::test]
async fn a_sign_in_whose_write_is_refused_is_an_error_and_keeps_the_row() {
    let (s, fake) = auth_rig(users_grant(r#""dynamodb:GetItem""#));
    let row = user_row(json!({"login": {"S": P}}));
    fake.seed("mopm-t-users", row.clone());
    assert!(s.upsert_user(7, "renamed", T1, None).await.is_err());
    assert_eq!(fake.dump("mopm-t-users"), vec![row]);
}
