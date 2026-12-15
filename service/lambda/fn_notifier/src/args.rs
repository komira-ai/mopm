//! The executable's command line. Lambda starts it with none, and then the login service and the notification service
//! are where the stage's settings say (`central_issuer_url`, `central_notifications_url`).
//!
//! `--central-endpoint <https origin>` is for the end-to-end test only (`e2e_test.zig` is the one run that passes it;
//! the unit and process tests parse it or have it refused): it replaces the
//! origin (scheme, host and port) of both of those URLs with one `https://` origin, the test's stand-in on loopback, and
//! keeps their paths, so that the service-token request and the publish run against the built program. The origin is
//! `https://`, a host and an optional port, nothing after them; the HTTPS client still checks the certificate against
//! the system's roots. The settings keep refusing a port in the item's `central_*` URLs, so this flag is the only way to
//! one. No stage passes it, and no environment variable or setting does the same. Any other argument stops the start,
//! by name, before any call.

use std::ffi::OsString;

use mopm_web::settings::CentralSettings;
use thiserror::Error;

/// The one flag.
pub const CENTRAL_ENDPOINT: &str = "--central-endpoint";

/// Why the command line was refused. A message names the argument, which is never a secret.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ArgsError {
    #[error("an argument is not UTF-8")]
    NotUtf8,
    #[error("unknown argument {0:?}")]
    Unknown(String),
    #[error("--central-endpoint needs a value")]
    MissingValue,
    #[error("--central-endpoint is given more than once")]
    Repeated,
    #[error("--central-endpoint {0:?} is not an https origin (https://, a host and an optional port, nothing after them)")]
    NotAnOrigin(String),
}

/// The `https://` origin `--central-endpoint` names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CentralEndpoint(String);

impl CentralEndpoint {
    /// `value` when it is `https://` and an authority (a host and an optional port) with nothing after it. The authority
    /// is not checked further: one that names no reachable server fails at the first call, by name.
    pub fn parse(value: String) -> Result<CentralEndpoint, ArgsError> {
        let authority = value.strip_prefix("https://").unwrap_or_default();
        let refused = |c: char| {
            matches!(c, '/' | '?' | '#' | '@' | '\\') || c.is_whitespace() || c.is_control()
        };
        if authority.is_empty() || authority.contains(refused) {
            return Err(ArgsError::NotAnOrigin(value));
        }
        Ok(CentralEndpoint(value))
    }

    /// The origin, as given.
    pub fn origin(&self) -> &str {
        &self.0
    }

    /// `url` with its scheme and authority replaced by this origin, its path kept.
    pub fn rebase(&self, url: &str) -> String {
        let rest = url.split_once("://").map_or(url, |(_, rest)| rest);
        let path = rest.find('/').map_or("", |i| &rest[i..]);
        format!("{}{path}", self.0)
    }

    /// `central` with its login service and notification service URLs rebased; everything else as it was.
    pub fn apply(&self, central: CentralSettings) -> CentralSettings {
        CentralSettings {
            issuer_url: self.rebase(&central.issuer_url),
            notifications_url: self.rebase(&central.notifications_url),
            ..central
        }
    }
}

/// What the command line says.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Args {
    /// Where both central services are reached; `None` (Lambda) leaves the stage's settings as they are.
    pub central_endpoint: Option<CentralEndpoint>,
}

fn utf8(arg: OsString) -> Result<String, ArgsError> {
    arg.into_string().map_err(|_| ArgsError::NotUtf8)
}

impl Args {
    /// Reads `args`, the arguments after the program's name.
    pub fn parse<I: IntoIterator<Item = OsString>>(args: I) -> Result<Args, ArgsError> {
        let mut central_endpoint = None;
        let mut args = args.into_iter();
        while let Some(arg) = args.next() {
            let arg = utf8(arg)?;
            if arg != CENTRAL_ENDPOINT {
                return Err(ArgsError::Unknown(arg));
            }
            let value = utf8(args.next().ok_or(ArgsError::MissingValue)?)?;
            if central_endpoint.is_some() {
                return Err(ArgsError::Repeated);
            }
            central_endpoint = Some(CentralEndpoint::parse(value)?);
        }
        Ok(Args { central_endpoint })
    }
}

#[cfg(test)]
#[path = "args_tests.rs"]
mod tests;
