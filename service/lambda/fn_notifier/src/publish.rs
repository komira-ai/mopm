//! The publish (docs/design/central-login-and-notifications.md, section 4.1): one notification, posted with a
//! service token ([`crate::tokens`]):
//!
//! ```text
//! POST {central_notifications_url}/v1/notifications
//! authorization: Bearer <service token>
//! content-type: application/json
//!
//! {"kind":"dead_letters","severity":"error","title":"...","body":"...","sourceRef":"mopm-beta-group-dlq-depth",
//!  "dedupeKey":"dead_letters:group-dlq-depth:<episode>","resolve":false}
//! ```
//!
//! An alarm's body ([`Notification::to_json`]) has no `recipients` (the record's owner and the kind's subscribers get
//! it); an account notice's ([`crate::account::Event::to_json`]) names them. Neither has a `link`. The [`Publisher`]
//! posts any body it is given. A 2xx is done. A 401 drops
//! the held token, gets a new one and sends once more; a second 401 is a 4xx like any other. Every other answer
//! follows [`crate::call`].

use mopm_ports::env::Clock;
use mopm_ports::http::{HttpClient, HttpRequest, Method};
use serde_json::{json, Value};

use crate::alarm::{dedupe_key, Alarm};
use crate::call::{no_answer, refused, Failure, REQUEST_TIMEOUT};
use crate::tokens::ServiceTokens;

/// The route under `central_notifications_url`.
pub const NOTIFICATIONS_PATH: &str = "/v1/notifications";
const WHAT: &str = "the notification service";

/// One publish of an alarm's episode: its opening, or with `resolve` its end.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Notification {
    pub alarm: &'static Alarm,
    /// The alarm's CloudWatch name: the `sourceRef`.
    pub alarm_name: String,
    pub episode: i64,
    pub resolve: bool,
}

impl Notification {
    /// The `dedupeKey`.
    pub fn key(&self) -> String {
        dedupe_key(self.alarm, self.episode)
    }

    /// The request body.
    pub fn to_json(&self) -> Value {
        json!({
            "kind": self.alarm.kind,
            "severity": self.alarm.severity.as_str(),
            "title": self.alarm.title,
            "body": self.alarm.body,
            "sourceRef": self.alarm_name,
            "dedupeKey": self.key(),
            "resolve": self.resolve,
        })
    }
}

/// Publishes to the notification service at one URL, with one app's service tokens.
pub struct Publisher<H, C> {
    http: H,
    clock: C,
    tokens: ServiceTokens,
    url: String,
}

impl<H: HttpClient, C: Clock> Publisher<H, C> {
    pub fn new(
        http: H,
        clock: C,
        tokens: ServiceTokens,
        notifications_url: &str,
    ) -> Publisher<H, C> {
        Publisher {
            http,
            clock,
            tokens,
            url: format!(
                "{}{NOTIFICATIONS_PATH}",
                notifications_url.trim_end_matches('/')
            ),
        }
    }

    /// Publishes `body`: `Ok` on a 2xx.
    pub async fn publish(&self, body: &Value) -> Result<(), Failure> {
        let mut status = self.send(body).await?;
        if status == 401 {
            self.tokens.drop_token();
            status = self.send(body).await?;
        }
        if (200..300).contains(&status) {
            Ok(())
        } else {
            Err(refused(WHAT, status))
        }
    }

    /// One post of `body` with a token: the status it got.
    async fn send(&self, body: &Value) -> Result<u16, Failure> {
        let token = self.tokens.token(&self.http, self.clock.now()).await?;
        let req = HttpRequest {
            method: Method::Post,
            url: self.url.clone(),
            headers: vec![
                ("authorization".to_string(), format!("Bearer {token}")),
                ("content-type".to_string(), "application/json".to_string()),
            ],
            body: body.to_string().into_bytes(),
            timeout: REQUEST_TIMEOUT,
        };
        self.http
            .send(req)
            .await
            .map(|a| a.status)
            .map_err(|e| no_answer(WHAT, e))
    }
}
