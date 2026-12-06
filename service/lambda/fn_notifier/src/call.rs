//! What a failed call to the login service or the notification service means for the message
//! (docs/design/central-login-and-notifications.md, section 4.1, "Failure"):
//!
//! | what fails | [`Failure`] |
//! |---|---|
//! | a 5xx, no connection, or no whole answer in [`REQUEST_TIMEOUT`] | [`Failure::Retry`]: the message fails, and SNS delivers it again |
//! | any other 4xx (a 401 from the publish only after one new token, [`crate::publish`]) | [`Failure::DeadLetter`]: logged and sent to the dead-letter queue at once |
//!
//! Anything else that goes wrong (a 1xx or 3xx, a 2xx the notifier cannot read, a store fault) is retried: the message
//! lands in the dead-letter queue after SNS's retries if it keeps failing.

use std::time::Duration;

use mopm_ports::error::PortError;

/// The longest either call may take, connecting included.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

/// Why a message was not handled.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Failure {
    /// Fail the message, so it is delivered again.
    Retry(String),
    /// Send the message to the dead-letter queue now; delivering it again would get the same answer.
    DeadLetter(String),
}

/// What the non-2xx `status` of `what` means.
pub fn refused(what: &str, status: u16) -> Failure {
    let why = format!("{what} answered {status}");
    if (400..500).contains(&status) {
        Failure::DeadLetter(why)
    } else {
        Failure::Retry(why)
    }
}

/// A call to `what` that got no answer, or failed before it was sent.
pub fn no_answer(what: &str, e: PortError) -> Failure {
    Failure::Retry(format!("{what}: {e}"))
}
