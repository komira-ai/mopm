//! The executable's command line. Lambda starts it with none, and then GitHub is GitHub itself
//! ([`GitHubEndpoints::production`]).
//!
//! `--github-origin <origin>` is for the end-to-end test only (`e2e_test.zig`, the one caller): it points both of GitHub's
//! hosts, the browser's and the API's, at one `https://` origin, the test's GitHub stand-in on loopback, so that the
//! callback's token exchange and `GET /user` run against the built program. The origin is `https://`, a host and an
//! optional port, nothing after them; the HTTPS client still checks the certificate against the system's roots. No stage
//! passes it, and no environment variable or setting does the same. Any other argument stops the start, by name.

use std::ffi::OsString;

use thiserror::Error;

use crate::github::GitHubEndpoints;

/// The one flag.
pub const GITHUB_ORIGIN: &str = "--github-origin";

/// Why the command line was refused. A message names the argument, which is never a secret.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ArgsError {
    #[error("an argument is not UTF-8")]
    NotUtf8,
    #[error("unknown argument {0:?}")]
    Unknown(String),
    #[error("--github-origin needs a value")]
    MissingValue,
    #[error("--github-origin is given more than once")]
    Repeated,
    #[error("--github-origin {0:?} is not an https origin (https://, a host and an optional port, nothing after them)")]
    NotAnOrigin(String),
}

/// What the command line says.
#[derive(Debug, PartialEq, Eq)]
pub struct Args {
    /// Where the function finds GitHub.
    pub github: GitHubEndpoints,
}

fn utf8(arg: OsString) -> Result<String, ArgsError> {
    arg.into_string().map_err(|_| ArgsError::NotUtf8)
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

impl Args {
    /// Reads `args`, the arguments after the program's name.
    pub fn parse<I: IntoIterator<Item = OsString>>(args: I) -> Result<Args, ArgsError> {
        let mut github = None;
        let mut args = args.into_iter();
        while let Some(arg) = args.next() {
            let arg = utf8(arg)?;
            if arg != GITHUB_ORIGIN {
                return Err(ArgsError::Unknown(arg));
            }
            let value = utf8(args.next().ok_or(ArgsError::MissingValue)?)?;
            if github.is_some() {
                return Err(ArgsError::Repeated);
            }
            github = Some(origin(value)?);
        }
        Ok(Args {
            github: github.map_or_else(GitHubEndpoints::production, |o| {
                GitHubEndpoints::new(&o, &o)
            }),
        })
    }
}

#[cfg(test)]
#[path = "args_tests.rs"]
mod tests;
