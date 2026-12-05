//! The notifier on a hooked-in stage, against a scripted login service and notification service, a fake DynamoDB
//! held to the role's grants and a fake SQS: section 4.1's behaviours and its failure table.

use mopm_ports::http::HttpFailure;
use serde_json::{json, Value};

use crate::episodes::Episodes;
use crate::handler::{Failed, Outcome};
use crate::test_support::{
    body_json, dead_letters, dynamo_client, event, header, no_answer, record, reply, token, Rig,
    CONFIG_TABLE, FIRST, LATER, PUBLISH_URL, TOKEN_URL,
};

const DLQ_ALARM: &str = "mopm-beta-group-dlq-depth";
const KEY: &str = "dead_letters:group-dlq-depth:1796465730123000";

fn published(resolve: bool) -> Vec<Outcome> {
    vec![Outcome::Published {
        key: KEY.to_string(),
        resolve,
    }]
}

/// The publish body of the group dead-letter alarm's first episode.
fn notification(resolve: bool) -> Value {
    json!({
        "kind": "dead_letters",
        "severity": "error",
        "title": "A group message is in the dead-letter queue",
        "body": "A message of the group queue failed 3 times and sits in its dead-letter queue. It clears when the queue is redriven or emptied.",
        "sourceRef": DLQ_ALARM,
        "dedupeKey": KEY,
        "resolve": resolve
    })
}

fn live_row() -> Value {
    json!({"key": {"S": "alarm_episode#group-dlq-depth"}, "episode": {"N": FIRST.1.to_string()}, "live": {"BOOL": true}})
}

#[tokio::test]
async fn an_alarm_publishes_once_with_the_episode_in_the_key() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, r#"{"created":true}"#)]).await;
    let got = rig
        .notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await;
    assert_eq!(got, Ok(published(false)));
    let sent = rig.http.requests();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0].url, TOKEN_URL);
    assert_eq!(sent[1].url, PUBLISH_URL);
    assert_eq!(header(&sent[1], "authorization"), Some("Bearer svc-1"));
    assert_eq!(header(&sent[1], "content-type"), Some("application/json"));
    assert_eq!(body_json(&sent[1]), notification(false));
    assert_eq!(rig.row("group-dlq-depth"), Some(live_row()));
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_repeated_alarm_keeps_the_first_episode() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(200, "{}"),
    ])
    .await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
            .await,
        Ok(published(false))
    );
    // CloudWatch sends ALARM again five minutes later; SNS may also deliver the first one twice.
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", LATER.0))
            .await,
        Ok(published(false))
    );
    let sent = rig.http.requests();
    assert_eq!(sent.len(), 3, "the token is reused");
    assert_eq!(body_json(&sent[2]), notification(false));
    assert_eq!(rig.row("group-dlq-depth"), Some(live_row()));
}

#[tokio::test]
async fn an_ok_resolves_the_same_key_and_ends_the_episode() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(200, "{}"),
    ])
    .await;
    rig.notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await
        .unwrap();
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "OK", LATER.0))
            .await,
        Ok(published(true))
    );
    let sent = rig.http.requests();
    assert_eq!(body_json(&sent[2]), notification(true));
    assert_eq!(
        rig.row("group-dlq-depth"),
        Some(
            json!({"key": {"S": "alarm_episode#group-dlq-depth"}, "episode": {"N": FIRST.1.to_string()}, "ended": {"N": FIRST.1.to_string()}})
        )
    );
}

#[tokio::test]
async fn an_alarm_after_an_ended_episode_opens_a_new_one() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(200, "{}"),
        reply(201, "{}"),
    ])
    .await;
    for (state, time) in [("ALARM", FIRST.0), ("OK", FIRST.0), ("ALARM", LATER.0)] {
        rig.notifier
            .handle_event(&event(DLQ_ALARM, state, time))
            .await
            .unwrap();
    }
    let sent = rig.http.requests();
    assert_eq!(
        body_json(&sent[3])["dedupeKey"],
        format!("dead_letters:group-dlq-depth:{}", LATER.1)
    );
    assert_eq!(
        rig.row("group-dlq-depth"),
        Some(
            json!({"key": {"S": "alarm_episode#group-dlq-depth"}, "episode": {"N": LATER.1.to_string()}, "live": {"BOOL": true}})
        )
    );
}

