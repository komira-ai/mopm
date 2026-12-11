//! mopm_testing: the in-memory implementations of the ports (`mopm_ports`), the contract every
//! implementation of a port must keep, a clock and a random source a test sets, and seeds.
//!
//! The contract suites are scenarios (`store_cases`, `auth_cases`, `publish_cases`, `namespace_cases`,
//! `web_login_cases`) run by the macros [`store_contract_tests!`], [`auth_contract_tests!`],
//! [`publish_contract_tests!`], [`namespace_contract_tests!`] and [`web_login_contract_tests!`] against any
//! implementation: here against the memory ones, in `mopm_aws` against the DynamoDB ones.
//!
//! The fakes of outside services are servers on loopback: `fake_dynamo` (DynamoDB), `fake_http` (any HTTP service,
//! scripted), and on it `fake_github` (the OAuth web flow and `GET /user`) and `fake_e2b` (E2B's create call).
//!
//! [`tls_front`] is the TLS side of the functions' end-to-end tests: the executable `tls_front` puts the test-only
//! certificate for 127.0.0.1 in front of a Zig test's plain loopback server.

pub mod auth_cases;
pub mod env;
pub mod fake_dynamo;
pub mod fake_e2b;
pub mod fake_github;
pub mod fake_http;
pub mod memory_auth;
pub mod memory_namespaces;
pub mod memory_publish;
pub mod memory_store;
pub mod memory_web_login;
pub mod namespace_cases;
pub mod publish_cases;
pub mod records;
pub mod scripted_http;
pub mod seed;
pub mod store_cases;
pub mod tls_front;
pub mod web_login_cases;

#[cfg(test)]
mod memory_contract {
    mod store {
        use crate::memory_store::MemoryStore;
        crate::store_contract_tests!(MemoryStore::new);
    }
    mod auth {
        use crate::memory_auth::MemoryAuthStore;
        crate::auth_contract_tests!(MemoryAuthStore::new);
    }
    mod publish {
        use crate::memory_publish::MemoryPublishStore;
        crate::publish_contract_tests!(MemoryPublishStore::new);
    }
    mod namespaces {
        use crate::memory_namespaces::MemoryNamespaceStore;
        crate::namespace_contract_tests!(MemoryNamespaceStore::new);
    }
    mod web_login {
        use crate::memory_web_login::MemoryWebLoginStore;
        crate::web_login_contract_tests!(MemoryWebLoginStore::new);
    }
}
