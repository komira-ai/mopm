//! Service tokens for the notification service (docs/design/central-login-and-notifications.md, section 4.1): the
//! notifier signs its app credential ([`crate::credential`]) and asks the login service for a token whose audience is
//! the `notifications` app:
//!
//! ```text
//! POST {central_issuer_url}/v1/identity/service-token
//! x-komira-app-credential: <the app credential>
//! content-type: application/json
//!
//! {"callerDeploymentId":"<central_app_id>","audience":"<central_notifications_app_id>"}
//! ```
//!
//! A 200 reply is a JSON object with `token` (printable ASCII, no space) and `expiresInSeconds` (an integer from 1 to
//! 300); other members are ignored. The token expires `expiresInSeconds` after the clock's reading when it was asked
//! for, and is reused while `now + 60 < exp` (and the clock has not gone back past that reading). A request that
//! fails leaves no token held: the next asks again. A 2xx reply without those members is retried, as a fault of the
//! login service; other answers follow [`crate::call`].

use std::sync::{Mutex, MutexGuard, PoisonError};

use jiff::Timestamp;
use mopm_ports::http::{HttpClient, HttpRequest, Method};
use serde::Deserialize;
use serde_json::json;

use crate::call::{no_answer, refused, Failure, REQUEST_TIMEOUT};
use crate::credential::AppKey;

/// The route under `central_issuer_url`.
pub const SERVICE_TOKEN_PATH: &str = "/v1/identity/service-token";
/// The header that carries the app credential.
pub const APP_CREDENTIAL_HEADER: &str = "x-komira-app-credential";
/// A token is replaced when it has this many seconds or fewer to live.
pub const REFRESH_MARGIN_S: i64 = 60;
/// The longest an identity token lives.
const MAX_LIFETIME_S: i64 = 300;
const WHAT: &str = "the login service's service-token route";

#[derive(Clone)]
struct Held {
    token: String,
    /// The clock's reading, in seconds, when it was asked for.
    fetched: i64,
    exp: i64,
}

#[derive(Deserialize)]
struct Reply {
    token: String,
    #[serde(rename = "expiresInSeconds")]
    expires_in_seconds: i64,
}

/// One service token for the `notifications` app, held between messages of one warm function.
pub struct ServiceTokens {
    key: AppKey,
    url: String,
    app_id: String,
    audience: String,
    held: Mutex<Option<Held>>,
}

fn is_token(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| (0x21..=0x7e).contains(&b))
}

impl ServiceTokens {
    /// Tokens for the app `app_id`, proved with `key`, from the login service at `issuer_url`, for `audience`.
    pub fn new(key: AppKey, issuer_url: &str, app_id: &str, audience: &str) -> ServiceTokens {
        ServiceTokens {
            key,
            url: format!("{}{SERVICE_TOKEN_PATH}", issuer_url.trim_end_matches('/')),
            app_id: app_id.to_string(),
            audience: audience.to_string(),
            held: Mutex::new(None),
        }
    }

    fn held(&self) -> MutexGuard<'_, Option<Held>> {
        // A panic while the lock is held leaves an `Option` that is still whole.
        self.held.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Drops the held token, so the next [`ServiceTokens::token`] asks for a new one.
    pub fn drop_token(&self) {
        *self.held() = None;
    }

    /// A token with more than [`REFRESH_MARGIN_S`] seconds to live at `now`: the held one, or a new one.
    pub async fn token(&self, http: &impl HttpClient, now: Timestamp) -> Result<String, Failure> {
        let now_s = now.as_second();
        let reusable = self
            .held()
            .take()
            .filter(|h| now_s >= h.fetched && now_s + REFRESH_MARGIN_S < h.exp);
        if let Some(h) = reusable {
            let token = h.token.clone();
            *self.held() = Some(h);
            return Ok(token);
        }
        let credential = self
            .key
            .credential(&self.app_id, now)
            .map_err(|e| Failure::Retry(e.to_string()))?;
        let body = json!({"callerDeploymentId": self.app_id, "audience": self.audience});
        let req = HttpRequest {
            method: Method::Post,
            url: self.url.clone(),
            headers: vec![
                (APP_CREDENTIAL_HEADER.to_string(), credential),
                ("content-type".to_string(), "application/json".to_string()),
            ],
            body: body.to_string().into_bytes(),
            timeout: REQUEST_TIMEOUT,
        };
        let answer = http.send(req).await.map_err(|e| no_answer(WHAT, e))?;
        if !(200..300).contains(&answer.status) {
            return Err(refused(WHAT, answer.status));
        }
        let reply = serde_json::from_slice::<Reply>(&answer.body)
            .ok()
            .filter(|r| is_token(&r.token) && (1..=MAX_LIFETIME_S).contains(&r.expires_in_seconds))
            .ok_or_else(|| {
                Failure::Retry(format!(
                    "{WHAT} answered {} without a token and a lifetime of 1 to 300 seconds",
                    answer.status
                ))
            })?;
        *self.held() = Some(Held {
            token: reply.token.clone(),
            fetched: now_s,
            exp: now_s + reply.expires_in_seconds,
        });
        Ok(reply.token)
    }
}
