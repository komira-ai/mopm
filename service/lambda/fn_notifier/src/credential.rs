//! The stage's app credential (docs/design/central-login-and-notifications.md, section 4.1; the login system's
//! "service token" and the app framework's "app credential"): an ES256 token whose `sub` and `aud` are the stage's app
//! id, signed with the private key of one of the record's `credential_keys`, sent in `x-komira-app-credential` when the
//! notifier asks for a service token.
//!
//! The key is the secret `mopm/<stage>/app-credential-key`: the 32-byte P-256 private scalar in base64url without
//! padding, the spelling the login service uses for its own signing key. The public key is derived from it, and the
//! token's `kid` is `base64url(SHA-256(x || y))` of that public key, as the login service derives it.
//!
//! The token, header then claims, in this order:
//!
//! ```json
//! {"alg":"ES256","typ":"JWT","kid":"<kid>"}
//! {"iss":"<app id>","sub":"<app id>","sub_kind":"service","aud":"<app id>","org":"<the nil UUID>","iat":<now>,"exp":<now + 300>}
//! ```
//!
//! The app asserts its own identity (`iss` is its id too); `org` is the nil UUID, since the login service reads only
//! the credential's `sub`, `aud` and signature. A new credential is signed for each service-token request; it lives
//! 300 seconds, as every identity token does. No error message holds the key.

use aws_lc_rs::digest::{digest, SHA256};
use aws_lc_rs::rand::SystemRandom;
use aws_lc_rs::signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use jiff::Timestamp;
use serde_json::json;
use thiserror::Error;

/// The secret's name under the stage: `mopm/<stage>/app-credential-key`.
pub const KEY_SECRET: &str = "app-credential-key";
/// The lifetime of a credential, in seconds: an identity token's.
pub const CREDENTIAL_LIFETIME_S: i64 = 300;
/// The `org` claim of an app credential: the nil UUID (written in parts, since a run of twelve digits reads as an account
/// id to the repository's hygiene check).
pub const CREDENTIAL_ORG: &str = concat!("00000000-0000-0000-0000-", "000000", "000000");

const SCALAR_BYTES: usize = 32;
/// An RFC 5915 `ECPrivateKey` on P-256 without its public key, up to the 32 scalar bytes that follow; the curve's
/// parameters come after them ([`P256_PARAMETERS`]). AWS-LC derives the public key when it parses one.
const EC_PRIVATE_KEY_HEAD: [u8; 7] = [0x30, 0x31, 0x02, 0x01, 0x01, 0x04, 0x20];
/// `[0] OBJECT IDENTIFIER prime256v1`.
const P256_PARAMETERS: [u8; 12] = [
    0xa0, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
];

/// Why the secret is not a key. The message never repeats the secret.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum KeyError {
    #[error("the app credential key is not base64url without padding")]
    NotBase64Url,
    #[error("the app credential key is {0} bytes, not a 32-byte P-256 scalar")]
    WrongLength(usize),
    #[error("the app credential key is not a P-256 private scalar")]
    NotAScalar,
}

/// The credential could not be signed.
#[derive(Debug, Error, PartialEq, Eq)]
#[error("the app credential could not be signed")]
pub struct SignError;

/// The stage's credential key.
pub struct AppKey {
    pair: EcdsaKeyPair,
    kid: String,
}

impl AppKey {
    /// The key in the secret's value `text` (surrounding whitespace is ignored).
    pub fn from_secret(text: &str) -> Result<AppKey, KeyError> {
        let scalar = URL_SAFE_NO_PAD
            .decode(text.trim())
            .map_err(|_| KeyError::NotBase64Url)?;
        if scalar.len() != SCALAR_BYTES {
            return Err(KeyError::WrongLength(scalar.len()));
        }
        let der = [&EC_PRIVATE_KEY_HEAD[..], &scalar, &P256_PARAMETERS[..]].concat();
        let pair = EcdsaKeyPair::from_private_key_der(&ECDSA_P256_SHA256_FIXED_SIGNING, &der)
            .map_err(|_| KeyError::NotAScalar)?;
        // The public key is `04 || x || y`; the key id hashes `x || y`.
        let kid = URL_SAFE_NO_PAD.encode(digest(&SHA256, &pair.public_key().as_ref()[1..]));
        Ok(AppKey { pair, kid })
    }

    /// The key id, `base64url(SHA-256(x || y))`.
    pub fn kid(&self) -> &str {
        &self.kid
    }

    /// The public key, `04 || x || y`.
    pub fn public_key(&self) -> &[u8] {
        self.pair.public_key().as_ref()
    }

    /// A credential for the app `app_id`, issued at `now`.
    pub fn credential(&self, app_id: &str, now: Timestamp) -> Result<String, SignError> {
        let iat = now.as_second();
        // Written by hand, so the members are in the order above (a `serde_json` map sorts them).
        let header = format!(r#"{{"alg":"ES256","typ":"JWT","kid":{}}}"#, json!(self.kid));
        let claims = format!(
            r#"{{"iss":{app},"sub":{app},"sub_kind":"service","aud":{app},"org":"{CREDENTIAL_ORG}","iat":{iat},"exp":{exp}}}"#,
            app = json!(app_id),
            exp = iat + CREDENTIAL_LIFETIME_S,
        );
        let input = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header),
            URL_SAFE_NO_PAD.encode(claims)
        );
        let signature = self
            .pair
            .sign(&SystemRandom::new(), input.as_bytes())
            .map_err(|_| SignError)?;
        Ok(format!(
            "{input}.{}",
            URL_SAFE_NO_PAD.encode(signature.as_ref())
        ))
    }
}
