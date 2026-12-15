//! `serve` refuses a command line it does not take before it reads its name or calls anything: these tests set no
//! environment, so reading the function's name would end them with another error.

use std::ffi::OsString;

use super::*;

#[tokio::test]
async fn a_refused_command_line_ends_serve_before_anything_is_read() {
    let error = serve(vec![OsString::from("--verbose")]).await;
    assert!(
        matches!(&error, RunError::Args(ArgsError::Unknown(arg)) if arg == "--verbose"),
        "{error:?}"
    );
    assert_eq!(
        error.to_string(),
        r#"the command line: unknown argument "--verbose""#
    );
}

#[tokio::test]
async fn a_central_endpoint_that_is_not_an_https_origin_ends_serve_by_name() {
    let error = serve(vec![
        OsString::from("--central-endpoint"),
        OsString::from("http://127.0.0.1:1"),
    ])
    .await;
    assert_eq!(
        error.to_string(),
        r#"the command line: --central-endpoint "http://127.0.0.1:1" is not an https origin (https://, a host and an optional port, nothing after them)"#
    );
}
