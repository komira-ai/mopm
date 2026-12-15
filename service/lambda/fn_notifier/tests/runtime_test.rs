//! The process entry (`fn_notifier::runtime::main`, with no arguments, as Lambda starts it) end to end on a stage without `central`: it reads its name from the
//! environment, builds the AWS clients from the SDK's own configuration, reads the stage's settings, polls a fake Lambda
//! runtime API for two SNS events (an `ALARM` and an `OK` of an alarm), answers each with success, and exits with a
//! failure when the runtime API stops. The one call it makes is the read of the `stage_settings` item: no secret, no
//! queue, no episode row and no HTTPS. Fake DynamoDB (with the role's grants) and the fake runtime API are on loopback,
//! ports from the system. The only test of this file: it sets the process's environment.

use std::process::ExitCode;
use std::sync::mpsc;

use mopm_testing::fake_dynamo::{FakeConfig, FakeDynamo, Grants};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const STAGE_SETTINGS_ITEM: &str = include_str!("../../web/tests/fixtures/stage_settings_item.json");
const ROLE_GRANTS: &str = include_str!("fixtures/role_grants.json");

fn sns_event(state: &str) -> String {
    let message = json!({
        "AlarmName": "mopm-t-group-dlq-depth",
        "NewStateValue": state,
        "StateChangeTime": "2026-12-05T10:15:30.123+0000"
    })
    .to_string();
    json!({"Records": [{"EventSource": "aws:sns", "EventVersion": "1.0", "Sns": {"Type": "Notification", "MessageId": "m-1", "Message": message}}]})
        .to_string()
}

/// Reads one HTTP/1.1 request: the request line, and the body by its content length.
async fn read_request(stream: &mut TcpStream) -> (String, Vec<u8>) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    let head_end = loop {
        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break i + 4;
        }
        let n = stream.read(&mut chunk).await.unwrap();
        assert!(n > 0, "the runtime closed the connection inside a request");
        buf.extend_from_slice(&chunk[..n]);
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
    let len: usize = head
        .lines()
        .find_map(|l| {
            l.to_ascii_lowercase()
                .strip_prefix("content-length:")
                .map(|v| v.trim().parse().unwrap())
        })
        .unwrap_or(0);
    while buf.len() < head_end + len {
        let n = stream.read(&mut chunk).await.unwrap();
        assert!(n > 0, "the runtime closed the connection inside a body");
        buf.extend_from_slice(&chunk[..n]);
    }
    (
        head.lines().next().unwrap().to_string(),
        buf[head_end..head_end + len].to_vec(),
    )
}

async fn reply(stream: &mut TcpStream, status: &str, headers: &[(&str, String)], body: &str) {
    let mut out = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in headers {
        out.push_str(&format!("{k}: {v}\r\n"));
    }
    out.push_str("\r\n");
    out.push_str(body);
    stream.write_all(out.as_bytes()).await.unwrap();
    stream.shutdown().await.unwrap();
}

/// The fake runtime API: the two events one poll each; when the second answer is posted it stops listening, so the
/// function's next poll fails. `posted` gets each (request line, body) the function posts.
async fn runtime_api(listener: TcpListener, posted: mpsc::Sender<(String, Vec<u8>)>) {
    let events = [("inv-1", sns_event("ALARM")), ("inv-2", sns_event("OK"))];
    let mut polls = 0;
    let mut answered = 0;
    loop {
        let (mut stream, _) = listener.accept().await.unwrap();
        let (line, body) = read_request(&mut stream).await;
        if line.starts_with("GET /2018-06-01/runtime/invocation/next ") {
            let (id, payload) = &events[polls];
            polls += 1;
            let headers = [
                ("Content-Type", "application/json".to_string()),
                ("Lambda-Runtime-Aws-Request-Id", id.to_string()),
                ("Lambda-Runtime-Deadline-Ms", "4102444800000".to_string()),
                (
                    "Lambda-Runtime-Invoked-Function-Arn",
                    "arn:aws:lambda:us-east-1:fake:function:mopm-t-notifier".to_string(),
                ),
            ];
            reply(&mut stream, "200 OK", &headers, payload).await;
        } else {
            posted.send((line, body)).unwrap();
            reply(&mut stream, "202 Accepted", &[], "").await;
            answered += 1;
            if answered == events.len() {
                return;
            }
        }
    }
}

