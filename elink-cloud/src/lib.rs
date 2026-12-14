//! Account and encrypted sync server for elink-ai.
//!
//! Clients derive the login and wrapping keys from the password. The random
//! account key stays encrypted on the server, as do the records it protects.

pub mod api;
pub mod limit;
pub mod mail;
pub mod store;
