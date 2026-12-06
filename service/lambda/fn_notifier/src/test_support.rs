//! What the unit tests share: the stage's key and central settings, scripted answers of the two services, the SNS
//! events of an alarm, and a notifier over a fake DynamoDB (held to the role's grants) and a fake SQS on loopback.

use std::sync::Arc;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use jiff::Timestamp;
use mopm_ports::env::Clock;
use mopm_ports::error::PortResult;
use mopm_ports::http::{HttpClient, HttpError, HttpFailure, HttpRequest, HttpResponse};
use mopm_testing::env::FixedClock;
use mopm_testing::fake_dynamo::{FakeConfig, FakeDynamo, Grants};
use mopm_testing::fake_http::{Answer, FakeHttp, Reply, Seen};
use mopm_testing::scripted_http::ScriptedHttp;
use serde_json::{json, Value};

use crate::credential::AppKey;
use crate::dead_letters::DeadLetters;
use crate::episodes::Episodes;
use crate::handler::{Live, Notifier};
use crate::publish::Publisher;
use crate::recipients::Recipients;
use crate::tokens::ServiceTokens;

/// The role's grants, the file the stack's test holds the notifier's role to.
pub const ROLE_GRANTS: &str = include_str!("../tests/fixtures/role_grants.json");
pub const STAGE: &str = "beta";
pub const CONFIG_TABLE: &str = "mopm-beta-config";
pub const MEMBERS_TABLE: &str = "mopm-beta-namespace_members";
pub const USERS_TABLE: &str = "mopm-beta-users";
pub const DLQ: &str = "mopm-beta-notifier-dlq";
pub const ISSUER: &str = "https://login.example.com";
pub const NOTIFICATIONS: &str = "https://notify.example.com";
pub const APP_ID: &str = "app_mopm-beta";
pub const NOTIFICATIONS_APP_ID: &str = "app_notifications";
pub const TOKEN_URL: &str = "https://login.example.com/v1/identity/service-token";
pub const PUBLISH_URL: &str = "https://notify.example.com/v1/notifications";

/// 2026-12-05T10:00:00Z.
pub const NOW_MS: i64 = 1_796_464_800_000;
/// `2026-12-05T10:15:30.123+0000`, as CloudWatch writes a state change's time, and the same in microseconds.
pub const FIRST: (&str, i64) = ("2026-12-05T10:15:30.123+0000", 1_796_465_730_123_000);
/// Five minutes later.
pub const LATER: (&str, i64) = ("2026-12-05T10:20:30.000+0000", 1_796_466_030_000_000);

/// The test key's private scalar: 32 bytes of 7, a valid P-256 scalar.
pub const SCALAR: [u8; 32] = [7; 32];

/// The secret's value for [`SCALAR`].
pub fn key_secret() -> String {
    URL_SAFE_NO_PAD.encode(SCALAR)
}

pub fn app_key() -> AppKey {
    AppKey::from_secret(&key_secret()).unwrap()
}

pub fn at(ms: i64) -> Timestamp {
    Timestamp::from_millisecond(ms).unwrap()
}

pub fn service_tokens() -> ServiceTokens {
    ServiceTokens::new(app_key(), ISSUER, APP_ID, NOTIFICATIONS_APP_ID)
}

pub fn reply(status: u16, body: &str) -> Result<HttpResponse, HttpError> {
    Ok(HttpResponse {
        status,
        headers: vec![("content-type".into(), "application/json".into())],
        body: body.as_bytes().to_vec(),
    })
}

/// A 200 of the service-token route.
pub fn token(token: &str, expires_in_seconds: i64) -> Result<HttpResponse, HttpError> {
    reply(
        200,
        &json!({"token": token, "audience": NOTIFICATIONS_APP_ID, "actingOrgId": "org_0123", "expiresInSeconds": expires_in_seconds})
            .to_string(),
    )
}

pub fn no_answer(failure: HttpFailure) -> Result<HttpResponse, HttpError> {
    Err(HttpError {
        failure,
        detail: "login.example.com:443".to_string(),
    })
}

/// A scripted client the test keeps a handle on after the notifier owns it.
#[derive(Clone)]
pub struct Shared(pub Arc<ScriptedHttp>);

