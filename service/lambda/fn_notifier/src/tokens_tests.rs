//! Service tokens: the request, the reply, reuse until 60 seconds before expiry, and the failure rules of
//! `crate::call` on the service-token route.

use std::time::Duration;

use mopm_ports::http::{HttpFailure, Method};
use mopm_testing::scripted_http::ScriptedHttp;
use serde_json::json;

use crate::call::{no_answer as call_no_answer, refused, Failure, REQUEST_TIMEOUT};
use crate::test_support::{
    app_key, at, body_json, header, no_answer, reply, service_tokens, token, NOW_MS, TOKEN_URL,
};
use crate::tokens::{ServiceTokens, APP_CREDENTIAL_HEADER, REFRESH_MARGIN_S};

#[tokio::test]
async fn a_token_is_asked_for_with_the_app_credential_the_caller_and_the_audience() {
    let http = ScriptedHttp::new(vec![token("svc-1", 300)]);
    let tokens = service_tokens();
    assert_eq!(
        tokens.token(&http, at(NOW_MS)).await,
        Ok("svc-1".to_string())
    );
    let sent = http.requests();
    assert_eq!(sent.len(), 1);
    let req = &sent[0];
    assert_eq!(req.method, Method::Post);
    assert_eq!(req.url, TOKEN_URL);
    assert_eq!(req.timeout, Duration::from_secs(10));
    assert_eq!(REQUEST_TIMEOUT, Duration::from_secs(10));
    assert_eq!(header(req, "content-type"), Some("application/json"));
    // The credential is the app's, issued now: its header and claims are those of a fresh one (the signature differs
    // each time; the credential's own tests verify it).
    let sent_credential = header(req, APP_CREDENTIAL_HEADER).unwrap();
    let fresh = app_key().credential("app_mopm-beta", at(NOW_MS)).unwrap();
    assert_eq!(
        sent_credential.rsplit_once('.').unwrap().0,
        fresh.rsplit_once('.').unwrap().0
    );
    assert_eq!(
        body_json(req),
        json!({"callerDeploymentId": "app_mopm-beta", "audience": "app_notifications"})
    );
}

#[tokio::test]
async fn a_token_is_reused_until_60_seconds_before_it_expires() {
    let http = ScriptedHttp::new(vec![token("svc-1", 300), token("svc-2", 300)]);
    let tokens = service_tokens();
    let after = |s: i64| at(NOW_MS + s * 1000);
    assert_eq!(tokens.token(&http, after(0)).await.unwrap(), "svc-1");
    // 239 s on, 239 + 60 < 300: the same token, no request.
    assert_eq!(tokens.token(&http, after(239)).await.unwrap(), "svc-1");
    assert_eq!(http.requests().len(), 1);
    // 240 s on, 240 + 60 is not below 300: a new one.
    assert_eq!(REFRESH_MARGIN_S, 60);
    assert_eq!(tokens.token(&http, after(240)).await.unwrap(), "svc-2");
    assert_eq!(http.requests().len(), 2);
}

#[tokio::test]
async fn a_clock_that_went_back_before_the_fetch_gets_a_new_token() {
    let http = ScriptedHttp::new(vec![token("svc-1", 300), token("svc-2", 300)]);
    let tokens = service_tokens();
    assert_eq!(tokens.token(&http, at(NOW_MS)).await.unwrap(), "svc-1");
    assert_eq!(
        tokens.token(&http, at(NOW_MS - 1000)).await.unwrap(),
        "svc-2"
    );
}

#[tokio::test]
async fn a_dropped_token_is_asked_for_again() {
    let http = ScriptedHttp::new(vec![token("svc-1", 300), token("svc-2", 300)]);
    let tokens = service_tokens();
    assert_eq!(tokens.token(&http, at(NOW_MS)).await.unwrap(), "svc-1");
    tokens.drop_token();
    assert_eq!(tokens.token(&http, at(NOW_MS)).await.unwrap(), "svc-2");
}

