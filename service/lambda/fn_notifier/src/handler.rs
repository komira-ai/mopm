//! One SNS event of the topic `mopm-<stage>-alarms` (docs/design/central-login-and-notifications.md, section 4.1).
//!
//! On a stage without `central` ([`Notifier::NotHookedIn`]) every event is taken as it is: nothing is read from it,
//! nothing is written and nothing is published. On a stage with `central` each record is one alarm's state change:
//!
//! * `ALARM`: opens the alarm's episode in the `config` table unless one is live ([`crate::episodes`]), then publishes
//!   the live episode's key. A repeated `ALARM` publishes the same key again, which the notification service dedupes.
//! * `OK`: reads the live episode; with none, publishes nothing. Otherwise publishes `resolve: true` with its key, then
//!   ends the episode.
//! * any other state: taken, nothing done.
//!
//! A record that is not one of the stage's alarms, or a 4xx from either service ([`crate::call`]), goes to the
//! dead-letter queue at once and the record counts as handled. Anything retried fails the event: Lambda answers SNS
//! with an error, SNS delivers it again, and every record of it is handled again (each step above can be repeated).
//! Each record's outcome is one log line; no token, credential or key is ever logged.

use std::fmt;

use mopm_ports::env::Clock;
use mopm_ports::error::PortError;
use mopm_ports::http::HttpClient;
use serde_json::{json, Value};
use thiserror::Error;

use crate::alarm::{self, Change};
use crate::call::Failure;
use crate::dead_letters::DeadLetters;
use crate::episodes::Episodes;
use crate::publish::{Notification, Publisher};

/// What became of one record (or, on a stage without `central`, of the whole event).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// The stage has no `central` block: the event is taken and nothing is published.
    NotHookedIn,
    /// The notification with this key was published, opening (`resolve` false) or resolving it.
    Published { key: String, resolve: bool },
    /// An `OK` of an alarm with no live episode: nothing is published.
    NoLiveEpisode { alarm: String },
    /// A state other than `ALARM` or `OK`: nothing is done.
    Ignored { alarm: String },
    /// Sent to the dead-letter queue, for this reason.
    DeadLettered { reason: String },
}

impl fmt::Display for Outcome {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Outcome::NotHookedIn => f.write_str(
                "the stage has no central block: the message is taken and nothing is published",
            ),
            Outcome::Published {
                key,
                resolve: false,
            } => write!(f, "published {key}"),
            Outcome::Published { key, resolve: true } => write!(f, "resolved {key}"),
            Outcome::NoLiveEpisode { alarm } => {
                write!(
                    f,
                    "{alarm} is OK with no live episode: nothing is published"
                )
            }
            Outcome::Ignored { alarm } => {
                write!(f, "{alarm} changed to a state that is not published")
            }
            Outcome::DeadLettered { reason } => {
                write!(f, "sent to the dead-letter queue: {reason}")
            }
        }
    }
}

/// The event failed and is delivered again; the reason is logged and is the invocation's error.
#[derive(Debug, Error, PartialEq, Eq)]
#[error("{0}")]
pub struct Failed(pub String);

/// The notifier of a stage with `central`.
pub struct Live<H, C> {
    stage: String,
    episodes: Episodes,
    dead_letters: DeadLetters,
    publisher: Publisher<H, C>,
}

/// The notifier, as the stage's settings make it.
pub enum Notifier<H, C> {
    NotHookedIn,
    /// Boxed: a stage's notifier is made once, at cold start.
    Live(Box<Live<H, C>>),
}

fn store(e: PortError) -> Failure {
    Failure::Retry(format!("the config table: {e}"))
}

impl<H: HttpClient, C: Clock> Live<H, C> {
    /// The notifier of the stage `stage`.
    pub fn new(
        stage: &str,
        episodes: Episodes,
        dead_letters: DeadLetters,
        publisher: Publisher<H, C>,
    ) -> Live<H, C> {
        Live {
            stage: stage.to_string(),
            episodes,
            dead_letters,
            publisher,
        }
    }

    async fn handle_event(&self, event: &Value) -> Result<Vec<Outcome>, Failed> {
        let Some(records) = event.get("Records").and_then(Value::as_array) else {
            let outcome = self
                .dead_letter(event.to_string(), "the event has no Records".to_string())
                .await?;
            return Ok(vec![outcome]);
        };
        let mut outcomes = Vec::with_capacity(records.len());
        let mut retry = None;
        for record in records {
            match self.handle_record(record).await {
                Ok(outcome) => {
                    tracing::info!(outcome = %outcome, "alarm message");
                    outcomes.push(outcome);
                }
                Err(Failure::DeadLetter(reason)) => {
                    let body = json!({"Records": [record]}).to_string();
                    outcomes.push(self.dead_letter(body, reason).await?);
                }
                Err(Failure::Retry(reason)) => {
                    tracing::warn!(error = %reason, "the message failed and is delivered again");
                    retry.get_or_insert(reason);
                }
            }
        }
        match retry {
            Some(reason) => Err(Failed(reason)),
            None => Ok(outcomes),
        }
    }

    async fn handle_record(&self, record: &Value) -> Result<Outcome, Failure> {
        let message = record
            .get("Sns")
            .and_then(|s| s.get("Message"))
            .and_then(Value::as_str)
            .ok_or_else(|| Failure::DeadLetter("the record has no SNS message".to_string()))?;
        let change =
            alarm::parse(message, &self.stage).map_err(|e| Failure::DeadLetter(e.to_string()))?;
        let name = change.alarm.name;
        let episode = match change.change {
            Change::Alarm { at } => self.episodes.start(name, at).await.map_err(store)?,
            Change::Ok => match self.episodes.live(name).await.map_err(store)? {
                Some(episode) => episode,
                None => {
                    return Ok(Outcome::NoLiveEpisode {
                        alarm: change.alarm_name,
                    })
                }
            },
            Change::Other => {
                return Ok(Outcome::Ignored {
                    alarm: change.alarm_name,
                })
            }
        };
        let resolve = change.change == Change::Ok;
        let n = Notification {
            alarm: change.alarm,
            alarm_name: change.alarm_name,
            episode,
            resolve,
        };
        self.publisher.publish(&n).await?;
        if resolve {
            self.episodes.end(name, episode).await.map_err(store)?;
        }
        Ok(Outcome::Published {
            key: n.key(),
            resolve,
        })
    }

    async fn dead_letter(&self, body: String, reason: String) -> Result<Outcome, Failed> {
        tracing::warn!(reason = %reason, "sent to the dead-letter queue");
        match self.dead_letters.send(body).await {
            Ok(()) => Ok(Outcome::DeadLettered { reason }),
            Err(e) => Err(Failed(format!(
                "{reason}; and the dead-letter queue refused it: {e}"
            ))),
        }
    }
}

impl<H: HttpClient, C: Clock> Notifier<H, C> {
    /// Handles one SNS event: what became of each record, or the reason it is delivered again.
    pub async fn handle_event(&self, event: &Value) -> Result<Vec<Outcome>, Failed> {
        match self {
            Notifier::NotHookedIn => {
                let outcome = Outcome::NotHookedIn;
                tracing::info!(outcome = %outcome, "alarm message");
                Ok(vec![outcome])
            }
            Notifier::Live(live) => live.handle_event(event).await,
        }
    }
}
