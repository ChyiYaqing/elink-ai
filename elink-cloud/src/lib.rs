//! Account server for elink-ai.
//!
//! Clients derive every key from the password themselves. The server sees only
//! `auth_key`, which proves the password, and `wrapped`, which it cannot open.

pub mod api;
pub mod limit;
pub mod mail;
pub mod store;