#[tokio::test]
async fn an_ok_with_no_live_episode_publishes_nothing() {
    let rig = Rig::new(vec![]).await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "OK", FIRST.0))
            .await,
        Ok(vec![Outcome::NoLiveEpisode {
            alarm: DLQ_ALARM.to_string()
        }])
    );
    assert!(rig.http.requests().is_empty());
    assert_eq!(rig.row("group-dlq-depth"), None);
}

#[tokio::test]
async fn an_ok_repeated_after_the_resolve_publishes_nothing() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(200, "{}"),
    ])
    .await;
    for state in ["ALARM", "OK"] {
        rig.notifier
            .handle_event(&event(DLQ_ALARM, state, FIRST.0))
            .await
            .unwrap();
    }
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "OK", LATER.0))
            .await,
        Ok(vec![Outcome::NoLiveEpisode {
            alarm: DLQ_ALARM.to_string()
        }])
    );
    assert_eq!(rig.http.requests().len(), 3);
}

#[tokio::test]
async fn a_503_fails_the_message_and_the_episode_stays_live() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(503, "{}")]).await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
            .await,
        Err(Failed("the notification service answered 503".to_string()))
    );
    assert_eq!(rig.row("group-dlq-depth"), Some(live_row()));
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_failed_resolve_keeps_the_episode_live_for_the_next_delivery() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        no_answer(HttpFailure::Timeout),
        reply(200, "{}"),
    ])
    .await;
    rig.notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await
        .unwrap();
    let ok = event(DLQ_ALARM, "OK", LATER.0);
    assert_eq!(
        rig.notifier.handle_event(&ok).await,
        Err(Failed(
            "the notification service: HTTP request got no answer: timed out: login.example.com:443"
                .to_string()
        ))
    );
    assert_eq!(rig.row("group-dlq-depth"), Some(live_row()));
    // SNS delivers it again: the same key is resolved.
    assert_eq!(rig.notifier.handle_event(&ok).await, Ok(published(true)));
    assert_eq!(body_json(&rig.http.requests()[3]), notification(true));
}

#[tokio::test]
async fn a_connection_failure_fails_the_message() {
    let rig = Rig::new(vec![no_answer(HttpFailure::Connect)]).await;
    assert_eq!(
        rig.notifier.handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0)).await,
        Err(Failed(
            "the login service's service-token route: HTTP request got no answer: no connection: login.example.com:443"
                .to_string()
        ))
    );
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_422_goes_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(422, r#"{"error":"unknown_kind"}"#),
    ])
    .await;
    let e = event(DLQ_ALARM, "ALARM", FIRST.0);
    assert_eq!(
        rig.notifier.handle_event(&e).await,
        Ok(vec![Outcome::DeadLettered {
            reason: "the notification service answered 422".to_string()
        }])
    );
    assert_eq!(rig.http.requests().len(), 2, "sent once, not again");
    let letters = dead_letters(&rig.sqs);
    assert_eq!(letters.len(), 1);
    assert_eq!(serde_json::from_str::<Value>(&letters[0]).unwrap(), e);
}

#[tokio::test]
async fn a_404_from_the_token_route_goes_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![reply(404, "{}")]).await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
            .await,
        Ok(vec![Outcome::DeadLettered {
            reason: "the login service's service-token route answered 404".to_string()
        }])
    );
    assert_eq!(dead_letters(&rig.sqs).len(), 1);
}

#[tokio::test]
async fn a_401_gets_a_new_token_and_sends_once_more() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(401, "{}"),
        token("svc-2", 300),
        reply(201, "{}"),
    ])
    .await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
            .await,
        Ok(published(false))
    );
    let sent = rig.http.requests();
    let urls: Vec<&str> = sent.iter().map(|r| r.url.as_str()).collect();
    assert_eq!(urls, vec![TOKEN_URL, PUBLISH_URL, TOKEN_URL, PUBLISH_URL]);
    assert_eq!(header(&sent[1], "authorization"), Some("Bearer svc-1"));
    assert_eq!(header(&sent[3], "authorization"), Some("Bearer svc-2"));
    assert_eq!(body_json(&sent[3]), notification(false));
}

#[tokio::test]
async fn a_second_401_goes_to_the_dead_letter_queue() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(401, "{}"),
        token("svc-2", 300),
        reply(401, "{}"),
    ])
    .await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
            .await,
        Ok(vec![Outcome::DeadLettered {
            reason: "the notification service answered 401".to_string()
        }])
    );
    assert_eq!(rig.http.requests().len(), 4);
    assert_eq!(dead_letters(&rig.sqs).len(), 1);
}

