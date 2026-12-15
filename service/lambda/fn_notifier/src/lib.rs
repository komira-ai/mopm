//! fn_notifier: the stage's alarm notifier (docs/design/central-login-and-notifications.md, section 4.1). It takes
//! the messages of the SNS topic `mopm-<stage>-alarms`, to which each of the stage's eight CloudWatch alarms sends its
//! `ALARM` and `OK` transitions, and publishes them to the environment's notification service. It also takes the
//! account events of the queue `mopm-<stage>-notify` (section 4.2) and publishes each to the people it concerns. On a
//! stage without a `central` block it takes each message and publishes nothing.
//!
//! The pieces:
//!
//! * [`alarm`]: the eight alarms, their kinds and fixed text, and the CloudWatch message;
//! * [`account`]: the three account events, their fixed text, and the queue's message;
//! * [`recipients`]: the owners of a namespace and the person an account is linked to;
//! * [`episodes`]: an alarm's live episode, a row of the stage's `config` table;
//! * [`credential`]: the app credential, signed with the stage's key;
//! * [`tokens`]: service tokens for the notification service, reused until 60 seconds before they expire;
//! * [`publish`]: the publish, and its one retry after a 401;
//! * [`call`]: what a failed call means for the message;
//! * [`dead_letters`]: the notifier's dead-letter queue;
//! * [`handler`]: one SNS or SQS event;
//! * [`args`]: the command line, empty on Lambda; `--central-endpoint` for the end-to-end test;
//! * [`startup`]: the cold start, generic over the config table, the secret reader, the HTTPS client and the clock;
//! * [`clock`]: the system clock;
//! * [`runtime`]: the wiring to the AWS SDK and `lambda_runtime`; the executable (`src/main.rs`) only calls
//!   [`runtime::main`] with its arguments.

pub mod account;
pub mod alarm;
pub mod args;
pub mod call;
pub mod clock;
pub mod credential;
pub mod dead_letters;
pub mod episodes;
pub mod handler;
pub mod publish;
pub mod recipients;
pub mod runtime;
pub mod startup;
pub mod tokens;

pub use clock::SystemClock;
pub use handler::{Notifier, Outcome};
pub use startup::cold_start;

#[cfg(test)]
mod account_handler_tests;
#[cfg(test)]
mod account_tests;
#[cfg(test)]
mod alarm_tests;
#[cfg(test)]
mod credential_tests;
#[cfg(test)]
mod handler_tests;
#[cfg(test)]
mod startup_tests;
#[cfg(test)]
mod test_support;
#[cfg(test)]
mod tokens_tests;
