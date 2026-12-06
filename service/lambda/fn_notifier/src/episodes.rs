//! An alarm's episodes in the stage's `config` table (docs/design/central-login-and-notifications.md, section 4.1):
//! one row per alarm, key `alarm_episode#<alarm>`.
//!
//! ```json
//! { "key": "alarm_episode#group-dlq-depth", "episode": 1796036130123000, "live": true }
//! ```
//!
//! `episode` is the time of the `ALARM` transition that opened it, in microseconds. A row is live while it has `live`;
//! ending it removes `live` and records `ended` (the episode it ended), so the row stays and nothing is deleted. The
//! table's key is `key`, as for `stage_settings`; this is a new row type, read and written by the notifier only.
//!
//! * [`Episodes::start`] writes a live row for an `ALARM`, on the condition that the alarm has no live row, so a
//!   repeated `ALARM` keeps the first episode: it answers the episode that is live after it.
//! * [`Episodes::live`] reads the live episode for an `OK`.
//! * [`Episodes::end`] ends that episode once its resolve is published, on the condition that it is still the live
//!   one; a row already ended, or replaced by a later episode, is left as it is.
//!
//! Reads are strongly consistent. A fault of the table fails the message, which is delivered again.

use aws_sdk_dynamodb::error::DisplayErrorContext;
use aws_sdk_dynamodb::operation::put_item::PutItemError;
use aws_sdk_dynamodb::operation::update_item::UpdateItemError;
use aws_sdk_dynamodb::types::AttributeValue;
use aws_sdk_dynamodb::Client;
use mopm_ports::error::{PortError, PortResult};

/// The prefix of an episode row's key.
pub const ROW_PREFIX: &str = "alarm_episode#";

fn fault<E: std::error::Error + 'static>(what: &str, e: E) -> PortError {
    PortError::fault(format!("{what}: {}", DisplayErrorContext(e)))
}

fn s(v: &str) -> AttributeValue {
    AttributeValue::S(v.to_string())
}

fn n(v: i64) -> AttributeValue {
    AttributeValue::N(v.to_string())
}

/// The episode rows of one stage's `config` table.
pub struct Episodes {
    client: Client,
    table: String,
}

impl Episodes {
    /// The rows of `table` (`mopm-<stage>-config`).
    pub fn new(client: Client, table: impl Into<String>) -> Episodes {
        Episodes {
            client,
            table: table.into(),
        }
    }

    fn key(alarm: &str) -> AttributeValue {
        s(&format!("{ROW_PREFIX}{alarm}"))
    }

    /// Opens the episode `at` of `alarm` unless one is live, and answers the live episode.
    pub async fn start(&self, alarm: &str, at: i64) -> PortResult<i64> {
        let put = self
            .client
            .put_item()
            .table_name(&self.table)
            .item("key", Episodes::key(alarm))
            .item("episode", n(at))
            .item("live", AttributeValue::Bool(true))
            .condition_expression("attribute_not_exists(#live)")
            .expression_attribute_names("#live", "live")
            .send()
            .await;
        match put {
            Ok(_) => Ok(at),
            Err(e)
                if e.as_service_error()
                    .is_some_and(PutItemError::is_conditional_check_failed_exception) =>
            {
                self.live(alarm).await?.ok_or_else(|| {
                    PortError::fault(format!(
                        "the live episode of {alarm} ended while it was opened again"
                    ))
                })
            }
            Err(e) => Err(fault("put alarm episode", e)),
        }
    }

    /// The live episode of `alarm`, if it has one.
    pub async fn live(&self, alarm: &str) -> PortResult<Option<i64>> {
        let got = self
            .client
            .get_item()
            .table_name(&self.table)
            .key("key", Episodes::key(alarm))
            .consistent_read(true)
            .send()
            .await
            .map_err(|e| fault("get alarm episode", e))?;
        let Some(item) = got.item else {
            return Ok(None);
        };
        if !matches!(item.get("live"), Some(AttributeValue::Bool(true))) {
            return Ok(None);
        }
        match item.get("episode") {
            Some(AttributeValue::N(v)) => v
                .parse()
                .map(Some)
                .map_err(|_| PortError::fault(format!("the episode of {alarm} is not an integer"))),
            _ => Err(PortError::fault(format!(
                "the live row of {alarm} has no episode"
            ))),
        }
    }

    /// Ends the episode `episode` of `alarm`, if it is the live one.
    pub async fn end(&self, alarm: &str, episode: i64) -> PortResult<()> {
        let update = self
            .client
            .update_item()
            .table_name(&self.table)
            .key("key", Episodes::key(alarm))
            .update_expression("SET #ended = :episode REMOVE #live")
            .condition_expression("attribute_exists(#live) AND #episode = :episode")
            .expression_attribute_names("#ended", "ended")
            .expression_attribute_names("#live", "live")
            .expression_attribute_names("#episode", "episode")
            .expression_attribute_values(":episode", n(episode))
            .send()
            .await;
        match update {
            Ok(_) => Ok(()),
            Err(e)
                if e.as_service_error()
                    .is_some_and(UpdateItemError::is_conditional_check_failed_exception) =>
            {
                Ok(())
            }
            Err(e) => Err(fault("end alarm episode", e)),
        }
    }
}