impl Shared {
    pub fn new(script: Vec<Result<HttpResponse, HttpError>>) -> Shared {
        Shared(Arc::new(ScriptedHttp::new(script)))
    }

    pub fn requests(&self) -> Vec<HttpRequest> {
        self.0.requests()
    }
}

impl HttpClient for Shared {
    async fn send(&self, req: HttpRequest) -> PortResult<HttpResponse> {
        self.0.send(req).await
    }
}

/// A fixed clock the test moves after the notifier owns it.
#[derive(Clone)]
pub struct SharedClock(pub Arc<FixedClock>);

impl Clock for SharedClock {
    fn now(&self) -> Timestamp {
        self.0.now()
    }
}

/// The value of `name` among a request's headers.
pub fn header<'a>(req: &'a HttpRequest, name: &str) -> Option<&'a str> {
    req.headers
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.as_str())
}

pub fn body_json(req: &HttpRequest) -> Value {
    serde_json::from_slice(&req.body).unwrap()
}

/// CloudWatch's message for `alarm` (the full name) changing to `state` at `time`, with a reason and description a
/// notification must never copy.
pub fn alarm_message(alarm: &str, state: &str, time: &str) -> String {
    json!({
        "AlarmName": alarm,
        "AlarmDescription": "a description the notification does not copy",
        "NewStateValue": state,
        "NewStateReason": "a reason the notification does not copy",
        "StateChangeTime": time,
        "Region": "US East (N. Virginia)",
        "OldStateValue": "OK"
    })
    .to_string()
}

/// One SNS record carrying `message`.
pub fn record(message: &str) -> Value {
    json!({
        "EventSource": "aws:sns",
        "EventVersion": "1.0",
        "Sns": {"Type": "Notification", "MessageId": "msg-1", "Subject": null, "Message": message}
    })
}

/// The SNS event of `alarm` (the full name) changing to `state` at `time`.
pub fn event(alarm: &str, state: &str, time: &str) -> Value {
    json!({"Records": [record(&alarm_message(alarm, state, time))]})
}

/// One SQS record carrying `body`, as the notify queue's event source mapping delivers it.
pub fn sqs_record(body: &str) -> Value {
    json!({
        "messageId": "sqs-1",
        "receiptHandle": "handle-1",
        "body": body,
        "eventSource": "aws:sqs",
        "eventSourceARN": "arn:aws:sqs:us-east-1:123456789012:mopm-beta-notify"
    })
}

/// The SQS event of one message with `body`.
pub fn sqs_event(body: &Value) -> Value {
    json!({"Records": [sqs_record(&body.to_string())]})
}

pub fn dynamo_client(endpoint: &str) -> aws_sdk_dynamodb::Client {
    let config = aws_sdk_dynamodb::Config::builder()
        .behavior_version(aws_sdk_dynamodb::config::BehaviorVersion::latest())
        .region(aws_sdk_dynamodb::config::Region::new("us-east-1"))
        .endpoint_url(endpoint)
        .credentials_provider(aws_sdk_dynamodb::config::Credentials::new(
            "AKIDFAKE",
            "fakesecret",
            None,
            None,
            "static",
        ))
        .build();
    aws_sdk_dynamodb::Client::from_conf(config)
}

pub fn sqs_client(endpoint: &str) -> aws_sdk_sqs::Client {
    let config = aws_sdk_sqs::Config::builder()
        .behavior_version(aws_sdk_sqs::config::BehaviorVersion::latest())
        .region(aws_sdk_sqs::config::Region::new("us-east-1"))
        .endpoint_url(endpoint)
        .credentials_provider(aws_sdk_sqs::config::Credentials::new(
            "AKIDFAKE",
            "fakesecret",
            None,
            None,
            "static",
        ))
        .build();
    aws_sdk_sqs::Client::from_conf(config)
}

/// The fake DynamoDB of stage `beta` under a role with `grants` (in the format of the role's grants file).
pub fn fake_dynamo(grants: &str) -> FakeDynamo {
    FakeDynamo::start(
        FakeConfig::registry(STAGE).with_grants("mopm-beta-", Grants::parse(grants).unwrap()),
    )
}

