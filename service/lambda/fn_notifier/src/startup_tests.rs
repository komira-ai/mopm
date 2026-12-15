//! The cold start: a stage without `central` is not hooked in and reads nothing past its settings; a stage with it
//! reads its key and finds its queue, and each missing piece stops the start by name; `--central-endpoint`'s origin
//! moves both central services, keeping their paths.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};

use mopm_ports::error::{PortError, PortResult};
use mopm_ports::secrets::SecretReader;
use mopm_testing::fake_dynamo::FakeDynamo;
use mopm_testing::fake_http::{Answer, FakeHttp, Reply};
use mopm_testing::memory_publish::MemorySecrets;
use mopm_web::settings::{parse_function_name, FunctionName};
use serde_json::{json, Value};

use crate::args::CentralEndpoint;
use crate::handler::{Notifier, Outcome};
use crate::startup::{cold_start, AwsClients, StartupError};
use crate::test_support::{
    dynamo_client, event, fake_dynamo, fake_sqs, key_secret, reply, sqs_client, sqs_event, token,
    Shared, SharedClock, FIRST, NOW_MS, ROLE_GRANTS,
};

const SECRET: &str = "mopm/beta/app-credential-key";

fn name() -> FunctionName {
    parse_function_name(Some(std::ffi::OsStr::new("mopm-beta-notifier"))).unwrap()
}

/// The stage's settings item, as the config table answers it; with `central`, the six `central_*` attributes.
fn settings(central: bool) -> BTreeMap<String, Value> {
    let mut item = json!({
        "key": "stage_settings",
        "redirect_uri": "https://beta.mopm.dev/api/v2/auth/web/callback",
        "site_origin": "https://beta.mopm.dev",
        "require_2fa": false,
        "e2b_domain": "e2b.example",
        "sandbox_timeout_s": 600
    });
    if central {
        for (k, v) in [
            ("central_issuer_url", "https://login.example.com"),
            ("central_notifications_url", "https://notify.example.com"),
            ("central_app_id", "app_mopm-beta"),
            ("central_organization_id", "org_0123"),
            ("central_notifications_app_id", "app_notifications"),
            ("central_sign_in", "off"),
        ] {
            item[k] = json!(v);
        }
    }
    [("stage_settings".to_string(), item)].into_iter().collect()
}

struct Fakes {
    dynamo: FakeDynamo,
    sqs: FakeHttp,
}

impl Fakes {
    fn start(sqs: FakeHttp) -> Fakes {
        Fakes {
            dynamo: fake_dynamo(ROLE_GRANTS),
            sqs,
        }
    }

    fn clients(&self) -> AwsClients {
        AwsClients {
            dynamo: dynamo_client(&self.dynamo.endpoint()),
            sqs: sqs_client(&self.sqs.endpoint()),
        }
    }
}

fn clock() -> SharedClock {
    SharedClock(std::sync::Arc::new(
        mopm_testing::env::FixedClock::at_millis(NOW_MS),
    ))
}

/// A secret reader that fails.
struct BrokenSecrets;

impl SecretReader for BrokenSecrets {
    async fn read(&self, _secret_id: &str) -> PortResult<Option<String>> {
        Err(PortError::fault("secrets manager is down"))
    }
}

async fn start_with(
    central: bool,
    secrets: &impl SecretReader,
    fakes: &Fakes,
    http: impl FnOnce() -> PortResult<Shared>,
) -> Result<Notifier<Shared, SharedClock>, StartupError> {
    cold_start(
        &name(),
        &settings(central),
        secrets,
        fakes.clients(),
        http,
        clock(),
        None,
    )
    .await
}

#[tokio::test]
async fn a_stage_without_central_takes_each_message_and_publishes_nothing() {
    let fakes = Fakes::start(fake_sqs(200));
    let notifier = start_with(false, &BrokenSecrets, &fakes, || -> PortResult<Shared> {
        panic!("a stage without central builds no HTTPS client")
    })
    .await
    .unwrap();
    assert!(matches!(notifier, Notifier::NotHookedIn));
    for e in [
        event("mopm-beta-group-dlq-depth", "ALARM", FIRST.0),
        event("mopm-beta-group-dlq-depth", "OK", FIRST.0),
        json!({"not": "an SNS event"}),
    ] {
        assert_eq!(
            notifier.handle_event(&e).await,
            Ok(vec![Outcome::NotHookedIn])
        );
    }
    // No secret was read (the reader fails), and neither the table nor the queue was called.
    assert!(fakes.dynamo.requests().is_empty());
    assert!(fakes.sqs.requests().is_empty());
}

