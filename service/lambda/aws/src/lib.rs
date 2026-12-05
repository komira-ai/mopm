//! mopm_aws: the ports on the AWS SDK for Rust: the DynamoDB adapters of the three stores and of the web sign-in's
//! namespaces and login transactions, and the stage's `config` table (`dynamo`), and the S3, SQS, CloudFront and Secrets Manager ones (`services`); and
//! outbound HTTPS on hyper and rustls (`http`).

pub mod dynamo;
pub mod http;
pub mod services;

#[cfg(test)]
mod dynamo_config_tests;
#[cfg(test)]
mod dynamo_specifics;
#[cfg(test)]
mod dynamo_tests;
#[cfg(test)]
mod dynamo_user_link_tests;
#[cfg(test)]
mod dynamo_web_login_tests;
#[cfg(test)]
mod services_tests;
