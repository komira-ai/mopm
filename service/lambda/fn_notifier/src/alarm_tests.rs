//! The alarm table of section 4.1 and the CloudWatch message.

use serde_json::json;

use crate::alarm::{alarm, dedupe_key, parse, AlarmChange, Change, MessageError, Severity, ALARMS};
use crate::publish::Notification;
use crate::test_support::{alarm_message, FIRST};

#[test]
fn each_alarm_maps_to_the_kind_and_severity_of_the_design_table() {
    let table: Vec<(&str, &str, &str)> = ALARMS
        .iter()
        .map(|a| (a.name, a.kind, a.severity.as_str()))
        .collect();
    assert_eq!(
        table,
        vec![
            ("native-mirror-failed", "native_mirror_failed", "error"),
            ("validate-dlq-depth", "dead_letters", "error"),
            ("index-dlq-depth", "dead_letters", "error"),
            ("group-dlq-depth", "dead_letters", "error"),
            ("group-invariant", "group_invariant", "critical"),
            ("group-pending-rows", "group_pending_rows", "warning"),
            ("group-oldest-active", "group_stalled", "warning"),
            ("group-stalled", "group_stalled", "error"),
        ]
    );
    assert_eq!(Severity::Warning.as_str(), "warning");
    assert_eq!(alarm("group-stalled").unwrap().severity, Severity::Error);
    assert_eq!(alarm("mopm-beta-group-stalled"), None);
}

#[test]
fn the_title_and_body_are_the_fixed_text_of_each_alarm() {
    let text: Vec<(&str, &str, &str)> = ALARMS.iter().map(|a| (a.name, a.title, a.body)).collect();
    assert_eq!(
        text,
        vec![
            ("native-mirror-failed", "The native mirror failed", "The native mirror failed at least once in its 6-hour period. It clears after a period with no errors."),
            ("validate-dlq-depth", "A validate message is in the dead-letter queue", "A message of the validate queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied."),
            ("index-dlq-depth", "An index message is in the dead-letter queue", "A message of the index queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied."),
            ("group-dlq-depth", "A group message is in the dead-letter queue", "A message of the group queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied."),
            ("group-invariant", "A committed group has a member a reader cannot account for", "A reader found a committed group with a member it cannot account for. It clears after a period with no such reading."),
            ("group-pending-rows", "A package holds 100 or more pending version rows", "A package holds 100 or more pending version rows. It clears when the maximum drops below 100."),
            ("group-oldest-active", "A group shows no sign of life", "A validating or committed group has shown no sign of life for 30 minutes. It clears when the age drops below 30 minutes."),
            ("group-stalled", "The sweeper gave up resending a group", "The sweeper gave up resending a group, and a person decides what happens to it. It clears when the group is ended or left."),
        ]
    );
    // The notification service's limits: a title of 1 to 200 bytes on one line, a body of at most 4000 bytes.
    for a in &ALARMS {
        assert!(
            (1..=200).contains(&a.title.len()) && !a.title.contains('\n'),
            "{}",
            a.name
        );
        assert!(a.body.len() <= 4000, "{}", a.name);
    }
}

#[test]
fn a_notification_carries_the_fixed_text_the_full_name_as_source_ref_and_no_link() {
    let n = Notification {
        alarm: alarm("group-invariant").unwrap(),
        alarm_name: "mopm-beta-group-invariant".to_string(),
        episode: FIRST.1,
        resolve: false,
    };
    assert_eq!(
        n.to_json(),
        json!({
            "kind": "group_invariant",
            "severity": "critical",
            "title": "A committed group has a member a reader cannot account for",
            "body": "A reader found a committed group with a member it cannot account for. It clears after a period with no such reading.",
            "sourceRef": "mopm-beta-group-invariant",
            "dedupeKey": "group_invariant:group-invariant:1796465730123000",
            "resolve": false
        })
    );
}

#[test]
fn the_key_is_kind_alarm_and_episode_and_the_longest_is_under_100_bytes() {
    assert_eq!(
        dedupe_key(alarm("validate-dlq-depth").unwrap(), FIRST.1),
        "dead_letters:validate-dlq-depth:1796465730123000"
    );
    let longest = ALARMS
        .iter()
        .map(|a| dedupe_key(a, i64::MAX).len())
        .max()
        .unwrap();
    assert!(longest < 100, "{longest}");
}

#[test]
fn an_alarm_transition_is_read_with_its_time_in_microseconds() {
    let m = alarm_message("mopm-beta-group-dlq-depth", "ALARM", FIRST.0);
    assert_eq!(
        parse(&m, "beta"),
        Ok(AlarmChange {
            alarm: alarm("group-dlq-depth").unwrap(),
            alarm_name: "mopm-beta-group-dlq-depth".to_string(),
            change: Change::Alarm { at: FIRST.1 },
        })
    );
    // A time without a fraction, in another offset.
    let m = alarm_message(
        "mopm-beta-group-dlq-depth",
        "ALARM",
        "2026-12-05T11:15:30+0100",
    );
    assert_eq!(
        parse(&m, "beta").unwrap().change,
        Change::Alarm {
            at: FIRST.1 - 123_000
        }
    );
}

#[test]
fn an_ok_and_any_other_state_are_read_without_a_time() {
    let ok = json!({"AlarmName": "mopm-beta-group-stalled", "NewStateValue": "OK"}).to_string();
    assert_eq!(parse(&ok, "beta").unwrap().change, Change::Ok);
    let other = alarm_message("mopm-beta-group-stalled", "INSUFFICIENT_DATA", "not a time");
    assert_eq!(parse(&other, "beta").unwrap().change, Change::Other);
}

#[test]
fn a_message_that_is_not_one_of_the_stages_alarms_is_refused_by_name() {
    assert!(matches!(
        parse("not json", "beta"),
        Err(MessageError::NotAnAlarm(_))
    ));
    assert!(matches!(
        parse(
            &json!({"AlarmName": "mopm-beta-group-stalled"}).to_string(),
            "beta"
        ),
        Err(MessageError::NotAnAlarm(_))
    ));
    let refused = |name: &str| {
        parse(&alarm_message(name, "ALARM", FIRST.0), "beta")
            .unwrap_err()
            .to_string()
    };
    assert_eq!(
        refused("mopm-gamma-group-stalled"),
        "the alarm mopm-gamma-group-stalled is not one of this stage's"
    );
    assert_eq!(
        refused("mopm-betax-group-stalled"),
        "the alarm mopm-betax-group-stalled is not one of this stage's"
    );
    assert_eq!(
        refused("other-beta-group-stalled"),
        "the alarm other-beta-group-stalled is not one of this stage's"
    );
    assert_eq!(
        refused("mopm-beta-api-errors"),
        "the alarm mopm-beta-api-errors is not one the notifier maps to a kind"
    );
}

#[test]
fn an_alarm_without_a_readable_time_is_refused_by_name() {
    let m = alarm_message("mopm-beta-group-stalled", "ALARM", "yesterday");
    assert_eq!(
        parse(&m, "beta").unwrap_err().to_string(),
        "the StateChangeTime \"yesterday\" of an ALARM is not a time"
    );
    let m = json!({"AlarmName": "mopm-beta-group-stalled", "NewStateValue": "ALARM"}).to_string();
    assert_eq!(parse(&m, "beta"), Err(MessageError::BadTime(String::new())));
}
