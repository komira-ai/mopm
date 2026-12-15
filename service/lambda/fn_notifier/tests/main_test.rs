//! The executable only forwards to the library: run as a process with a malformed function name, it exits with a failure
//! and says why on standard output (the log's destination); run with a command line it does not take, it exits the same
//! way, naming the argument, before it calls anything.

use std::process::Command;

use mopm_testing::fake_http::{Answer, FakeHttp, Reply};

#[test]
fn the_executable_exits_with_a_failure_and_logs_a_malformed_function_name() {
    let out = Command::new(env!("CARGO_BIN_EXE_fn_notifier"))
        .env("AWS_LAMBDA_FUNCTION_NAME", "notifier")
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    let log = String::from_utf8(out.stdout).unwrap();
    assert!(log.contains(r#""error":"cold start: AWS_LAMBDA_FUNCTION_NAME is \"notifier\", not mopm-<stage>-<function>""#), "{log}");
}

#[tokio::test]
async fn the_executable_refuses_a_command_line_it_does_not_take_before_it_calls_anything() {
    // The runtime API and every AWS service are this server, which answers 404: the process must stop before it reads
    // these variables, so no request should reach it.
    let server = FakeHttp::with_handler(|_| Answer::Reply(Reply::new(404)));
    let runtime_api = server.endpoint().trim_start_matches("http://").to_string();
    for (args, refusal) in [
        (
            vec!["--central-endpoint", "http://127.0.0.1:1"],
            r#"the command line: --central-endpoint \"http://127.0.0.1:1\" is not an https origin (https://, a host and an optional port, nothing after them)"#,
        ),
        (
            vec!["--central-endpoint"],
            "the command line: --central-endpoint needs a value",
        ),
        (
            vec!["--verbose"],
            r#"the command line: unknown argument \"--verbose\""#,
        ),
    ] {
        let mut child = Command::new(env!("CARGO_BIN_EXE_fn_notifier"));
        child
            .args(&args)
            .env("AWS_LAMBDA_FUNCTION_NAME", "mopm-c-notifier")
            .env("AWS_LAMBDA_RUNTIME_API", &runtime_api)
            .env("AWS_ENDPOINT_URL", server.endpoint())
            .env("AWS_REGION", "us-east-1")
            .env("AWS_ACCESS_KEY_ID", "AKIDFAKE")
            .env("AWS_SECRET_ACCESS_KEY", "fakesecret")
            .env("AWS_EC2_METADATA_DISABLED", "true");
        let out = tokio::task::spawn_blocking(move || child.output())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(out.status.code(), Some(1), "{args:?}");
        let log = String::from_utf8(out.stdout).unwrap();
        assert!(
            log.contains(&format!(r#""error":"{refusal}""#)),
            "{args:?}: {log}"
        );
    }
    assert!(server.requests().is_empty(), "{:?}", server.requests());
}
