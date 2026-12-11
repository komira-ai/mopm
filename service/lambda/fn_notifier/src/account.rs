//! The account events the notifier reads from its queue `mopm-<stage>-notify`
//! (docs/design/central-login-and-notifications.md, section 4.2): the three kinds, their fixed text, and the message
//! the API writes. The body of an SQS record is one JSON object:
//!
//! ```text
//! {"kind":"namespace_member_added","namespace":"acme","member":101,"actor":202,"at":"2026-12-05T10:00:00.000Z"}
//! {"kind":"namespace_member_removed","namespace":"acme","member":101,"actor":202,"at":"2026-12-05T10:00:00.000Z"}
//! {"kind":"api_token_created","token_id":"tok_0123456789abcdef01234567","github_id":101}
//! ```
//!
//! `member`, `actor` and `github_id` are GitHub account ids. Members the notifier does not read are ignored. Title and
//! body are fixed text per kind: nothing of the message is copied into a notification but the namespace or the token's
//! id as `sourceRef` and in the `dedupeKey`. The kinds are `account.json`, which this module embeds and the stacks' test
//! of the registration records (service/infra/stacks/test/registration.test.ts) reads.

use mopm_web::embedded::{same, Json};
use serde_json::{json, Value};
use thiserror::Error;

use crate::alarm::Severity;
use crate::recipients::Person;

/// One kind of account event and the notification it becomes.
#[derive(Debug, PartialEq, Eq)]
pub struct Kind {
    /// The notification kind, one the stage's record declares.
    pub name: &'static str,
    pub severity: Severity,
    pub title: &'static str,
    pub body: &'static str,
}

const TABLE: Json = Json::new(include_bytes!("account.json")).get("kinds");

/// The kind of row `i` of `account.json`.
const fn row(i: usize) -> Kind {
    let k = TABLE.at(i);
    Kind {
        name: k.get("name").as_str(),
        severity: Severity::read(k.get("severity").as_str()),
        title: k.get("title").as_str(),
        body: k.get("body").as_str(),
    }
}

/// The three kinds of `account.json`, in the order of section 4.2's table.
pub const KINDS: [Kind; 3] = {
    assert!(TABLE.count() == 3, "account.json: not three kinds");
    [row(0), row(1), row(2)]
};

/// The kind of an `api_token_created` event.
const TOKEN_CREATED: &Kind = &KINDS[kind_index(&KINDS, "api_token_created")];

/// Where the kind `name` is in `kinds`; a name that is not there is refused (a compile error for [`TOKEN_CREATED`]).
pub(crate) const fn kind_index(kinds: &[Kind], name: &str) -> usize {
    let mut i = 0;
    while i < kinds.len() {
        if same(kinds[i].name, name) {
            return i;
        }
        i += 1;
    }
    panic!("account.json: a kind the notifier reads is not there")
}

/// Why a message is not an account event. None of these is retried: the same message would be refused again.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum EventError {
    #[error("the message is not a JSON object: {0}")]
    NotAnEvent(String),
    #[error("the kind {0:?} is not an account event")]
    UnknownKind(String),
    #[error("the {kind} event has no usable {field}")]
    MissingField {
        kind: &'static str,
        field: &'static str,
    },
}

/// One account event, read from a message.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// A member added to or removed from an organization namespace by an owner.
    Member {
        kind: &'static Kind,
        namespace: String,
        member: u64,
        actor: u64,
        at: String,
    },
    /// An API token created for an account.
    Token { token_id: String, github_id: u64 },
}

fn text(object: &Value, kind: &'static Kind, field: &'static str) -> Result<String, EventError> {
    object
        .get(field)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or(EventError::MissingField {
            kind: kind.name,
            field,
        })
}

fn account(object: &Value, kind: &'static Kind, field: &'static str) -> Result<u64, EventError> {
    object
        .get(field)
        .and_then(Value::as_u64)
        .ok_or(EventError::MissingField {
            kind: kind.name,
            field,
        })
}

/// The event `body` (an SQS record's body) carries.
pub fn parse(body: &str) -> Result<Event, EventError> {
    let object: Value =
        serde_json::from_str(body).map_err(|e| EventError::NotAnEvent(e.to_string()))?;
    let name = object.get("kind").and_then(Value::as_str).unwrap_or("");
    let Some(kind) = KINDS.iter().find(|k| k.name == name) else {
        return Err(EventError::UnknownKind(name.to_string()));
    };
    if kind.name == TOKEN_CREATED.name {
        return Ok(Event::Token {
            token_id: text(&object, kind, "token_id")?,
            github_id: account(&object, kind, "github_id")?,
        });
    }
    Ok(Event::Member {
        kind,
        namespace: text(&object, kind, "namespace")?,
        member: account(&object, kind, "member")?,
        actor: account(&object, kind, "actor")?,
        at: text(&object, kind, "at")?,
    })
}

impl Event {
    pub fn kind(&self) -> &'static Kind {
        match self {
            Event::Member { kind, .. } => kind,
            Event::Token { .. } => TOKEN_CREATED,
        }
    }

    /// The namespace of a member event.
    pub fn namespace(&self) -> Option<&str> {
        match self {
            Event::Member { namespace, .. } => Some(namespace),
            Event::Token { .. } => None,
        }
    }

    /// The account the event is about: the member, or the token's account.
    pub fn subject(&self) -> u64 {
        match self {
            Event::Member { member, .. } => *member,
            Event::Token { github_id, .. } => *github_id,
        }
    }

    /// The owner who did it, who is not told.
    pub fn actor(&self) -> Option<u64> {
        match self {
            Event::Member { actor, .. } => Some(*actor),
            Event::Token { .. } => None,
        }
    }

    /// The `sourceRef`: the namespace, or the token's id.
    pub fn source_ref(&self) -> &str {
        match self {
            Event::Member { namespace, .. } => namespace,
            Event::Token { token_id, .. } => token_id,
        }
    }

    /// The `dedupeKey`: `<kind>:<namespace>:<member>:<at>`, or `<kind>:<token_id>`.
    pub fn dedupe_key(&self) -> String {
        match self {
            Event::Member {
                kind,
                namespace,
                member,
                at,
                ..
            } => format!("{}:{namespace}:{member}:{at}", kind.name),
            Event::Token { token_id, .. } => format!("{}:{token_id}", TOKEN_CREATED.name),
        }
    }

    /// The request body for `recipients`.
    pub fn to_json(&self, recipients: &[Person]) -> Value {
        let kind = self.kind();
        json!({
            "kind": kind.name,
            "severity": kind.severity.as_str(),
            "title": kind.title,
            "body": kind.body,
            "sourceRef": self.source_ref(),
            "dedupeKey": self.dedupe_key(),
            "resolve": false,
            "recipients": recipients
                .iter()
                .map(|p| json!({"iss": p.iss, "sub": p.sub}))
                .collect::<Vec<Value>>(),
        })
    }
}
