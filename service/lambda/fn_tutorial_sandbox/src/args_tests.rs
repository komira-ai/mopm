use super::*;

fn parse(list: &[&str]) -> Result<Options, ArgsError> {
    Options::parse(list.iter().map(|a| a.to_string()))
}

#[test]
fn no_arguments_set_nothing_and_leave_e2b_its_own_api() {
    let options = parse(&[]).expect("no arguments parse");
    assert_eq!(
        options,
        Options {
            aws_endpoint_url: None,
            e2b_api_url: None
        }
    );
    assert_eq!(options.e2b_api(mopm_e2b::E2B_API), "https://api.e2b.app");
}

#[test]
fn an_https_origin_points_the_e2b_call_at_it() {
    for origin in [
        "https://127.0.0.1:4443",
        "https://127.0.0.1",
        "https://[::1]:4443",
        "https://e2b.test",
    ] {
        let options = parse(&["--e2b-api-url", origin]).expect(origin);
        assert_eq!(
            options,
            Options {
                aws_endpoint_url: None,
                e2b_api_url: Some(origin.to_string())
            },
            "{origin}"
        );
        assert_eq!(options.e2b_api(mopm_e2b::E2B_API), origin);
    }
}

#[test]
fn both_flags_together_set_both_in_either_order() {
    let want = Options {
        aws_endpoint_url: Some("http://127.0.0.1:4566".to_string()),
        e2b_api_url: Some("https://127.0.0.1:4443".to_string()),
    };
    assert_eq!(
        parse(&[
            "--aws-endpoint-url",
            "http://127.0.0.1:4566",
            "--e2b-api-url",
            "https://127.0.0.1:4443"
        ]),
        Ok(want.clone())
    );
    assert_eq!(
        parse(&[
            "--e2b-api-url",
            "https://127.0.0.1:4443",
            "--aws-endpoint-url",
            "http://127.0.0.1:4566"
        ]),
        Ok(want)
    );
}

#[test]
fn an_e2b_value_that_is_not_an_https_origin_is_refused_by_name() {
    for value in [
        "http://127.0.0.1:4443",
        "127.0.0.1:4443",
        "https://",
        "https://127.0.0.1:4443/",
        "https://127.0.0.1:4443/v2",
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
            parse(&["--e2b-api-url", value]),
            Err(ArgsError::NotAnOrigin(value.to_string())),
            "{value:?}"
        );
    }
}

#[test]
fn the_aws_endpoint_is_taken_as_given() {
    assert_eq!(
        parse(&["--aws-endpoint-url", "http://127.0.0.1:4566"]),
        Ok(Options {
            aws_endpoint_url: Some("http://127.0.0.1:4566".to_string()),
            e2b_api_url: None
        })
    );
}

#[test]
fn any_other_argument_a_flag_without_its_value_and_a_flag_twice_are_refused() {
    assert_eq!(
        parse(&["--verbose"]),
        Err(ArgsError::Unknown("--verbose".to_string()))
    );
    assert_eq!(
        parse(&["http://127.0.0.1:1"]),
        Err(ArgsError::Unknown("http://127.0.0.1:1".to_string()))
    );
    assert_eq!(
        parse(&["--e2b-api-url=https://127.0.0.1:1"]),
        Err(ArgsError::Unknown(
            "--e2b-api-url=https://127.0.0.1:1".to_string()
        ))
    );
    assert_eq!(
        parse(&["--aws-endpoint-url", "http://127.0.0.1:1", "--extra"]),
        Err(ArgsError::Unknown("--extra".to_string()))
    );
    assert_eq!(
        parse(&["--e2b-api-url", "https://127.0.0.1:1", "extra"]),
        Err(ArgsError::Unknown("extra".to_string()))
    );
    assert_eq!(
        parse(&["--aws-endpoint-url"]),
        Err(ArgsError::MissingValue("--aws-endpoint-url"))
    );
    assert_eq!(
        parse(&["--e2b-api-url"]),
        Err(ArgsError::MissingValue("--e2b-api-url"))
    );
    assert_eq!(
        parse(&["--aws-endpoint-url", "a", "--aws-endpoint-url", "b"]),
        Err(ArgsError::Repeated("--aws-endpoint-url"))
    );
    assert_eq!(
        parse(&[
            "--e2b-api-url",
            "https://127.0.0.1:1",
            "--e2b-api-url",
            "https://127.0.0.1:2"
        ]),
        Err(ArgsError::Repeated("--e2b-api-url"))
    );
}

#[test]
fn each_refusal_says_what_is_wrong() {
    assert_eq!(
        ArgsError::Unknown("-x".to_string()).to_string(),
        r#"unknown argument "-x"; the flags are --aws-endpoint-url <url> and --e2b-api-url <https origin>"#
    );
    assert_eq!(
        ArgsError::MissingValue("--e2b-api-url").to_string(),
        "--e2b-api-url needs a value"
    );
    assert_eq!(
        ArgsError::Repeated("--aws-endpoint-url").to_string(),
        "--aws-endpoint-url is given twice"
    );
    assert_eq!(
        ArgsError::NotAnOrigin("http://x".to_string()).to_string(),
        r#"--e2b-api-url "http://x" is not an https origin (https://, a host and an optional port, nothing after them)"#
    );
}
