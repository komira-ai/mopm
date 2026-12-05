//! The notifier's dead-letter queue, `mopm-<stage>-notifier-dlq` (docs/design/central-login-and-notifications.md,
//! section 4.1, "Failure"): the same standard queue Lambda moves a message to after SNS's deliveries failed. The
//! notifier sends a message there itself when delivering it again would get the same answer (any 4xx but the one 401
//! it handles). The body is the SNS event as the function received it, with just that record, so a person reads both
//! kinds of dead letter the same way. Its depth has an alarm with no action: an outage of the notification path cannot
//! be reported through itself.

use aws_sdk_sqs::error::DisplayErrorContext;
use aws_sdk_sqs::Client;
use mopm_ports::error::{PortError, PortResult};

/// The queue's name under the stage: `mopm-<stage>-notifier-dlq`.
pub const QUEUE: &str = "notifier-dlq";

fn fault<E: std::error::Error + 'static>(what: &str, e: E) -> PortError {
    PortError::fault(format!("{what}: {}", DisplayErrorContext(e)))
}

/// `SendMessage` to the dead-letter queue.
pub struct DeadLetters {
    client: Client,
    url: String,
}

impl DeadLetters {
    /// The queue named `queue_name`, its URL read once (`GetQueueUrl`).
    pub async fn locate(client: Client, queue_name: &str) -> PortResult<DeadLetters> {
        let got = client
            .get_queue_url()
            .queue_name(queue_name)
            .send()
            .await
            .map_err(|e| fault("sqs GetQueueUrl", e))?;
        let url = got.queue_url().map(str::to_string).ok_or_else(|| {
            PortError::fault(format!("sqs GetQueueUrl of {queue_name} answered no URL"))
        })?;
        Ok(DeadLetters { client, url })
    }

    /// Sends `body`.
    pub async fn send(&self, body: String) -> PortResult<()> {
        self.client
            .send_message()
            .queue_url(&self.url)
            .message_body(body)
            .send()
            .await
            .map(|_| ())
            .map_err(|e| fault("sqs SendMessage", e))
    }
}
