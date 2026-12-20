use std::path::Path;

use anyhow::Result;
use ring::digest;
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::Serialize;

pub const CODE_TTL_SECONDS: i64 = 15 * 60;
const CODE_ATTEMPTS: i64 = 5;
const MAX_DEVICES: i64 = 50;
pub(crate) const MAX_SYNC_RECORDS: usize = 256;
const MAX_PAGE_BYTES: usize = 768 * 1024;
const MAX_ACCOUNT_BYTES: i64 = 20 * 1024 * 1024;
/// Writing `last_seen_at` on every request would turn each read into a write.
const LAST_SEEN_STEP_SECONDS: i64 = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Purpose {
    Register,
    Reset,
}

impl Purpose {
    fn as_str(self) -> &'static str {
        match self {
            Self::Register => "register",
            Self::Reset => "reset",
        }
    }
}

/// What the password protects. The server can replace it but never read it.
pub struct Secret<'a> {
    pub auth_key: &'a [u8],
    pub kdf_version: u32,
    pub wrapped: &'a str,
}

/// `id` is the client's own node ID, so logging in again replaces the old row.
pub struct NewDevice<'a> {
    pub id: &'a str,
    pub name: &'a str,
    pub token: &'a str,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Session {
    pub account_id: i64,
    pub device_id: String,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Login {
    pub account_id: i64,
    pub kdf_version: u32,
    pub wrapped: String,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub last_seen_at: i64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum AddDevice {
    Added,
    TooMany,
}

pub(crate) struct Record {
    pub stream: String,
    pub record_id: String,
    pub revision: i64,
    pub sealed: Vec<u8>,
}

pub(crate) enum SyncResult {
    Page {
        cursor: i64,
        records: Vec<Record>,
        has_more: bool,
    },
    InvalidCursor,
    QuotaExceeded,
}

pub struct Store {
    conn: Connection,
}

fn hash(value: &[u8]) -> Vec<u8> {
    digest::digest(&digest::SHA256, value).as_ref().to_vec()
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        Self::prepare(Connection::open(path)?)
    }

    pub fn in_memory() -> Result<Self> {
        Self::prepare(Connection::open_in_memory()?)
    }

    fn prepare(mut conn: Connection) -> Result<Self> {
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "foreign_keys", true)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS accounts (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               email TEXT NOT NULL UNIQUE,
               auth_hash BLOB NOT NULL,
               kdf_version INTEGER NOT NULL,
               wrapped TEXT NOT NULL,
               created_at INTEGER NOT NULL
             ) STRICT;
             CREATE TABLE IF NOT EXISTS devices (
               account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
               id TEXT NOT NULL,
               name TEXT NOT NULL,
               token_hash BLOB NOT NULL UNIQUE,
               created_at INTEGER NOT NULL,
               last_seen_at INTEGER NOT NULL,
               PRIMARY KEY (account_id, id)
             ) STRICT;
             CREATE TABLE IF NOT EXISTS records (
               account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
               record_id TEXT NOT NULL,
               revision INTEGER NOT NULL,
               sealed BLOB NOT NULL,
               seq INTEGER NOT NULL,
               PRIMARY KEY (account_id, record_id),
               UNIQUE (account_id, seq)
             ) STRICT;
             CREATE TABLE IF NOT EXISTS email_codes (
               email TEXT NOT NULL,
               purpose TEXT NOT NULL,
               code_hash BLOB NOT NULL,
               expires_at INTEGER NOT NULL,
               attempts INTEGER NOT NULL DEFAULT 0,
               PRIMARY KEY (email, purpose)
             ) STRICT;
             CREATE TRIGGER IF NOT EXISTS clear_account_codes
             AFTER DELETE ON accounts BEGIN
               DELETE FROM email_codes WHERE email = OLD.email;
             END;
             CREATE TRIGGER IF NOT EXISTS clear_reset_code
             AFTER UPDATE OF auth_hash ON accounts BEGIN
               DELETE FROM email_codes WHERE email = OLD.email AND purpose = 'reset';
             END;",
        )?;
        if !tx.column_exists(None, "records", "stream")? {
            tx.execute_batch("ALTER TABLE records ADD COLUMN stream TEXT NOT NULL DEFAULT '';")?;
        }
        if !tx.column_exists(None, "accounts", "sealed_bytes")? {
            tx.execute_batch(
                "ALTER TABLE accounts ADD COLUMN sealed_bytes INTEGER NOT NULL DEFAULT 0;
                 UPDATE accounts SET sealed_bytes = (
                   SELECT COALESCE(SUM(length(sealed)), 0)
                   FROM records WHERE account_id = accounts.id
                 );
                 CREATE TRIGGER records_insert_bytes AFTER INSERT ON records BEGIN
                   UPDATE accounts SET sealed_bytes = sealed_bytes + length(NEW.sealed)
                   WHERE id = NEW.account_id;
                 END;
                 CREATE TRIGGER records_update_bytes AFTER UPDATE OF sealed ON records
                 WHEN length(NEW.sealed) != length(OLD.sealed) BEGIN
                   UPDATE accounts SET sealed_bytes = sealed_bytes + length(NEW.sealed) - length(OLD.sealed)
                   WHERE id = NEW.account_id;
                 END;",
            )?;
        }
        tx.commit()?;
        Ok(Self { conn })
    }

    fn write(&mut self) -> Result<Transaction<'_>> {
        Ok(self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?)
    }

    pub fn account_exists(&self, email: &str) -> Result<bool> {
        Ok(self.conn.query_row(
            "SELECT EXISTS (SELECT 1 FROM accounts WHERE email = ?)",
            [email],
            |row| row.get(0),
        )?)
    }

    pub fn put_code(&mut self, email: &str, purpose: Purpose, code: &str, now: i64) -> Result<()> {
        let tx = self.write()?;
        tx.execute("DELETE FROM email_codes WHERE expires_at <= ?", [now])?;
        tx.execute(
            "INSERT OR REPLACE INTO email_codes (email, purpose, code_hash, expires_at)
             VALUES (?, ?, ?, ?)",
            params![
                email,
                purpose.as_str(),
                hash(code.as_bytes()),
                now + CODE_TTL_SECONDS
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Spends one attempt, and the code itself when it matches.
    pub fn take_code(
        &mut self,
        email: &str,
        purpose: Purpose,
        code: &str,
        now: i64,
    ) -> Result<bool> {
        let tx = self.write()?;
        let expected: Option<Vec<u8>> = tx
            .query_row(
                "UPDATE email_codes SET attempts = attempts + 1
                 WHERE email = ? AND purpose = ? AND expires_at > ? AND attempts < ?
                 RETURNING code_hash",
                params![email, purpose.as_str(), now, CODE_ATTEMPTS],
                |row| row.get(0),
            )
            .optional()?;
        let matches = expected.is_some_and(|value| value == hash(code.as_bytes()));
        if matches {
            tx.execute(
                "DELETE FROM email_codes WHERE email = ? AND purpose = ?",
                params![email, purpose.as_str()],
            )?;
        }
        tx.commit()?;
        Ok(matches)
    }

    /// `false` when the email already has an account.
    pub fn register(
        &mut self,
        email: &str,
        secret: &Secret,
        device: &NewDevice,
        now: i64,
    ) -> Result<bool> {
        let tx = self.write()?;
        let created = tx.execute(
            "INSERT INTO accounts (email, auth_hash, kdf_version, wrapped, created_at)
             VALUES (?, ?, ?, ?, ?) ON CONFLICT (email) DO NOTHING",
            params![
                email,
                hash(secret.auth_key),
                secret.kdf_version,
                secret.wrapped,
                now
            ],
        )?;
        if created == 0 {
            return Ok(false);
        }
        let account_id = tx.last_insert_rowid();
        insert_device(&tx, account_id, device, now)?;
        tx.commit()?;
        Ok(true)
    }

    pub fn login(&self, email: &str, auth_key: &[u8]) -> Result<Option<Login>> {
        Ok(self
            .conn
            .query_row(
                "SELECT id, kdf_version, wrapped FROM accounts WHERE email = ? AND auth_hash = ?",
                params![email, hash(auth_key)],
                |row| {
                    Ok(Login {
                        account_id: row.get(0)?,
                        kdf_version: row.get(1)?,
                        wrapped: row.get(2)?,
                    })
                },
            )
            .optional()?)
    }

    pub fn add_device(
        &mut self,
        account_id: i64,
        device: &NewDevice,
        now: i64,
    ) -> Result<AddDevice> {
        let tx = self.write()?;
        let others: i64 = tx.query_row(
            "SELECT COUNT(*) FROM devices WHERE account_id = ? AND id != ?",
            params![account_id, device.id],
            |row| row.get(0),
        )?;
        if others >= MAX_DEVICES {
            return Ok(AddDevice::TooMany);
        }
        insert_device(&tx, account_id, device, now)?;
        tx.commit()?;
        Ok(AddDevice::Added)
    }

    pub fn authenticate(&self, token: &str, now: i64) -> Result<Option<Session>> {
        let token_hash = hash(token.as_bytes());
        let found = self
            .conn
            .query_row(
                "SELECT account_id, id, last_seen_at FROM devices WHERE token_hash = ?",
                [&token_hash],
                |row| {
                    let session = Session {
                        account_id: row.get(0)?,
                        device_id: row.get(1)?,
                    };
                    Ok((session, row.get::<_, i64>(2)?))
                },
            )
            .optional()?;
        let Some((session, last_seen)) = found else {
            return Ok(None);
        };
        if now - last_seen >= LAST_SEEN_STEP_SECONDS {
            self.conn.execute(
                "UPDATE devices SET last_seen_at = ? WHERE token_hash = ?",
                params![now, token_hash],
            )?;
        }
        Ok(Some(session))
    }

    pub(crate) fn sync(
        &mut self,
        account_id: i64,
        cursor: i64,
        records: &[Record],
        streams: &[String],
    ) -> Result<SyncResult> {
        let tx = self.write()?;
        let latest: i64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM records WHERE account_id = ?",
            [account_id],
            |row| row.get(0),
        )?;
        if !(0..=latest).contains(&cursor) {
            return Ok(SyncResult::InvalidCursor);
        }
        let mut seq = latest;
        if !records.is_empty() {
            let mut upsert = tx.prepare_cached(
                "INSERT INTO records (account_id, record_id, revision, sealed, seq, stream)
                 VALUES (?, ?, ?, ?, ?, ?)
                 ON CONFLICT (account_id, record_id) DO UPDATE SET
                   revision = excluded.revision, sealed = excluded.sealed, seq = excluded.seq,
                   stream = excluded.stream
                 WHERE excluded.revision > records.revision",
            )?;
            for record in records {
                let changed = upsert.execute(params![
                    account_id,
                    record.record_id,
                    record.revision,
                    record.sealed,
                    seq + 1,
                    record.stream
                ])?;
                seq += changed as i64;
            }
        }
        if seq != latest {
            let bytes: i64 = tx.query_row(
                "SELECT sealed_bytes FROM accounts WHERE id = ?",
                [account_id],
                |row| row.get(0),
            )?;
            if bytes > MAX_ACCOUNT_BYTES {
                return Ok(SyncResult::QuotaExceeded);
            }
        }
        let page = sync_page(&tx, account_id, cursor, streams)?;
        tx.commit()?;
        Ok(page)
    }

    pub fn devices(&self, account_id: i64) -> Result<Vec<Device>> {
        let mut statement = self.conn.prepare(
            "SELECT id, name, created_at, last_seen_at FROM devices
             WHERE account_id = ? ORDER BY created_at, id",
        )?;
        let rows = statement.query_map([account_id], |row| {
            Ok(Device {
                id: row.get(0)?,
                name: row.get(1)?,
                created_at: row.get(2)?,
                last_seen_at: row.get(3)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn remove_device(&self, account_id: i64, device_id: &str) -> Result<()> {
        self.conn.execute(
            "DELETE FROM devices WHERE account_id = ? AND id = ?",
            params![account_id, device_id],
        )?;
        Ok(())
    }

    /// Replaces the password from a signed-in device and signs out the others.
    /// `current` is the old password's key; `None` means an email code proved it.
    pub fn change_password(
        &mut self,
        session: &Session,
        current: Option<&[u8]>,
        secret: &Secret,
    ) -> Result<bool> {
        let tx = self.write()?;
        let changed = tx.execute(
            "UPDATE accounts SET auth_hash = ?1, kdf_version = ?2, wrapped = ?3
             WHERE id = ?4 AND (?5 IS NULL OR auth_hash = ?5)",
            params![
                hash(secret.auth_key),
                secret.kdf_version,
                secret.wrapped,
                session.account_id,
                current.map(hash)
            ],
        )?;
        if changed == 0 {
            return Ok(false);
        }
        tx.execute(
            "DELETE FROM devices WHERE account_id = ? AND id != ?",
            params![session.account_id, session.device_id],
        )?;
        tx.commit()?;
        Ok(true)
    }

    /// Starts the account over: the old wrapped key is gone, so nothing the
    /// account stored can be read again.
    pub fn erase_and_reset(
        &mut self,
        email: &str,
        secret: &Secret,
        device: &NewDevice,
        now: i64,
    ) -> Result<bool> {
        let tx = self.write()?;
        // Deleting the row cascades to everything the account owns.
        if tx.execute("DELETE FROM accounts WHERE email = ?", [email])? == 0 {
            return Ok(false);
        }
        tx.execute(
            "INSERT INTO accounts (email, auth_hash, kdf_version, wrapped, created_at)
             VALUES (?, ?, ?, ?, ?)",
            params![
                email,
                hash(secret.auth_key),
                secret.kdf_version,
                secret.wrapped,
                now
            ],
        )?;
        let account_id = tx.last_insert_rowid();
        insert_device(&tx, account_id, device, now)?;
        tx.commit()?;
        Ok(true)
    }

    pub fn email(&self, account_id: i64) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row(
                "SELECT email FROM accounts WHERE id = ?",
                [account_id],
                |row| row.get(0),
            )
            .optional()?)
    }

    pub fn delete_account(&self, account_id: i64, auth_key: &[u8]) -> Result<bool> {
        Ok(self.conn.execute(
            "DELETE FROM accounts WHERE id = ? AND auth_hash = ?",
            params![account_id, hash(auth_key)],
        )? > 0)
    }
}

fn sync_page(
    tx: &Transaction<'_>,
    account_id: i64,
    mut cursor: i64,
    streams: &[String],
) -> Result<SyncResult> {
    let mut statement = tx.prepare_cached(
        "SELECT seq, record_id, revision, sealed, stream FROM records
         WHERE account_id = ? AND seq > ?
           AND (stream = '' OR stream IN (SELECT value FROM json_each(?)))
         ORDER BY seq LIMIT ?",
    )?;
    // Look ahead one visible row. A filtered tail must not produce an empty
    // page that advances the cursor or tells a legacy client to keep pulling.
    let mut rows = statement.query(params![
        account_id,
        cursor,
        serde_json::to_string(streams)?,
        MAX_SYNC_RECORDS as i64 + 1
    ])?;
    let mut has_more = false;
    let mut records = Vec::new();
    let mut bytes = 0;
    while let Some(row) = rows.next()? {
        let sealed: Vec<u8> = row.get(3)?;
        bytes += sealed.len();
        if records.len() == MAX_SYNC_RECORDS || bytes > MAX_PAGE_BYTES {
            has_more = true;
            break;
        }
        cursor = row.get(0)?;
        records.push(Record {
            stream: row.get(4)?,
            record_id: row.get(1)?,
            revision: row.get(2)?,
            sealed,
        });
    }
    Ok(SyncResult::Page {
        cursor,
        records,
        has_more,
    })
}

fn insert_device(
    tx: &Transaction<'_>,
    account_id: i64,
    device: &NewDevice,
    now: i64,
) -> Result<()> {
    tx.execute(
        "INSERT OR REPLACE INTO devices (account_id, id, name, token_hash, created_at, last_seen_at)
         VALUES (?, ?, ?, ?, ?, ?)",
        params![
            account_id,
            device.id,
            device.name,
            hash(device.token.as_bytes()),
            now,
            now
        ],
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const EMAIL: &str = "me@example.test";

    fn secret(key: &[u8]) -> Secret<'_> {
        Secret {
            auth_key: key,
            kdf_version: 1,
            wrapped: "wrapped",
        }
    }

    fn device<'a>(id: &'a str, token: &'a str) -> NewDevice<'a> {
        NewDevice {
            id,
            name: "Mac",
            token,
        }
    }

    #[test]
    fn code_expires_and_works_once() {
        let mut store = Store::in_memory().unwrap();
        store
            .put_code(EMAIL, Purpose::Register, "123456", 0)
            .unwrap();
        assert!(!store.take_code(EMAIL, Purpose::Reset, "123456", 1).unwrap());
        assert!(!store
            .take_code(EMAIL, Purpose::Register, "123456", CODE_TTL_SECONDS)
            .unwrap());
        assert!(store
            .take_code(EMAIL, Purpose::Register, "123456", CODE_TTL_SECONDS - 1)
            .unwrap());
        assert!(!store
            .take_code(EMAIL, Purpose::Register, "123456", 1)
            .unwrap());
    }

    #[test]
    fn right_code_is_refused_after_too_many_guesses() {
        let mut store = Store::in_memory().unwrap();
        store
            .put_code(EMAIL, Purpose::Register, "123456", 0)
            .unwrap();
        for _ in 0..CODE_ATTEMPTS {
            assert!(!store
                .take_code(EMAIL, Purpose::Register, "000000", 1)
                .unwrap());
        }
        assert!(!store
            .take_code(EMAIL, Purpose::Register, "123456", 1)
            .unwrap());
    }

    #[test]
    fn device_limit_ignores_a_device_that_signs_in_again() {
        let mut store = Store::in_memory().unwrap();
        store
            .register(EMAIL, &secret(b"key"), &device("d0", "t0"), 0)
            .unwrap();
        let account = store.login(EMAIL, b"key").unwrap().unwrap().account_id;
        for n in 1..MAX_DEVICES {
            let (id, token) = (format!("d{n}"), format!("t{n}"));
            let added = store.add_device(account, &device(&id, &token), 0).unwrap();
            assert_eq!(added, AddDevice::Added);
        }
        assert_eq!(
            store.add_device(account, &device("new", "x"), 0).unwrap(),
            AddDevice::TooMany
        );
        assert_eq!(
            store
                .add_device(account, &device("d1", "again"), 0)
                .unwrap(),
            AddDevice::Added
        );
        assert!(store.authenticate("t1", 0).unwrap().is_none());
        assert!(store.authenticate("again", 0).unwrap().is_some());
    }

    #[test]
    fn opening_a_legacy_database_counts_existing_records_per_account() -> Result<()> {
        let conn = Connection::open_in_memory()?;
        conn.execute_batch(
            "CREATE TABLE accounts (
               id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL UNIQUE,
               auth_hash BLOB NOT NULL, kdf_version INTEGER NOT NULL,
               wrapped TEXT NOT NULL, created_at INTEGER NOT NULL
             ) STRICT;
             CREATE TABLE records (
               account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
               record_id TEXT NOT NULL, revision INTEGER NOT NULL, sealed BLOB NOT NULL,
               seq INTEGER NOT NULL, PRIMARY KEY (account_id, record_id), UNIQUE (account_id, seq)
             ) STRICT;
             INSERT INTO accounts VALUES (1, 'a@example.test', x'01', 1, 'a', 0),
                                         (2, 'b@example.test', x'02', 1, 'b', 0);
             WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM ids WHERE i < 320)
             INSERT INTO records SELECT 1, printf('%064x', i), 1, zeroblob(65536), i FROM ids;",
        )?;
        let store = Store::prepare(conn)?;
        let mut store = Store::prepare(store.conn)?;
        let SyncResult::Page {
            records,
            cursor,
            has_more,
        } = store.sync(1, 0, &[], &[])?
        else {
            panic!("expected legacy records");
        };
        assert_eq!(cursor, 12);
        assert!(has_more);
        assert!(records.iter().all(|record| record.stream.is_empty()));
        let upload = [Record {
            stream: "sessions".to_owned(),
            record_id: "0".repeat(64),
            revision: 1,
            sealed: vec![1; 28],
        }];
        assert!(matches!(
            store.sync(1, 320, &upload, &[])?,
            SyncResult::QuotaExceeded
        ));
        assert!(matches!(
            store.sync(2, 0, &upload, &["sessions".to_owned()])?,
            SyncResult::Page { cursor: 1, .. }
        ));
        let bytes: i64 = store.conn.query_row(
            "SELECT sealed_bytes FROM accounts WHERE id = 1",
            [],
            |row| row.get(0),
        )?;
        assert_eq!(bytes, MAX_ACCOUNT_BYTES);
        Ok(())
    }

    #[test]
    fn rollback_keeps_only_legacy_records_and_their_bytes() -> Result<()> {
        let mut store = Store::in_memory()?;
        store.register(EMAIL, &secret(b"key"), &device("d", "t"), 0)?;
        let account = store.login(EMAIL, b"key")?.unwrap().account_id;
        store.register("b@example.test", &secret(b"key"), &device("b", "u"), 0)?;
        let other = store.login("b@example.test", b"key")?.unwrap().account_id;
        let records =
            [("usage", ""), ("slot", "sessions"), ("live", "")].map(|(id, stream)| Record {
                stream: stream.to_owned(),
                record_id: id.to_owned(),
                revision: 1,
                sealed: vec![1; 28],
            });
        store.sync(account, 0, &records[..2], &[])?;
        store.sync(other, 0, &records, &[])?;

        let (_, section) = include_str!("../DEPLOY.md")
            .split_once("### Roll back to a server without stream support")
            .unwrap();
        let (_, block) = section.split_once("```sql").unwrap();
        let (rollback, _) = block.split_once("```").unwrap();
        store.conn.execute_batch(rollback)?;
        let mut legacy = store.conn.prepare(
            "SELECT seq, record_id, revision, sealed FROM records
             WHERE account_id = ? AND seq > ? ORDER BY seq LIMIT ?",
        )?;
        for (id, old_cursor, expected) in [
            (account, 2, &["usage"][..]),
            (other, 3, &["usage", "live"][..]),
        ] {
            let ids = legacy
                .query_map([id, 0, MAX_SYNC_RECORDS as i64], |row| {
                    row.get::<_, String>(1)
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            assert_eq!(ids, expected);
            let bytes: i64 = store.conn.query_row(
                "SELECT sealed_bytes FROM accounts WHERE id = ?",
                [id],
                |row| row.get(0),
            )?;
            assert_eq!(bytes, 28 * expected.len() as i64);

            // Another device writes through the old server before the offline client reconnects.
            let latest: i64 = store.conn.query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM records WHERE account_id = ?",
                [id],
                |row| row.get(0),
            )?;
            assert_eq!(latest, old_cursor);
            store.conn.execute(
                "INSERT INTO records (account_id, record_id, revision, sealed, seq)
                 VALUES (?, 'usage', 2, zeroblob(28), ?)
                 ON CONFLICT (account_id, record_id) DO UPDATE SET
                   revision = excluded.revision, sealed = excluded.sealed, seq = excluded.seq
                 WHERE excluded.revision > records.revision",
                [id, latest + 1],
            )?;
            let update = legacy.query_row([id, old_cursor, MAX_SYNC_RECORDS as i64], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
            })?;
            assert_eq!(update, (old_cursor + 1, "usage".to_owned()));
        }

        // A tagged-only account has no legacy record to carry its cursor.
        store.conn.execute(
            "UPDATE records SET stream = 'sessions' WHERE account_id = ?",
            [account],
        )?;
        let error = store.conn.execute_batch(rollback).unwrap_err();
        assert_eq!(
            error.sqlite_error_code(),
            Some(rusqlite::ErrorCode::ConstraintViolation)
        );
        store.conn.execute_batch("ROLLBACK;")?;
        Ok(())
    }

    #[test]
    fn data_survives_reopening_the_file() {
        let path = std::env::temp_dir().join(format!("elink-cloud-{}.db", std::process::id()));
        Store::open(&path)
            .unwrap()
            .register(EMAIL, &secret(b"key"), &device("d", "t"), 0)
            .unwrap();
        let store = Store::open(&path).unwrap();
        assert!(store.login(EMAIL, b"key").unwrap().is_some());
        assert!(store.authenticate("t", 0).unwrap().is_some());
        drop(store);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }
}