#[tokio::test]
async fn a_token_is_reused_across_messages_until_60_seconds_before_it_expires() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(200, "{}"),
        token("svc-2", 300),
        reply(201, "{}"),
    ])
    .await;
    let e = event(DLQ_ALARM, "ALARM", FIRST.0);
    rig.notifier.handle_event(&e).await.unwrap();
    rig.clock.advance_millis(239_000);
    rig.notifier.handle_event(&e).await.unwrap();
    rig.clock.advance_millis(1_000);
    rig.notifier.handle_event(&e).await.unwrap();
    let sent = rig.http.requests();
    assert_eq!(header(&sent[1], "authorization"), Some("Bearer svc-1"));
    assert_eq!(header(&sent[2], "authorization"), Some("Bearer svc-1"));
    assert_eq!(sent[3].url, TOKEN_URL);
    assert_eq!(header(&sent[4], "authorization"), Some("Bearer svc-2"));
}

#[tokio::test]
async fn the_notification_copies_nothing_of_the_message_but_the_alarm_name() {
    let rig = Rig::new(vec![token("svc-1", 300), reply(201, "{}")]).await;
    rig.notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await
        .unwrap();
    let body = String::from_utf8(rig.http.requests()[1].body.clone()).unwrap();
    assert!(!body.contains("does not copy"), "{body}");
    assert_eq!(
        serde_json::from_str::<Value>(&body).unwrap(),
        notification(false)
    );
}

#[tokio::test]
async fn a_message_that_is_not_one_of_the_stages_alarms_goes_to_the_dead_letter_queue_at_once() {
    let rig = Rig::new(vec![]).await;
    let cases = [
        (
            event("mopm-gamma-group-dlq-depth", "ALARM", FIRST.0),
            "the alarm mopm-gamma-group-dlq-depth is not one of this stage's",
        ),
        (
            event("mopm-beta-api-errors", "ALARM", FIRST.0),
            "the alarm mopm-beta-api-errors is not one the notifier maps to a kind",
        ),
        (
            json!({"Records": [{"EventSource": "aws:sns", "Sns": {}}]}),
            "the record has no SNS message",
        ),
        (json!({"detail": "not SNS"}), "the event has no Records"),
    ];
    for (e, reason) in &cases {
        assert_eq!(
            rig.notifier.handle_event(e).await,
            Ok(vec![Outcome::DeadLettered {
                reason: reason.to_string()
            }])
        );
    }
    let letters: Vec<Value> = dead_letters(&rig.sqs)
        .iter()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    let sent: Vec<Value> = cases.into_iter().map(|(e, _)| e).collect();
    assert_eq!(letters, sent);
    assert!(rig.http.requests().is_empty());
}

#[tokio::test]
async fn an_insufficient_data_change_is_taken_and_nothing_is_done() {
    let rig = Rig::new(vec![]).await;
    assert_eq!(
        rig.notifier
            .handle_event(&event(DLQ_ALARM, "INSUFFICIENT_DATA", FIRST.0))
            .await,
        Ok(vec![Outcome::Ignored {
            alarm: DLQ_ALARM.to_string()
        }])
    );
    assert!(rig.http.requests().is_empty());
    assert_eq!(rig.row("group-dlq-depth"), None);
}

#[tokio::test]
async fn each_record_of_an_event_is_handled_and_one_failure_fails_the_event() {
    let rig = Rig::new(vec![
        token("svc-1", 300),
        reply(201, "{}"),
        reply(503, "{}"),
    ])
    .await;
    let message = |alarm: &str| crate::test_support::alarm_message(alarm, "ALARM", FIRST.0);
    let two = json!({"Records": [
        record(&message(DLQ_ALARM)),
        record(&message("mopm-beta-group-stalled")),
    ]});
    assert_eq!(
        rig.notifier.handle_event(&two).await,
        Err(Failed("the notification service answered 503".to_string()))
    );
    // Both episodes are open; a delivery again publishes the same two keys.
    assert_eq!(rig.row("group-dlq-depth"), Some(live_row()));
    assert!(rig.row("group-stalled").is_some());
    assert_eq!(
        rig.notifier.handle_event(&json!({"Records": []})).await,
        Ok(vec![])
    );
}

