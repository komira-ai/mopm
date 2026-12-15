use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;

use mopm_web::settings::{CentralSettings, CentralSignIn};

use super::*;

fn parse(list: &[&str]) -> Result<Args, ArgsError> {
    Args::parse(list.iter().map(OsString::from))
}

fn endpoint(origin: &str) -> CentralEndpoint {
    CentralEndpoint::parse(origin.to_string()).expect(origin)
}

#[test]
fn no_argument_leaves_the_stages_settings_as_they_are() {
    assert_eq!(
        parse(&[]),
        Ok(Args {
            central_endpoint: None
        })
    );
}

#[test]
fn an_https_origin_is_taken_as_given() {
    for origin in [
        "https://127.0.0.1:4443",
        "https://127.0.0.1",
        "https://[::1]:4443",
        "https://central.test",
    ] {
        let args = parse(&["--central-endpoint", origin]).expect(origin);
        assert_eq!(
            args.central_endpoint.as_ref().map(CentralEndpoint::origin),
            Some(origin)
        );
    }
}

#[test]
fn a_value_that_is_not_an_https_origin_is_refused_by_name() {
    for value in [
        "http://127.0.0.1:4443",
        "127.0.0.1:4443",
        "https://",
        "https://127.0.0.1:4443/",
        "https://127.0.0.1:4443/v1",
        "https://127.0.0.1:4443?x=1",
        "https://127.0.0.1:4443#x",
        "https://user@127.0.0.1:4443",
        "https://127.0.0.1\\x",
        "https://127.0.0.1 4443",
        "https://127.0.0.1\n",
        "HTTPS://127.0.0.1",
        "",
    ] {
        assert_eq!(
            parse(&["--central-endpoint", value]),
            Err(ArgsError::NotAnOrigin(value.to_string())),
            "{value:?}"
        );
    }
}

#[test]
fn any_other_argument_a_flag_without_its_value_and_a_flag_twice_are_refused() {
    assert_eq!(
        parse(&["--verbose"]),
        Err(ArgsError::Unknown("--verbose".to_string()))
    );
    assert_eq!(
        parse(&["--central-endpoint=https://127.0.0.1:1"]),
        Err(ArgsError::Unknown(
            "--central-endpoint=https://127.0.0.1:1".to_string()
        ))
    );
    assert_eq!(
        parse(&["--central-endpoint", "https://127.0.0.1:1", "extra"]),
        Err(ArgsError::Unknown("extra".to_string()))
    );
    assert_eq!(parse(&["--central-endpoint"]), Err(ArgsError::MissingValue));
    assert_eq!(
        parse(&[
            "--central-endpoint",
            "https://127.0.0.1:1",
            "--central-endpoint",
            "https://127.0.0.1:2"
        ]),
        Err(ArgsError::Repeated)
    );
}

#[test]
fn an_argument_that_is_not_utf8_is_refused() {
    let bad = OsString::from_vec(vec![0xff, 0xfe]);
    assert_eq!(Args::parse([bad.clone()]), Err(ArgsError::NotUtf8));
    assert_eq!(
        Args::parse([OsString::from("--central-endpoint"), bad]),
        Err(ArgsError::NotUtf8)
    );
}

#[test]
fn each_refusal_says_what_is_wrong() {
    assert_eq!(ArgsError::NotUtf8.to_string(), "an argument is not UTF-8");
    assert_eq!(
        ArgsError::Unknown("-x".to_string()).to_string(),
        r#"unknown argument "-x""#
    );
    assert_eq!(
        ArgsError::MissingValue.to_string(),
        "--central-endpoint needs a value"
    );
    assert_eq!(
        ArgsError::Repeated.to_string(),
        "--central-endpoint is given more than once"
    );
    assert_eq!(
        ArgsError::NotAnOrigin("http://x".to_string()).to_string(),
        r#"--central-endpoint "http://x" is not an https origin (https://, a host and an optional port, nothing after them)"#
    );
}

#[test]
fn rebasing_replaces_the_scheme_and_host_and_keeps_the_path() {
    let e = endpoint("https://127.0.0.1:4443");
    assert_eq!(
        e.rebase("https://login.example.com"),
        "https://127.0.0.1:4443"
    );
    assert_eq!(
        e.rebase("https://notify.example.com/v1"),
        "https://127.0.0.1:4443/v1"
    );
    assert_eq!(
        e.rebase("https://notify.example.com/a/b/"),
        "https://127.0.0.1:4443/a/b/"
    );
    // A URL without a scheme (the settings never hold one) is read as an authority and a path.
    assert_eq!(
        e.rebase("notify.example.com/v1"),
        "https://127.0.0.1:4443/v1"
    );
}

#[test]
fn applying_moves_both_service_urls_and_nothing_else() {
    let central = CentralSettings {
        issuer_url: "https://login.example.com".to_string(),
        notifications_url: "https://notify.example.com/v1".to_string(),
        app_id: "app_mopm-beta".to_string(),
        organization_id: "org_0123".to_string(),
        notifications_app_id: "app_notifications".to_string(),
        sign_in: CentralSignIn::On,
    };
    assert_eq!(
        endpoint("https://127.0.0.1:4443").apply(central.clone()),
        CentralSettings {
            issuer_url: "https://127.0.0.1:4443".to_string(),
            notifications_url: "https://127.0.0.1:4443/v1".to_string(),
            ..central
        }
    );
}