#[tokio::test]
async fn a_stage_without_central_takes_an_account_event_and_calls_nothing() {
    let fakes = Fakes::start(fake_sqs(200));
    let notifier = start_with(false, &BrokenSecrets, &fakes, || -> PortResult<Shared> {
        panic!("a stage without central builds no HTTPS client")
    })
    .await
    .unwrap();
    let event = sqs_event(
        &json!({"kind": "api_token_created", "token_id": "tok_0123456789abcdef01234567", "github_id": 101}),
    );
    assert_eq!(
        notifier.handle_event(&event).await,
        Ok(vec![Outcome::NotHookedIn])
    );
    assert!(fakes.dynamo.requests().is_empty());
    assert!(fakes.sqs.requests().is_empty());
}

#[tokio::test]
async fn a_stage_with_central_reads_owners_and_users_from_its_own_tables() {
    let fakes = Fakes::start(fake_sqs(200));
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let http = Shared::new(vec![token("svc-1", 300), reply(201, "{}")]);
    let handle = http.clone();
    let notifier = start_with(true, &secrets, &fakes, || Ok(http))
        .await
        .unwrap();
    fakes.dynamo.seed(
        "mopm-beta-namespace_members",
        json!({"namespace": {"S": "acme"}, "member": {"S": "303"}, "role": {"S": "owner"}}),
    );
    for account in ["101", "303"] {
        fakes.dynamo.seed(
            "mopm-beta-users",
            json!({"github_id": {"S": account}, "login": {"S": format!("https://login.example.com#sub-{account}")}}),
        );
    }
    let event = sqs_event(
        &json!({"kind": "namespace_member_added", "namespace": "acme", "member": 101, "actor": 202, "at": "2026-12-05T10:00:00.000Z"}),
    );
    assert_eq!(
        notifier.handle_event(&event).await,
        Ok(vec![Outcome::Published {
            key: "namespace_member_added:acme:101:2026-12-05T10:00:00.000Z".to_string(),
            resolve: false
        }])
    );
    let tables: Vec<(String, String)> = fakes
        .dynamo
        .requests()
        .iter()
        .map(|r| {
            (
                r.operation.clone(),
                r.body["TableName"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    assert_eq!(
        tables,
        vec![
            (
                "Query".to_string(),
                "mopm-beta-namespace_members".to_string()
            ),
            ("GetItem".to_string(), "mopm-beta-users".to_string()),
            ("GetItem".to_string(), "mopm-beta-users".to_string()),
        ]
    );
    let sent = handle.requests();
    assert_eq!(
        serde_json::from_slice::<Value>(&sent[1].body).unwrap()["recipients"],
        json!([
            {"iss": "https://login.example.com", "sub": "sub-101"},
            {"iss": "https://login.example.com", "sub": "sub-303"}
        ])
    );
}

#[tokio::test]
async fn a_stage_with_central_reads_its_key_finds_its_queue_and_builds_its_client_once() {
    let fakes = Fakes::start(fake_sqs(200));
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let built = AtomicUsize::new(0);
    let notifier = start_with(true, &secrets, &fakes, || {
        built.fetch_add(1, Ordering::SeqCst);
        Ok(Shared::new(vec![]))
    })
    .await
    .unwrap();
    assert!(matches!(notifier, Notifier::Live(_)));
    assert_eq!(built.load(Ordering::SeqCst), 1);
    let targets: Vec<Option<String>> = fakes
        .sqs
        .requests()
        .iter()
        .map(|s| s.header("x-amz-target").map(str::to_string))
        .collect();
    assert_eq!(targets, vec![Some("AmazonSQS.GetQueueUrl".to_string())]);
    assert_eq!(
        fakes.sqs.requests()[0].json().unwrap()["QueueName"],
        "mopm-beta-notifier-dlq"
    );
    // It reads the stage's own rows: an OK with no episode publishes nothing.
    assert_eq!(
        notifier
            .handle_event(&event("mopm-beta-group-stalled", "OK", FIRST.0))
            .await,
        Ok(vec![Outcome::NoLiveEpisode {
            alarm: "mopm-beta-group-stalled".to_string()
        }])
    );
    let read = &fakes.dynamo.requests()[0];
    assert_eq!(read.operation, "GetItem");
    assert_eq!(read.body["TableName"], "mopm-beta-config");
    assert_eq!(read.body["Key"]["key"]["S"], "alarm_episode#group-stalled");
}

#[tokio::test]
async fn a_hooked_in_stage_without_a_usable_key_does_not_start() {
    let fakes = Fakes::start(fake_sqs(200));
    let no_client = || -> PortResult<Shared> { panic!("no client before the key") };
    let empty = MemorySecrets::new();
    let blank = MemorySecrets::new();
    blank.set(SECRET, " \n");
    let padded = MemorySecrets::new();
    padded.set(SECRET, &format!("{}=", key_secret()));
    let message = |r: Result<Notifier<Shared, SharedClock>, StartupError>| match r {
        Ok(_) => panic!("started"),
        Err(e) => e.to_string(),
    };
    assert_eq!(
        message(start_with(true, &empty, &fakes, no_client).await),
        "the secret mopm/beta/app-credential-key does not exist"
    );
    assert_eq!(
        message(start_with(true, &blank, &fakes, no_client).await),
        "the secret mopm/beta/app-credential-key is empty"
    );
    assert_eq!(
        message(start_with(true, &padded, &fakes, no_client).await),
        "the secret mopm/beta/app-credential-key: the app credential key is not base64url without padding"
    );
    assert_eq!(
        message(start_with(true, &BrokenSecrets, &fakes, no_client).await),
        "reading the secret mopm/beta/app-credential-key: infrastructure fault: secrets manager is down"
    );
    assert!(fakes.sqs.requests().is_empty());
}

#[tokio::test]
async fn a_hooked_in_stage_without_its_queue_or_its_client_does_not_start() {
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let refused = FakeHttp::with_handler(|_| {
        Answer::Reply(
            Reply::new(400)
                .header("content-type", "application/x-amz-json-1.0")
                .body(
                    json!({"__type": "com.amazonaws.sqs#QueueDoesNotExist", "message": "no such queue"})
                        .to_string(),
                ),
        )
    });
    let fakes = Fakes::start(refused);
    let r = start_with(true, &secrets, &fakes, || -> PortResult<Shared> {
        panic!("no client before the queue")
    })
    .await;
    let e = r.err().unwrap().to_string();
    assert!(
        e.starts_with("the dead-letter queue: infrastructure fault: sqs GetQueueUrl: "),
        "{e}"
    );

    let fakes = Fakes::start(fake_sqs(200));
    let r = start_with(true, &secrets, &fakes, || {
        Err(PortError::fault("no root certificates to trust"))
    })
    .await;
    assert_eq!(
        r.err().unwrap().to_string(),
        "the HTTPS client: infrastructure fault: no root certificates to trust"
    );
}

#[tokio::test]
async fn a_queue_url_missing_from_the_answer_stops_the_start() {
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let empty = FakeHttp::with_handler(|_| {
        Answer::Reply(
            Reply::new(200)
                .header("content-type", "application/x-amz-json-1.0")
                .body("{}"),
        )
    });
    let fakes = Fakes::start(empty);
    let r = start_with(true, &secrets, &fakes, || Ok(Shared::new(vec![]))).await;
    assert_eq!(
        r.err().unwrap().to_string(),
        "the dead-letter queue: infrastructure fault: sqs GetQueueUrl of mopm-beta-notifier-dlq answered no URL"
    );
}

#[tokio::test]
async fn a_central_endpoint_moves_both_services_to_its_origin_and_keeps_their_paths() {
    let fakes = Fakes::start(fake_sqs(200));
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let http = Shared::new(vec![token("svc-1", 300), reply(201, "{}")]);
    let handle = http.clone();
    let mut item = settings(true);
    item.get_mut("stage_settings").unwrap()["central_notifications_url"] =
        json!("https://notify.example.com/v1");
    let endpoint = CentralEndpoint::parse("https://127.0.0.1:4443".to_string()).unwrap();
    let notifier = cold_start(
        &name(),
        &item,
        &secrets,
        fakes.clients(),
        || Ok(http),
        clock(),
        Some(&endpoint),
    )
    .await
    .unwrap();
    assert_eq!(
        notifier
            .handle_event(&event("mopm-beta-group-dlq-depth", "ALARM", FIRST.0))
            .await,
        Ok(vec![Outcome::Published {
            key: "dead_letters:group-dlq-depth:1796465730123000".to_string(),
            resolve: false
        }])
    );
    let urls: Vec<String> = handle.requests().into_iter().map(|r| r.url).collect();
    assert_eq!(
        urls,
        vec![
            "https://127.0.0.1:4443/v1/identity/service-token".to_string(),
            "https://127.0.0.1:4443/v1/v1/notifications".to_string(),
        ]
    );
}

#[tokio::test]
async fn without_a_central_endpoint_both_services_are_where_the_settings_say() {
    let fakes = Fakes::start(fake_sqs(200));
    let secrets = MemorySecrets::new();
    secrets.set(SECRET, &key_secret());
    let http = Shared::new(vec![token("svc-1", 300), reply(201, "{}")]);
    let handle = http.clone();
    let notifier = start_with(true, &secrets, &fakes, || Ok(http))
        .await
        .unwrap();
    notifier
        .handle_event(&event("mopm-beta-group-dlq-depth", "ALARM", FIRST.0))
        .await
        .unwrap();
    let urls: Vec<String> = handle.requests().into_iter().map(|r| r.url).collect();
    assert_eq!(
        urls,
        vec![
            "https://login.example.com/v1/identity/service-token".to_string(),
            "https://notify.example.com/v1/notifications".to_string(),
        ]
    );
}