#[tokio::test]
async fn a_dead_letter_the_queue_refuses_fails_the_message() {
    let rig = Rig::with(vec![token("svc-1", 300), reply(422, "{}")], 400).await;
    let got = rig
        .notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await
        .unwrap_err();
    assert!(
        got.0.starts_with(
            "the notification service answered 422; and the dead-letter queue refused it: infrastructure fault: sqs SendMessage: "
        ),
        "{got}"
    );
}

#[test]
fn each_outcome_is_one_log_sentence() {
    let line = |o: Outcome| o.to_string();
    assert_eq!(
        line(Outcome::NotHookedIn),
        "the stage has no central block: the message is taken and nothing is published"
    );
    assert_eq!(
        line(Outcome::Published {
            key: KEY.to_string(),
            resolve: false
        }),
        format!("published {KEY}")
    );
    assert_eq!(
        line(Outcome::Published {
            key: KEY.to_string(),
            resolve: true
        }),
        format!("resolved {KEY}")
    );
    assert_eq!(
        line(Outcome::NoLiveEpisode {
            alarm: DLQ_ALARM.to_string()
        }),
        "mopm-beta-group-dlq-depth is OK with no live episode: nothing is published"
    );
    assert_eq!(
        line(Outcome::Ignored {
            alarm: DLQ_ALARM.to_string()
        }),
        "mopm-beta-group-dlq-depth changed to a state that is not published"
    );
    assert_eq!(
        line(Outcome::DeadLettered {
            reason: "x answered 422".to_string()
        }),
        "sent to the dead-letter queue: x answered 422"
    );
}

#[tokio::test]
async fn a_fault_of_the_config_table_fails_the_message() {
    // A role that may only read the table: the episode's write is refused.
    let rig = Rig::build(
        vec![],
        200,
        r#"{"config": {"actions": ["dynamodb:GetItem"]}}"#,
    )
    .await;
    let got = rig
        .notifier
        .handle_event(&event(DLQ_ALARM, "ALARM", FIRST.0))
        .await
        .unwrap_err();
    assert!(
        got.0
            .starts_with("the config table: infrastructure fault: put alarm episode: "),
        "{got}"
    );
    assert!(rig.http.requests().is_empty());
    assert!(dead_letters(&rig.sqs).is_empty());
}

#[tokio::test]
async fn a_live_row_without_an_integer_episode_fails_the_message() {
    for (episode, why) in [
        (
            json!({"S": "1796465730123000"}),
            "the config table: infrastructure fault: the live row of group-dlq-depth has no episode",
        ),
        (
            json!({"N": "1.5"}),
            "the config table: infrastructure fault: the episode of group-dlq-depth is not an integer",
        ),
    ] {
        let rig = Rig::new(vec![]).await;
        rig.dynamo.seed(
            CONFIG_TABLE,
            json!({"key": {"S": "alarm_episode#group-dlq-depth"}, "episode": episode, "live": {"BOOL": true}}),
        );
        assert_eq!(
            rig.notifier.handle_event(&event(DLQ_ALARM, "OK", FIRST.0)).await,
            Err(Failed(why.to_string()))
        );
    }
}

#[tokio::test]
async fn ending_an_episode_that_is_not_the_live_one_leaves_the_row_as_it_is() {
    let rig = Rig::new(vec![]).await;
    let episodes = Episodes::new(dynamo_client(&rig.dynamo.endpoint()), CONFIG_TABLE);
    assert_eq!(
        episodes.start("group-stalled", FIRST.1).await.unwrap(),
        FIRST.1
    );
    // A later episode's end does not end the first; a second end of it changes nothing.
    episodes.end("group-stalled", LATER.1).await.unwrap();
    assert_eq!(episodes.live("group-stalled").await.unwrap(), Some(FIRST.1));
    episodes.end("group-stalled", FIRST.1).await.unwrap();
    episodes.end("group-stalled", FIRST.1).await.unwrap();
    assert_eq!(episodes.live("group-stalled").await.unwrap(), None);
    assert_eq!(
        rig.row("group-stalled"),
        Some(
            json!({"key": {"S": "alarm_episode#group-stalled"}, "episode": {"N": FIRST.1.to_string()}, "ended": {"N": FIRST.1.to_string()}})
        )
    );
    // Every call was one the role's grants allow.
    for r in rig.dynamo.requests() {
        assert!(
            ["GetItem", "PutItem", "UpdateItem"].contains(&r.operation.as_str()),
            "{}",
            r.operation
        );
        assert!(r.signed);
    }
}
