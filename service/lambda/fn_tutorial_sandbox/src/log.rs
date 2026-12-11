//! The one log line of each request, a JSON object on stdout with its keys in a fixed order. Nothing else is printed:
//! no tracing subscriber is installed. A line never holds the E2B key, the sandbox's access token, the session token,
//! the CSRF value or a cookie: it names the outcome, a reason class and the ids that are ours.
//!
//! The event name, each line's outcome and the order of its keys are `log.json`'s, which this module embeds and
//! site/test/docs-stores.test.ts reads (the page docs/what-mopm-stores.md shows the `created` line).

use std::io::Write;
use std::sync::{Arc, Mutex, PoisonError};

use mopm_web::embedded::{same, Json};
use serde_json::Value;

/// Where a line goes: stdout in the function, a recorder in a test.
pub type Sink = Arc<dyn Fn(&str) + Send + Sync>;

/// Writes each line to `out`, followed by a newline, and flushes it, so a line is out before the answer is posted. A
/// write that fails is dropped: the answer does not depend on the log.
pub fn writer_sink(out: Box<dyn Write + Send>) -> Sink {
    let out = Mutex::new(out);
    Arc::new(move |line| {
        let mut out = out.lock().unwrap_or_else(PoisonError::into_inner);
        let _ = writeln!(out, "{line}").and_then(|()| out.flush());
    })
}

/// Writes each line to stdout ([`writer_sink`]).
pub fn stdout_sink() -> Sink {
    writer_sink(Box::new(std::io::stdout()))
}

fn text(s: &str) -> String {
    Value::String(s.to_string()).to_string()
}

const LOG: Json = Json::new(include_bytes!("log.json"));
/// The `event` of every line.
const EVENT: &str = LOG.get("event").as_str();
const LINES: Json = LOG.get("lines");
/// The `reason` of the `internal` line.
const INTERNAL_REASON: &str = LINES.get("internal").get("reason").as_str();

const CREATED: Line<5> = Line::read(
    "created",
    ["event", "github_id", "outcome", "request_id", "sandbox_id"],
);
const UNAVAILABLE: Line<4> =
    Line::read("unavailable", ["event", "outcome", "reason", "request_id"]);
const REFUSED: Line<4> = Line::read("refused", ["event", "outcome", "reason", "request_id"]);
const INTERNAL: Line<4> = Line::read("internal", ["event", "outcome", "reason", "request_id"]);

/// One line of `log.json`: its outcome and its `N` keys in the order written, each with where its value is among the
/// values [`Line::write`] is given.
pub(crate) struct Line<const N: usize> {
    outcome: &'static str,
    keys: [&'static str; N],
    value_of: [usize; N],
}

impl<const N: usize> Line<N> {
    /// The line `name` of `log.json`, whose keys are exactly `names`, in any order: `names` is the order of the values
    /// [`Line::write`] is given. Anything else is refused (a compile error in the `const` items above).
    pub(crate) const fn read(name: &str, names: [&str; N]) -> Line<N> {
        Line::of(LINES.get(name), names)
    }

    /// The line `line` (an object with `outcome` and `keys`), read as [`Line::read`] reads it.
    pub(crate) const fn of(line: Json, names: [&str; N]) -> Line<N> {
        let listed = line.get("keys");
        assert!(
            listed.count() == N,
            "log.json: a line has other keys than its values"
        );
        let mut keys = [""; N];
        let mut value_of = [0; N];
        let mut i = 0;
        while i < N {
            keys[i] = listed.at(i).as_str();
            let mut j = 0;
            while j < N && !same(names[j], keys[i]) {
                j += 1;
            }
            assert!(j < N, "log.json: a line has a key it has no value for");
            let mut k = 0;
            while k < i {
                assert!(value_of[k] != j, "log.json: a line has a key twice");
                k += 1;
            }
            value_of[i] = j;
            i += 1;
        }
        Line {
            outcome: line.get("outcome").as_str(),
            keys,
            value_of,
        }
    }

    /// The line: a JSON object of the keys in order, each with its value from `values` (JSON text, in the order of the
    /// names the line was read with).
    pub(crate) fn write(&self, values: [String; N]) -> String {
        let mut out = String::from("{");
        for (i, key) in self.keys.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&text(key));
            out.push(':');
            out.push_str(&values[self.value_of[i]]);
        }
        out.push('}');
        out
    }
}

/// A sandbox was created for the account `github_id`.
pub fn created(github_id: u64, request_id: &str, sandbox_id: &str) -> String {
    CREATED.write([
        text(EVENT),
        github_id.to_string(),
        text(CREATED.outcome),
        text(request_id),
        text(sandbox_id),
    ])
}

/// The sandbox service could not give a sandbox; `reason` is a class (`e2b_status_429`, `secret_missing`, ...).
pub fn unavailable(request_id: &str, reason: &str) -> String {
    UNAVAILABLE.write([
        text(EVENT),
        text(UNAVAILABLE.outcome),
        text(reason),
        text(request_id),
    ])
}

/// The request was refused (400, 401, 403); `code` is the error code of the answer.
pub fn refused(request_id: &str, code: &str) -> String {
    REFUSED.write([
        text(EVENT),
        text(REFUSED.outcome),
        text(code),
        text(request_id),
    ])
}

/// The function failed on its own side (500).
pub fn internal(request_id: &str) -> String {
    INTERNAL.write([
        text(EVENT),
        text(INTERNAL.outcome),
        text(INTERNAL_REASON),
        text(request_id),
    ])
}

#[cfg(test)]
#[path = "log_tests.rs"]
mod tests;
