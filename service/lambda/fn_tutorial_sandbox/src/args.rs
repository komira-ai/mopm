//! The command line: two optional flags. Lambda starts the function without arguments.
//!
//! * `--aws-endpoint-url <url>` points the DynamoDB and Secrets Manager clients at one endpoint (the end-to-end test's
//!   loopback server).
//! * `--e2b-api-url <origin>` is for the end-to-end test only (`e2e_test.zig`, the one caller): it points E2B's create
//!   call at one `https://` origin, the test's E2B stand-in on loopback, in place of [`mopm_e2b::E2B_API`]. The origin is
//!   `https://`, a host and an optional port, nothing after them; the HTTPS client still checks the certificate against
//!   the system's roots. No stage passes it, and no environment variable or setting does the same.
//!
//! Anything else fails the start: a flag the function does not know is a deploy mistake, not something to ignore.

use thiserror::Error;

/// The flag that points the AWS clients at one endpoint.
pub const AWS_ENDPOINT_FLAG: &str = "--aws-endpoint-url";

/// The flag that points E2B's create call at one origin.
pub const E2B_API_FLAG: &str = "--e2b-api-url";

/// What the command line set.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Options {
    /// `--aws-endpoint-url`: the endpoint of both AWS clients; `None` leaves the SDK's own endpoints.
    pub aws_endpoint_url: Option<String>,
    /// `--e2b-api-url`: E2B's API base; `None` leaves E2B's own.
    pub e2b_api_url: Option<String>,
}

/// An argument the function does not take. A message names the argument, which is never a secret.
#[derive(Clone, Debug, PartialEq, Eq, Error)]
pub enum ArgsError {
    /// A flag other than the two, or a bare word.
    #[error("unknown argument {0:?}; the flags are --aws-endpoint-url <url> and --e2b-api-url <https origin>")]
    Unknown(String),
    /// A flag as the last argument.
    #[error("{0} needs a value")]
    MissingValue(&'static str),
    /// A flag twice.
    #[error("{0} is given twice")]
    Repeated(&'static str),
    /// `--e2b-api-url` with a value that is not an `https://` origin.
    #[error("--e2b-api-url {0:?} is not an https origin (https://, a host and an optional port, nothing after them)")]
    NotAnOrigin(String),
}

/// `value` when it is `https://` and an authority (a host and an optional port) with nothing after it.
fn origin(value: String) -> Result<String, ArgsError> {
    let authority = value.strip_prefix("https://").unwrap_or_default();
    let refused =
        |c: char| matches!(c, '/' | '?' | '#' | '@' | '\\') || c.is_whitespace() || c.is_control();
    if authority.is_empty() || authority.contains(refused) {
        return Err(ArgsError::NotAnOrigin(value));
    }
    Ok(value)
}

impl Options {
    /// The options of the arguments after the program's name.
    pub fn parse(args: impl IntoIterator<Item = String>) -> Result<Options, ArgsError> {
        let mut options = Options::default();
        let mut args = args.into_iter();
        while let Some(arg) = args.next() {
            let (flag, slot) = match arg.as_str() {
                AWS_ENDPOINT_FLAG => (AWS_ENDPOINT_FLAG, &mut options.aws_endpoint_url),
                E2B_API_FLAG => (E2B_API_FLAG, &mut options.e2b_api_url),
                _ => return Err(ArgsError::Unknown(arg)),
            };
            let value = args.next().ok_or(ArgsError::MissingValue(flag))?;
            if slot.is_some() {
                return Err(ArgsError::Repeated(flag));
            }
            *slot = Some(if flag == E2B_API_FLAG {
                origin(value)?
            } else {
                value
            });
        }
        Ok(options)
    }

    /// E2B's API base: `--e2b-api-url` when it was given, else `default` (E2B's own, in the function).
    pub fn e2b_api(&self, default: &str) -> String {
        self.e2b_api_url
            .clone()
            .unwrap_or_else(|| default.to_string())
    }
}

#[cfg(test)]
#[path = "args_tests.rs"]
mod tests;