struct Fakes {
    dynamo: FakeDynamo,
    runtime_addr: std::net::SocketAddr,
    posted: mpsc::Receiver<(String, Vec<u8>)>,
}

/// Starts the fakes on a runtime of their own thread (the entry under test makes its own runtime).
fn start_fakes() -> Fakes {
    let (ready_tx, ready_rx) = mpsc::channel();
    std::thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let dynamo = FakeDynamo::start(
                FakeConfig::registry("t")
                    .with_grants("mopm-t-", Grants::parse(ROLE_GRANTS).unwrap()),
            );
            dynamo.seed(
                "mopm-t-config",
                serde_json::from_str(STAGE_SETTINGS_ITEM).unwrap(),
            );
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let runtime_addr = listener.local_addr().unwrap();
            let (posted_tx, posted) = mpsc::channel();
            ready_tx
                .send(Fakes {
                    dynamo,
                    runtime_addr,
                    posted,
                })
                .unwrap();
            runtime_api(listener, posted_tx).await;
            // The fakes outlive the entry: the test reads them after it returns.
            std::future::pending::<()>().await;
        });
    });
    ready_rx.recv().unwrap()
}

#[test]
fn a_stage_without_central_takes_each_alarm_message_and_reads_nothing_but_its_settings() {
    let fakes = start_fakes();
    let scratch = std::env::temp_dir().join(format!("fn_notifier_runtime_{}", std::process::id()));
    let vars = [
        ("AWS_LAMBDA_FUNCTION_NAME", "mopm-t-notifier".to_string()),
        ("AWS_LAMBDA_FUNCTION_VERSION", "$LATEST".to_string()),
        ("AWS_LAMBDA_FUNCTION_MEMORY_SIZE", "128".to_string()),
        (
            "AWS_LAMBDA_LOG_GROUP_NAME",
            "/aws/lambda/mopm-t-notifier".to_string(),
        ),
        ("AWS_LAMBDA_LOG_STREAM_NAME", "stream".to_string()),
        ("AWS_LAMBDA_RUNTIME_API", fakes.runtime_addr.to_string()),
        ("AWS_REGION", "us-east-1".to_string()),
        ("AWS_ACCESS_KEY_ID", "AKIDFAKE".to_string()),
        ("AWS_SECRET_ACCESS_KEY", "fakesecret".to_string()),
        ("AWS_ENDPOINT_URL_DYNAMODB", fakes.dynamo.endpoint()),
        (
            "AWS_CONFIG_FILE",
            scratch.join("config").display().to_string(),
        ),
        (
            "AWS_SHARED_CREDENTIALS_FILE",
            scratch.join("credentials").display().to_string(),
        ),
        ("AWS_EC2_METADATA_DISABLED", "true".to_string()),
    ];
    for (k, v) in &vars {
        std::env::set_var(k, v);
    }

    let exit = fn_notifier::runtime::main(Vec::new());

    assert!(
        exit == ExitCode::FAILURE,
        "the entry exits non-zero when the runtime API ends"
    );
    let posted: Vec<(String, Vec<u8>)> = fakes.posted.try_iter().collect();
    let lines: Vec<&str> = posted.iter().map(|(l, _)| l.as_str()).collect();
    assert_eq!(
        lines,
        vec![
            "POST /2018-06-01/runtime/invocation/inv-1/response HTTP/1.1",
            "POST /2018-06-01/runtime/invocation/inv-2/response HTTP/1.1",
        ]
    );
    for (_, body) in &posted {
        assert_eq!(String::from_utf8(body.clone()).unwrap(), "null");
    }
    // One call: the settings item, under the role's grants. No episode row was written.
    let requests = fakes.dynamo.requests();
    assert_eq!(fakes.dynamo.operations(), vec!["GetItem"]);
    assert_eq!(
        requests[0].body["Key"],
        json!({"key": {"S": "stage_settings"}})
    );
    assert!(requests[0].signed);
    let rows: Vec<Value> = fakes.dynamo.dump("mopm-t-config");
    assert_eq!(rows.len(), 1);
}
