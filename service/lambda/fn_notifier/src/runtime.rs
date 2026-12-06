//! The function as a process: reads its name, builds the AWS clients, runs the cold start and serves SNS's events
//! through `lambda_runtime`.
//!
//! The one environment variable this reads is Lambda's own `AWS_LAMBDA_FUNCTION_NAME` (the stage comes from it). The
//! SDK's configuration (`aws_config::load_defaults`) honours the provider-standard variables: `AWS_REGION`, the
//! `AWS_*` credentials, and `AWS_ENDPOINT_URL` or a service's `AWS_ENDPOINT_URL_<SERVICE>`; `lambda_runtime` reads
//! `AWS_LAMBDA_RUNTIME_API`; the HTTPS client trusts the system's roots (or `SSL_CERT_FILE`). An event that fails is
//! answered with an error, so Lambda delivers it again; a cold start that fails is logged, by name, and the process
//! exits with a failure.

use std::process::ExitCode;
use std::sync::Arc;

use aws_config::BehaviorVersion;
use lambda_runtime::{run, service_fn, LambdaEvent};
use mopm_aws::dynamo::DynamoConfigTable;
use mopm_aws::http::HyperHttpClient;
use mopm_aws::services::SecretsManagerReader;
use mopm_web::settings::function_name_from_env;
use serde_json::Value;
use thiserror::Error;

use crate::clock::SystemClock;
use crate::startup::{cold_start, AwsClients, StartupError};

/// The largest reply body the notifier reads from either service.
pub const MAX_RESPONSE_BYTES: usize = 64 * 1024;

/// Why the process ends.
#[derive(Debug, Error)]
pub enum RunError {
    #[error("cold start: {0}")]
    Startup(#[from] StartupError),
    /// `lambda_runtime` returned: Lambda's loop does not end, so this is the runtime API being unreachable or answering
    /// something the runtime cannot use. The value is what `run` returned, as text.
    #[error("the Lambda runtime stopped: {0}")]
    Runtime(String),
}

/// The cold start, then the runtime's loop: what `run` returned, or the start that failed.
async fn start() -> Result<Result<(), lambda_runtime::Error>, StartupError> {
    let name = function_name_from_env()?;
    let sdk = aws_config::load_defaults(BehaviorVersion::latest()).await;
    let dynamo = aws_sdk_dynamodb::Client::new(&sdk);
    let secrets = SecretsManagerReader::new(aws_sdk_secretsmanager::Client::new(&sdk));
    let config = DynamoConfigTable::new(dynamo.clone(), name.stage.table("config"));
    let aws = AwsClients {
        dynamo,
        sqs: aws_sdk_sqs::Client::new(&sdk),
    };
    let notifier = cold_start(
        &name,
        &config,
        &secrets,
        aws,
        || HyperHttpClient::with_native_roots(MAX_RESPONSE_BYTES),
        SystemClock,
    )
    .await?;
    tracing::info!(
        function = name.function.as_str(),
        stage = name.stage.as_str(),
        "started"
    );
    let notifier = Arc::new(notifier);
    let service = service_fn(move |event: LambdaEvent<Value>| {
        let notifier = notifier.clone();
        async move {
            notifier
                .handle_event(&event.payload)
                .await
                .map(|_| ())
                .map_err(|failed| failed.0)
        }
    });
    Ok(run(service).await)
}

/// Starts the function and serves until something ends it: the start that failed, or the runtime's loop returning.
pub async fn serve() -> RunError {
    match start().await {
        Ok(ended) => RunError::Runtime(format!("{ended:?}")),
        Err(e) => RunError::Startup(e),
    }
}

/// The process's entry (`src/main.rs` calls it and nothing else): logs as JSON lines and serves. Lambda's loop does not
/// end, so whatever ends [`serve`] is a failure of the process, with the reason in the log.
#[tokio::main(flavor = "current_thread")]
pub async fn main() -> ExitCode {
    // A second initialisation (a test process that ran this twice) keeps the first subscriber.
    let _ = tracing_subscriber::fmt()
        .json()
        .with_max_level(tracing::Level::INFO)
        .without_time()
        .try_init();
    let error = serve().await;
    tracing::error!(%error, "the function stopped");
    ExitCode::FAILURE
}
