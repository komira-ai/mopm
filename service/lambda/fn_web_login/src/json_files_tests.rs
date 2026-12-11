//! The constants this crate embeds from `login.json`, `github.json` and `outcome.json` are the values serde_json reads
//! from the same files, which the site's tests read too.

use serde_json::Value;

use crate::github::SCOPE;
use crate::login::LOGIN_SECONDS;
use crate::outcome::FailureCode;

fn file(text: &str) -> Value {
    serde_json::from_str(text).unwrap()
}

#[test]
fn the_login_lifetime_and_the_scope_are_the_files_values() {
    let login = file(include_str!("login.json"));
    let github = file(include_str!("github.json"));
    assert_eq!(login, serde_json::json!({ "login_seconds": LOGIN_SECONDS }));
    assert_eq!(github, serde_json::json!({ "scope": SCOPE }));
}

#[test]
fn each_failure_code_is_the_files_member_for_its_variant_and_the_file_has_no_other() {
    let outcome = file(include_str!("outcome.json"));
    let codes = [
        ("AccessDenied", FailureCode::AccessDenied),
        ("TwoFactorRequired", FailureCode::TwoFactorRequired),
        ("LoginExpired", FailureCode::LoginExpired),
        ("Unavailable", FailureCode::Unavailable),
    ]
    .map(|(name, code)| (name.to_string(), Value::from(code.as_str())));
    assert_eq!(
        outcome,
        serde_json::json!({ "failure_codes": serde_json::Map::from_iter(codes) })
    );
}
