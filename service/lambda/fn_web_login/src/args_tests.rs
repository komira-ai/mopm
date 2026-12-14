use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;

use super::*;

fn parse(list: &[&str]) -> Result<Args, ArgsError> {
    Args::parse(list.iter().map(OsString::from))
}

#[test]
fn no_argument_is_github_itself() {
    assert_eq!(
        parse(&[]),
        Ok(Args {
            github: GitHubEndpoints::production()
        })
    );
}

#[test]
fn an_https_origin_points_both_github_hosts_at_it() {
    for origin in [
        "https://127.0.0.1:4443",
        "https://127.0.0.1",
        "https://[::1]:4443",
        "https://github.test",
    ] {
        assert_eq!(
            parse(&["--github-origin", origin]),
            Ok(Args {
                github: GitHubEndpoints::new(origin, origin)
            }),
            "{origin}"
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
        "https://127.0.0.1:4443/api",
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
            parse(&["--github-origin", value]),
            Err(ArgsError::NotAnOrigin(value.to_string())),
            "{value:?}"
        );
    }
}

#[test]
fn anything_else_on_the_command_line_is_refused() {
    assert_eq!(parse(&["--github-origin"]), Err(ArgsError::MissingValue));
    assert_eq!(
        parse(&[
            "--github-origin",
            "https://127.0.0.1:1",
            "--github-origin",
            "https://127.0.0.1:2"
        ]),
        Err(ArgsError::Repeated)
    );
    assert_eq!(
        parse(&["--github-origin=https://127.0.0.1:1"]),
        Err(ArgsError::Unknown(
            "--github-origin=https://127.0.0.1:1".to_string()
        ))
    );
    assert_eq!(
        parse(&["--github-origin", "https://127.0.0.1:1", "extra"]),
        Err(ArgsError::Unknown("extra".to_string()))
    );
    assert_eq!(
        parse(&["serve"]),
        Err(ArgsError::Unknown("serve".to_string()))
    );
    let not_utf8 = OsString::from_vec(vec![0x2d, 0xff]);
    assert_eq!(Args::parse([not_utf8.clone()]), Err(ArgsError::NotUtf8));
    assert_eq!(
        Args::parse([OsString::from("--github-origin"), not_utf8]),
        Err(ArgsError::NotUtf8)
    );
}

#[test]
fn each_refusal_says_what_is_wrong() {
    assert_eq!(ArgsError::NotUtf8.to_string(), "an argument is not UTF-8");
    assert_eq!(
        ArgsError::Unknown("serve".to_string()).to_string(),
        "unknown argument \"serve\""
    );
    assert_eq!(
        ArgsError::MissingValue.to_string(),
        "--github-origin needs a value"
    );
    assert_eq!(
        ArgsError::Repeated.to_string(),
        "--github-origin is given more than once"
    );
    assert_eq!(
        ArgsError::NotAnOrigin("http://x".to_string()).to_string(),
        "--github-origin \"http://x\" is not an https origin (https://, a host and an optional port, nothing after them)"
    );
}
