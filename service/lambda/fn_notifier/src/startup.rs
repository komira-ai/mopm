//! The cold start: the function's name gives the stage, the stage's `config` table gives its settings. A stage
//! without `central` is not hooked in ([`Notifier::NotHookedIn`]): nothing more is read, no secret, no queue and no
//! HTTPS client. A stage with `central` reads its key (`mopm/<stage>/app-credential-key`), finds its dead-letter queue
//! and builds its HTTPS client; any of those that fails stops the cold start by name, as a deploy mistake. With
//! `--central-endpoint` ([`crate::args`], the end-to-end test only) the login service and the notification service are
//! reached at that origin, with the settings' paths.

use mopm_ports::env::Clock;
use mopm_ports::error::{PortError, PortResult};
use mopm_ports::http::HttpClient;
use mopm_ports::secrets::SecretReader;
use mopm_web::settings::{ConfigTable, FunctionName, SetupError, StageSettings};
use thiserror::Error;

use crate::args::CentralEndpoint;
use crate::credential::{AppKey, KeyError, KEY_SECRET};
use crate::dead_letters::{DeadLetters, QUEUE};
use crate::episodes::Episodes;
use crate::handler::{Live, Notifier};
use crate::publish::Publisher;
use crate::recipients::Recipients;
use crate::tokens::ServiceTokens;

/// Why the notifier cannot start.
#[derive(Debug, Error)]
pub enum StartupError {
    #[error(transparent)]
    Setup(#[from] SetupError),
    #[error("the secret {secret}: {source}")]
    Key {
        secret: String,
        #[source]
        source: KeyError,
    },
    #[error("the dead-letter queue: {0}")]
    DeadLetters(#[source] PortError),
    #[error("the HTTPS client: {0}")]
    HttpClient(#[source] PortError),
}

/// The AWS clients a hooked-in notifier uses.
pub struct AwsClients {
    pub dynamo: aws_sdk_dynamodb::Client,
    pub sqs: aws_sdk_sqs::Client,
}

/// The notifier of the stage `name` names: its settings from `config`; on a stage with `central`, its key from
/// `secrets`, its rows and queue through `aws`, an HTTPS client from `http` (called only then) and time from `clock`;
/// both central services at `endpoint` when it is given.
pub async fn cold_start<H: HttpClient, C: Clock>(
    name: &FunctionName,
    config: &impl ConfigTable,
    secrets: &impl SecretReader,
    aws: AwsClients,
    http: impl FnOnce() -> PortResult<H>,
    clock: C,
    endpoint: Option<&CentralEndpoint>,
) -> Result<Notifier<H, C>, StartupError> {
    let settings = StageSettings::load(config).await?;
    let Some(central) = settings.central else {
        return Ok(Notifier::NotHookedIn);
    };
    let central = match endpoint {
        Some(endpoint) => endpoint.apply(central),
        None => central,
    };
    let secret = name.stage.secret_id(KEY_SECRET);
    let text = secrets
        .read(&secret)
        .await
        .map_err(|source| SetupError::Port {
            what: format!("the secret {secret}"),
            source,
        })?
        .ok_or_else(|| SetupError::SecretMissing(secret.clone()))?;
    if text.trim().is_empty() {
        return Err(SetupError::SecretEmpty(secret).into());
    }
    let key = AppKey::from_secret(&text).map_err(|source| StartupError::Key { secret, source })?;
    let dead_letters = DeadLetters::locate(aws.sqs, &name.stage.table(QUEUE))
        .await
        .map_err(StartupError::DeadLetters)?;
    let http = http().map_err(StartupError::HttpClient)?;
    let tokens = ServiceTokens::new(
        key,
        &central.issuer_url,
        &central.app_id,
        &central.notifications_app_id,
    );
    Ok(Notifier::Live(Box::new(Live::new(
        name.stage.as_str(),
        Episodes::new(aws.dynamo.clone(), name.stage.table("config")),
        Recipients::new(
            aws.dynamo,
            name.stage.table("namespace_members"),
            name.stage.table("users"),
        ),
        dead_letters,
        Publisher::new(http, clock, tokens, &central.notifications_url),
    ))))
}
