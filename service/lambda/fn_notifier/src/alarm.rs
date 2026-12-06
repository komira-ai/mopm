//! The stage's alarms as the notifier reads them (docs/design/central-login-and-notifications.md, section 4.1): the
//! table of the eight alarms and their kinds, and the CloudWatch message SNS delivers for a state change.
//!
//! An alarm is named `mopm-<stage>-<alarm>` in CloudWatch. The `<alarm>` part (`group-dlq-depth`) names it here, in
//! the dedupe key (`<kind>:<alarm>:<episode>`) and in the episode row (`alarm_episode#<alarm>`): one deployment of mopm
//! is one app, so the stage is not in the key. `sourceRef` is the full CloudWatch name, where a person finds the alarm.
//!
//! Title and body are fixed text per alarm: nothing of the message (its reason, its description, a metric's value) is
//! copied into a notification.

use jiff::Timestamp;
use serde::Deserialize;
use thiserror::Error;

/// A notification's severity, as the notification service spells it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Severity {
    Info,
    Warning,
    Error,
    Critical,
}

impl Severity {
    pub fn as_str(self) -> &'static str {
        match self {
            Severity::Info => "info",
            Severity::Warning => "warning",
            Severity::Error => "error",
            Severity::Critical => "critical",
        }
    }
}

/// One alarm of the stage and the notification it becomes.
#[derive(Debug, PartialEq, Eq)]
pub struct Alarm {
    /// The alarm's name without `mopm-<stage>-`.
    pub name: &'static str,
    /// The notification kind, one the stage's record declares.
    pub kind: &'static str,
    pub severity: Severity,
    pub title: &'static str,
    pub body: &'static str,
}

/// The eight alarms, in the order of section 4.1's table.
pub const ALARMS: [Alarm; 8] = [
    Alarm {
        name: "native-mirror-failed",
        kind: "native_mirror_failed",
        severity: Severity::Error,
        title: "The native mirror failed",
        body: "The native mirror failed at least once in its 6-hour period. It clears after a period with no errors.",
    },
    Alarm {
        name: "validate-dlq-depth",
        kind: "dead_letters",
        severity: Severity::Error,
        title: "A validate message is in the dead-letter queue",
        body: "A message of the validate queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.",
    },
    Alarm {
        name: "index-dlq-depth",
        kind: "dead_letters",
        severity: Severity::Error,
        title: "An index message is in the dead-letter queue",
        body: "A message of the index queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.",
    },
    Alarm {
        name: "group-dlq-depth",
        kind: "dead_letters",
        severity: Severity::Error,
        title: "A group message is in the dead-letter queue",
        body: "A message of the group queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.",
    },
    Alarm {
        name: "group-invariant",
        kind: "group_invariant",
        severity: Severity::Critical,
        title: "A committed group has a member a reader cannot account for",
        body: "A reader found a committed group with a member it cannot account for. It clears after a period with no such reading.",
    },
    Alarm {
        name: "group-pending-rows",
        kind: "group_pending_rows",
        severity: Severity::Warning,
        title: "A package holds 100 or more pending version rows",
        body: "A package holds 100 or more pending version rows. It clears when the maximum drops below 100.",
    },
    Alarm {
        name: "group-oldest-active",
        kind: "group_stalled",
        severity: Severity::Warning,
        title: "A group shows no sign of life",
        body: "A validating or committed group has shown no sign of life for 30 minutes. It clears when the age drops below 30 minutes.",
    },
    Alarm {
        name: "group-stalled",
        kind: "group_stalled",
        severity: Severity::Error,
        title: "The sweeper gave up resending a group",
        body: "The sweeper gave up resending a group, and a person decides what happens to it. It clears when the group is ended or left.",
    },
];

/// The alarm named `name` (without `mopm-<stage>-`), if it is one of the eight.
pub fn alarm(name: &str) -> Option<&'static Alarm> {
    ALARMS.iter().find(|a| a.name == name)
}

/// What a state change is to the notifier.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Change {
    /// `ALARM`, at this time in microseconds since the epoch: the episode, if it opens one.
    Alarm { at: i64 },
    /// `OK`.
    Ok,
    /// Any other state (`INSUFFICIENT_DATA`): no alarm action sends one, and the notifier takes it and does nothing.
    Other,
}

/// One alarm's state change, read from an SNS message.
#[derive(Debug, PartialEq, Eq)]
pub struct AlarmChange {
    pub alarm: &'static Alarm,
    /// The alarm's CloudWatch name, `mopm-<stage>-<alarm>`.
    pub alarm_name: String,
    pub change: Change,
}

/// Why an SNS message is not a state change of one of the stage's alarms. None of these is retried: the same message
/// would be refused again.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum MessageError {
    #[error("the message is not a CloudWatch alarm state change: {0}")]
    NotAnAlarm(String),
    #[error("the alarm {0} is not one of this stage's")]
    OtherStage(String),
    #[error("the alarm {0} is not one the notifier maps to a kind")]
    UnknownAlarm(String),
    #[error("the StateChangeTime {0:?} of an ALARM is not a time")]
    BadTime(String),
}

/// The members of CloudWatch's message the notifier reads; others are ignored.
#[derive(Deserialize)]
struct Wire {
    #[serde(rename = "AlarmName")]
    alarm_name: String,
    #[serde(rename = "NewStateValue")]
    new_state: String,
    #[serde(rename = "StateChangeTime", default)]
    state_change_time: Option<String>,
}

/// The time of a state change, `2026-12-05T10:15:30.123+0000` as CloudWatch writes it, in microseconds.
fn micros(text: &str) -> Option<i64> {
    Timestamp::strptime("%Y-%m-%dT%H:%M:%S%.f%z", text)
        .ok()
        .map(Timestamp::as_microsecond)
}

/// The state change `message` (an SNS record's `Message`) reports, for the stage `stage`.
pub fn parse(message: &str, stage: &str) -> Result<AlarmChange, MessageError> {
    let wire: Wire =
        serde_json::from_str(message).map_err(|e| MessageError::NotAnAlarm(e.to_string()))?;
    let short = wire
        .alarm_name
        .strip_prefix("mopm-")
        .and_then(|rest| rest.strip_prefix(stage))
        .and_then(|rest| rest.strip_prefix('-'))
        .ok_or_else(|| MessageError::OtherStage(wire.alarm_name.clone()))?;
    let alarm = alarm(short).ok_or_else(|| MessageError::UnknownAlarm(wire.alarm_name.clone()))?;
    let change = match wire.new_state.as_str() {
        "ALARM" => {
            let text = wire.state_change_time.unwrap_or_default();
            Change::Alarm {
                at: micros(&text).ok_or(MessageError::BadTime(text))?,
            }
        }
        "OK" => Change::Ok,
        _ => Change::Other,
    };
    Ok(AlarmChange {
        alarm,
        alarm_name: wire.alarm_name,
        change,
    })
}

/// The dedupe key of `alarm`'s episode `episode`: `<kind>:<alarm>:<episode>`.
pub fn dedupe_key(alarm: &Alarm, episode: i64) -> String {
    format!("{}:{}:{episode}", alarm.kind, alarm.name)
}
