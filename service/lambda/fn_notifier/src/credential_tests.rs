//! The app credential: the key read from its secret, the key id, and the signed token.

use aws_lc_rs::digest::{digest, SHA256};
use aws_lc_rs::signature::{UnparsedPublicKey, ECDSA_P256_SHA256_FIXED};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use serde_json::Value;

use crate::credential::{AppKey, KeyError, CREDENTIAL_ORG};
use crate::test_support::{app_key, at, key_secret, APP_ID, NOW_MS, SCALAR};

fn part(token: &str, i: usize) -> Vec<u8> {
    URL_SAFE_NO_PAD
        .decode(token.split('.').nth(i).unwrap())
        .unwrap()
}

#[test]
fn the_credential_is_an_es256_token_whose_sub_and_aud_are_the_app_id_living_300_seconds() {
    let key = app_key();
    let token = key.credential(APP_ID, at(NOW_MS)).unwrap();
    assert_eq!(token.split('.').count(), 3);
    assert_eq!(
        String::from_utf8(part(&token, 0)).unwrap(),
        format!(r#"{{"alg":"ES256","typ":"JWT","kid":"{}"}}"#, key.kid())
    );
    let iat = NOW_MS / 1000;
    assert_eq!(
        String::from_utf8(part(&token, 1)).unwrap(),
        format!(
            r#"{{"iss":"app_mopm-beta","sub":"app_mopm-beta","sub_kind":"service","aud":"app_mopm-beta","org":"{CREDENTIAL_ORG}","iat":{iat},"exp":{}}}"#,
            iat + 300
        )
    );
    // The signature is the 64-byte r || s of the header and claims, under the key's public key.
    let signature = part(&token, 2);
    assert_eq!(signature.len(), 64);
    let input = token.rsplit_once('.').unwrap().0;
    UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, key.public_key())
        .verify(input.as_bytes(), &signature)
        .unwrap();
}

#[test]
fn an_app_id_is_written_as_a_json_string() {
    let token = app_key().credential("a\"b", at(NOW_MS)).unwrap();
    let claims: Value = serde_json::from_slice(&part(&token, 1)).unwrap();
    assert_eq!(claims["sub"], "a\"b");
    assert_eq!(claims["aud"], "a\"b");
}

#[test]
fn the_key_id_is_the_base64url_sha256_of_x_and_y() {
    let key = app_key();
    let public = key.public_key();
    assert_eq!(public.len(), 65);
    assert_eq!(public[0], 4);
    assert_eq!(
        key.kid(),
        URL_SAFE_NO_PAD.encode(digest(&SHA256, &public[1..]))
    );
    assert_eq!(key.kid().len(), 43);
    // The same scalar is the same key; surrounding whitespace in the secret is ignored.
    let again = AppKey::from_secret(&format!(" {}\n", key_secret())).unwrap();
    assert_eq!(again.kid(), key.kid());
}

#[test]
fn a_secret_that_is_not_a_p256_scalar_is_refused_without_repeating_it() {
    let refused = |text: &str| AppKey::from_secret(text).err().unwrap();
    assert_eq!(refused("not base64url!"), KeyError::NotBase64Url);
    // Padding is refused: the spelling is without it.
    assert_eq!(
        refused(&format!("{}=", key_secret())),
        KeyError::NotBase64Url
    );
    assert_eq!(
        refused(&URL_SAFE_NO_PAD.encode([7u8; 31])),
        KeyError::WrongLength(31)
    );
    assert_eq!(
        refused(&URL_SAFE_NO_PAD.encode([7u8; 33])),
        KeyError::WrongLength(33)
    );
    // Zero, and a value past the group's order, are not private scalars.
    assert_eq!(
        refused(&URL_SAFE_NO_PAD.encode([0u8; 32])),
        KeyError::NotAScalar
    );
    assert_eq!(
        refused(&URL_SAFE_NO_PAD.encode([0xffu8; 32])),
        KeyError::NotAScalar
    );
    assert_eq!(
        KeyError::NotBase64Url.to_string(),
        "the app credential key is not base64url without padding"
    );
    assert_eq!(
        KeyError::WrongLength(31).to_string(),
        "the app credential key is 31 bytes, not a 32-byte P-256 scalar"
    );
    assert_eq!(
        KeyError::NotAScalar.to_string(),
        "the app credential key is not a P-256 private scalar"
    );
    assert_eq!(SCALAR.len(), 32);
}

#[test]
fn the_org_claim_is_the_nil_uuid() {
    assert_eq!(CREDENTIAL_ORG.len(), 36);
    assert!(CREDENTIAL_ORG.bytes().all(|b| b == b'0' || b == b'-'));
    assert_eq!(CREDENTIAL_ORG.matches('-').count(), 4);
}
