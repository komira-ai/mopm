//! Who an account event is told to (docs/design/central-login-and-notifications.md, section 4.2), read when the event
//! is published:
//!
//! * [`Recipients::owners`]: the accounts that are owners of a namespace now, one `Query` of the namespace's partition
//!   of `mopm-<stage>-namespace_members` (every page, strongly consistent). A row is an owner's while its `role` is
//!   `owner`; a removed member's row has the role `removed`.
//! * [`Recipients::person`]: the person an account is linked to, one `GetItem` of the account's row in
//!   `mopm-<stage>-users` (key `github_id`, the number as a string, strongly consistent). The row's `login` attribute
//!   is `<iss>#<sub>`, split at the first `#`; a row with no `login`, one with `login_removed_at`, and no row at all
//!   are an account with no person.
//! * [`Recipients::people`]: the people of a set of accounts, in ascending account order, those with no person left out.
//!
//! A fault of either table fails the message, which is delivered again.

use std::collections::BTreeSet;

use aws_sdk_dynamodb::error::DisplayErrorContext;
use aws_sdk_dynamodb::types::AttributeValue;
use aws_sdk_dynamodb::Client;
use mopm_ports::error::{PortError, PortResult};

/// A person of the login service: the pair a notification names a recipient by.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Person {
    pub iss: String,
    pub sub: String,
}

fn fault<E: std::error::Error + 'static>(what: &str, e: E) -> PortError {
    PortError::fault(format!("{what}: {}", DisplayErrorContext(e)))
}

/// The two tables of one stage the recipients are read from.
pub struct Recipients {
    client: Client,
    members_table: String,
    users_table: String,
}

impl Recipients {
    /// Reads `members_table` (`mopm-<stage>-namespace_members`) and `users_table` (`mopm-<stage>-users`).
    pub fn new(
        client: Client,
        members_table: impl Into<String>,
        users_table: impl Into<String>,
    ) -> Recipients {
        Recipients {
            client,
            members_table: members_table.into(),
            users_table: users_table.into(),
        }
    }

    /// The accounts that are owners of `namespace`.
    pub async fn owners(&self, namespace: &str) -> PortResult<BTreeSet<u64>> {
        let mut owners = BTreeSet::new();
        let mut start = None;
        loop {
            let page = self
                .client
                .query()
                .table_name(&self.members_table)
                .key_condition_expression("#namespace = :namespace")
                .expression_attribute_names("#namespace", "namespace")
                .expression_attribute_values(":namespace", AttributeValue::S(namespace.to_string()))
                .consistent_read(true)
                .set_exclusive_start_key(start)
                .send()
                .await
                .map_err(|e| fault("query namespace members", e))?;
            for row in page.items() {
                if !matches!(row.get("role"), Some(AttributeValue::S(r)) if r == "owner") {
                    continue;
                }
                let member = row
                    .get("member")
                    .and_then(|m| m.as_s().ok())
                    .and_then(|m| m.parse::<u64>().ok());
                owners.insert(member.ok_or_else(|| {
                    PortError::fault(format!(
                        "an owner row of the namespace {namespace} has no account id as its member"
                    ))
                })?);
            }
            start = page.last_evaluated_key;
            if start.is_none() {
                return Ok(owners);
            }
        }
    }

    /// The person `account` is linked to, if it is linked.
    pub async fn person(&self, account: u64) -> PortResult<Option<Person>> {
        let got = self
            .client
            .get_item()
            .table_name(&self.users_table)
            .key("github_id", AttributeValue::S(account.to_string()))
            .consistent_read(true)
            .send()
            .await
            .map_err(|e| fault("get user", e))?;
        let Some(item) = got.item else {
            return Ok(None);
        };
        let Some(AttributeValue::S(login)) = item.get("login") else {
            return Ok(None);
        };
        if item.contains_key("login_removed_at") {
            return Ok(None);
        }
        let (iss, sub) = login.split_once('#').ok_or_else(|| {
            PortError::fault(format!(
                "the login of the account {account} is not <iss>#<sub>"
            ))
        })?;
        Ok(Some(Person {
            iss: iss.to_string(),
            sub: sub.to_string(),
        }))
    }

    /// The people of `accounts`, in ascending account order.
    pub async fn people(&self, accounts: &BTreeSet<u64>) -> PortResult<Vec<Person>> {
        let mut people = Vec::with_capacity(accounts.len());
        for account in accounts {
            people.extend(self.person(*account).await?);
        }
        Ok(people)
    }
}