/// A fake SQS: `GetQueueUrl` of the notifier's queue, and `SendMessage` answered with `send_status`.
pub fn fake_sqs(send_status: u16) -> FakeHttp {
    let json = |status: u16, body: Value| {
        Answer::Reply(
            Reply::new(status)
                .header("content-type", "application/x-amz-json-1.0")
                .body(body.to_string()),
        )
    };
    FakeHttp::with_handler(move |seen: &Seen| match seen.header("x-amz-target") {
        Some("AmazonSQS.GetQueueUrl") => json(
            200,
            json!({"QueueUrl": format!("https://sqs.example.com/queue/{DLQ}")}),
        ),
        Some("AmazonSQS.SendMessage") if send_status == 200 => {
            json(200, json!({"MessageId": "dl-1"}))
        }
        Some("AmazonSQS.SendMessage") => json(
            send_status,
            json!({"__type": "com.amazonaws.sqs#InvalidParameterValue", "message": "fake: the queue refuses"}),
        ),
        _ => Answer::Reply(Reply::new(400)),
    })
}

/// The bodies the fake SQS was sent with `SendMessage`.
pub fn dead_letters(sqs: &FakeHttp) -> Vec<String> {
    sqs.requests()
        .iter()
        .filter(|s| s.header("x-amz-target") == Some("AmazonSQS.SendMessage"))
        .map(|s| {
            s.json().unwrap()["MessageBody"]
                .as_str()
                .unwrap()
                .to_string()
        })
        .collect()
}

/// A hooked-in notifier of stage `beta` and what the test reads afterwards.
pub struct Rig {
    pub dynamo: FakeDynamo,
    pub sqs: FakeHttp,
    pub http: Shared,
    pub clock: Arc<FixedClock>,
    pub notifier: Notifier<Shared, SharedClock>,
}

impl Rig {
    /// The notifier with the two services answering `script`, the queue's sends answered `send_status`.
    pub async fn with(script: Vec<Result<HttpResponse, HttpError>>, send_status: u16) -> Rig {
        Rig::build(script, send_status, ROLE_GRANTS).await
    }

    /// The same, the table held to `grants` instead of the role's.
    pub async fn build(
        script: Vec<Result<HttpResponse, HttpError>>,
        send_status: u16,
        grants: &str,
    ) -> Rig {
        let dynamo = fake_dynamo(grants);
        let sqs = fake_sqs(send_status);
        let http = Shared::new(script);
        let clock = Arc::new(FixedClock::at_millis(NOW_MS));
        let dead = DeadLetters::locate(sqs_client(&sqs.endpoint()), DLQ)
            .await
            .unwrap();
        let live = Live::new(
            STAGE,
            Episodes::new(dynamo_client(&dynamo.endpoint()), CONFIG_TABLE),
            Recipients::new(
                dynamo_client(&dynamo.endpoint()),
                MEMBERS_TABLE,
                USERS_TABLE,
            ),
            dead,
            Publisher::new(
                http.clone(),
                SharedClock(clock.clone()),
                service_tokens(),
                NOTIFICATIONS,
            ),
        );
        Rig {
            dynamo,
            sqs,
            http,
            clock,
            notifier: Notifier::Live(Box::new(live)),
        }
    }

    pub async fn new(script: Vec<Result<HttpResponse, HttpError>>) -> Rig {
        Rig::with(script, 200).await
    }

    /// A row of `namespace_members`: `account` holds `role` in `namespace`.
    pub fn member(&self, namespace: &str, account: u64, role: &str) {
        self.dynamo.seed(
            MEMBERS_TABLE,
            json!({"namespace": {"S": namespace}, "member": {"S": account.to_string()}, "role": {"S": role}}),
        );
    }

    /// The `users` row of `account`, linked to the person `login` (`<iss>#<sub>`).
    pub fn linked(&self, account: u64, login: &str) {
        self.dynamo.seed(
            USERS_TABLE,
            json!({"github_id": {"S": account.to_string()}, "login": {"S": login}}),
        );
    }

    /// The episode row of `alarm` (the short name), as DynamoDB holds it.
    pub fn row(&self, alarm: &str) -> Option<Value> {
        let key = format!("alarm_episode#{alarm}");
        self.dynamo
            .dump(CONFIG_TABLE)
            .into_iter()
            .find(|i| i["key"]["S"] == key.as_str())
    }
}