#[tokio::test]
async fn a_5xx_or_no_answer_from_the_token_route_fails_the_message_and_holds_no_token() {
    for (answer, why) in [
        (reply(503, "{}"), "the login service's service-token route answered 503"),
        (
            no_answer(HttpFailure::Connect),
            "the login service's service-token route: HTTP request got no answer: no connection: login.example.com:443",
        ),
        (
            no_answer(HttpFailure::Timeout),
            "the login service's service-token route: HTTP request got no answer: timed out: login.example.com:443",
        ),
        (reply(302, ""), "the login service's service-token route answered 302"),
    ] {
        let http = ScriptedHttp::new(vec![answer, token("svc-2", 300)]);
        let tokens = service_tokens();
        assert_eq!(
            tokens.token(&http, at(NOW_MS)).await,
            Err(Failure::Retry(why.to_string()))
        );
        assert_eq!(tokens.token(&http, at(NOW_MS)).await.unwrap(), "svc-2");
    }
}

#[tokio::test]
async fn a_4xx_from_the_token_route_goes_to_the_dead_letter_queue() {
    for status in [400, 401, 404, 409, 422] {
        let http = ScriptedHttp::new(vec![reply(status, r#"{"error":"no"}"#)]);
        assert_eq!(
            service_tokens().token(&http, at(NOW_MS)).await,
            Err(Failure::DeadLetter(format!(
                "the login service's service-token route answered {status}"
            )))
        );
    }
}

#[tokio::test]
async fn a_reply_without_a_usable_token_or_lifetime_is_retried() {
    for body in [
        "not json".to_string(),
        json!({"expiresInSeconds": 300}).to_string(),
        json!({"token": "", "expiresInSeconds": 300}).to_string(),
        json!({"token": "has space", "expiresInSeconds": 300}).to_string(),
        json!({"token": "svc-1", "expiresInSeconds": 0}).to_string(),
        json!({"token": "svc-1", "expiresInSeconds": 301}).to_string(),
        json!({"token": "svc-1", "expiresInSeconds": "300"}).to_string(),
    ] {
        let http = ScriptedHttp::new(vec![reply(200, &body)]);
        assert_eq!(
            service_tokens().token(&http, at(NOW_MS)).await,
            Err(Failure::Retry(
                "the login service's service-token route answered 200 without a token and a lifetime of 1 to 300 seconds"
                    .to_string()
            )),
            "{body}"
        );
    }
    // The edges are taken.
    for life in [1, 300] {
        let http = ScriptedHttp::new(vec![token("svc-1", life)]);
        assert!(service_tokens().token(&http, at(NOW_MS)).await.is_ok());
    }
}

#[test]
fn the_issuer_url_may_end_in_a_slash() {
    let tokens = ServiceTokens::new(app_key(), "https://login.example.com/", "a", "b");
    let http = ScriptedHttp::new(vec![token("svc-1", 300)]);
    let rt = tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap();
    rt.block_on(tokens.token(&http, at(NOW_MS))).unwrap();
    assert_eq!(http.requests()[0].url, TOKEN_URL);
}

#[test]
fn a_status_outside_4xx_is_retried_and_a_4xx_is_not() {
    assert_eq!(
        refused("x", 499),
        Failure::DeadLetter("x answered 499".to_string())
    );
    assert_eq!(
        refused("x", 400),
        Failure::DeadLetter("x answered 400".to_string())
    );
    assert_eq!(
        refused("x", 500),
        Failure::Retry("x answered 500".to_string())
    );
    assert_eq!(
        refused("x", 399),
        Failure::Retry("x answered 399".to_string())
    );
    assert_eq!(
        call_no_answer("x", mopm_ports::error::PortError::fault("boom")),
        Failure::Retry("x: infrastructure fault: boom".to_string())
    );
}
