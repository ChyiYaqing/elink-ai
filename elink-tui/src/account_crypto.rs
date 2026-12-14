//! Keys and encryption for the cloud account.
//!
//! `mac-app/Sources/ElinkAIBridge/AccountCrypto.swift` must produce the same
//! bytes. `fixtures/account-crypto-v1.json` holds both to one set of vectors.

use std::num::NonZeroU32;

use anyhow::{anyhow, bail, Result};
use base64::prelude::*;
use ring::rand::{SecureRandom, SystemRandom};
use ring::{aead, digest, hkdf, hmac, pbkdf2};
use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

pub const KDF_VERSION: u32 = 1;
const ITERATIONS: u32 = 600_000;
const SALT: &[u8] = b"elink-ai-account-v1";
const WRAP_AAD: &[u8] = b"wrapped-key-v1";
const NONCE_BYTES: usize = 12;

type Key = [u8; 32];

/// The email is part of the key salt, so every client must normalize it alike.
pub fn normalize_email(value: &str) -> Option<String> {
    let email = value.trim().to_ascii_lowercase();
    let (user, host) = email.split_once('@')?;
    let valid = (3..=254).contains(&email.len())
        && email.bytes().all(|byte| byte.is_ascii_graphic())
        && !user.is_empty()
        && !host.is_empty()
        && !host.contains('@');
    valid.then_some(email)
}

pub struct PasswordKeys {
    auth: Key,
    wrap: Key,
}

impl PasswordKeys {
    /// Deliberately slow; call it off the UI thread.
    pub fn derive(email: &str, password: &str) -> Result<Self> {
        let email = normalize_email(email).ok_or_else(|| anyhow!("invalid email address"))?;
        let salt = digest::digest(&digest::SHA256, &[SALT, b"\0", email.as_bytes()].concat());
        // Keyboards differ in how they compose accents, so hash one form.
        let password: String = password.nfkc().collect();
        let mut master = [0u8; 32];
        pbkdf2::derive(
            pbkdf2::PBKDF2_HMAC_SHA256,
            NonZeroU32::new(ITERATIONS).expect("non-zero"),
            salt.as_ref(),
            password.as_bytes(),
            &mut master,
        );
        Ok(Self {
            auth: subkey(&master, "auth"),
            wrap: subkey(&master, "wrap"),
        })
    }

    /// Sent to the server to prove the password.
    pub fn auth_key(&self) -> String {
        BASE64_STANDARD.encode(self.auth)
    }

    pub fn wrap(&self, secret: &AccountSecret) -> Result<String> {
        seal(&self.wrap, WRAP_AAD, &serde_json::to_vec(secret)?)
    }

    pub fn unwrap(&self, wrapped: &str) -> Result<AccountSecret> {
        let secret: AccountSecret = serde_json::from_slice(&open(&self.wrap, WRAP_AAD, wrapped)?)?;
        secret.key()?;
        Ok(secret)
    }
}

/// Shared by every machine on the account and never sent in the clear.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountSecret {
    /// Base64 of 32 random bytes.
    pub account_key: String,
    /// All machines bucket days in this zone, so their totals add up.
    pub timezone: String,
}

impl AccountSecret {
    pub fn generate(timezone: String) -> Result<Self> {
        Ok(Self {
            account_key: BASE64_STANDARD.encode(random::<32>()?),
            timezone,
        })
    }

    fn key(&self) -> Result<Key> {
        BASE64_STANDARD
            .decode(&self.account_key)
            .ok()
            .and_then(|key| key.try_into().ok())
            .ok_or_else(|| anyhow!("invalid account key"))
    }
}

/// What a record describes. Only its keyed hash leaves this machine.
pub enum RecordKind<'a> {
    Usage {
        node: &'a str,
        day: &'a str,
        provider: &'a str,
    },
    Live {
        node: &'a str,
    },
}

pub struct RecordCipher {
    id: hmac::Key,
    data: Key,
}

impl RecordCipher {
    pub fn new(secret: &AccountSecret) -> Result<Self> {
        let key = secret.key()?;
        Ok(Self {
            id: hmac::Key::new(hmac::HMAC_SHA256, &subkey(&key, "record-id")),
            data: subkey(&key, "record"),
        })
    }

    pub fn record_id(&self, kind: &RecordKind) -> String {
        let name = match kind {
            RecordKind::Usage {
                node,
                day,
                provider,
            } => ["usage", node, day, provider].join("\0"),
            RecordKind::Live { node } => ["live", node].join("\0"),
        };
        hmac::sign(&self.id, name.as_bytes())
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }

    /// Binds the ID and revision, so the server cannot swap or relabel records.
    pub fn seal(&self, record_id: &str, revision: i64, plaintext: &[u8]) -> Result<String> {
        seal(&self.data, &record_aad(record_id, revision), plaintext)
    }

    pub fn open(&self, record_id: &str, revision: i64, sealed: &str) -> Result<Vec<u8>> {
        open(&self.data, &record_aad(record_id, revision), sealed)
    }
}

fn record_aad(record_id: &str, revision: i64) -> Vec<u8> {
    format!("record-v1\0{record_id}\0{revision}").into_bytes()
}

fn subkey(input: &Key, purpose: &str) -> Key {
    struct Length;
    impl hkdf::KeyType for Length {
        fn len(&self) -> usize {
            32
        }
    }
    let mut key = [0u8; 32];
    hkdf::Salt::new(hkdf::HKDF_SHA256, SALT)
        .extract(input)
        .expand(&[purpose.as_bytes()], Length)
        .and_then(|okm| okm.fill(&mut key))
        .expect("32 bytes is a valid HKDF length");
    key
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0u8; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| anyhow!("secure random generator failed"))?;
    Ok(bytes)
}

fn cipher(key: &Key) -> aead::LessSafeKey {
    let key = aead::UnboundKey::new(&aead::AES_256_GCM, key).expect("32-byte key");
    aead::LessSafeKey::new(key)
}

/// Base64 of nonce, ciphertext and tag: CryptoKit's `combined` layout.
fn seal(key: &Key, aad: &[u8], plaintext: &[u8]) -> Result<String> {
    let nonce = random::<NONCE_BYTES>()?;
    let mut data = plaintext.to_vec();
    cipher(key)
        .seal_in_place_append_tag(
            aead::Nonce::assume_unique_for_key(nonce),
            aead::Aad::from(aad),
            &mut data,
        )
        .map_err(|_| anyhow!("encryption failed"))?;
    Ok(BASE64_STANDARD.encode([&nonce[..], &data].concat()))
}

fn open(key: &Key, aad: &[u8], sealed: &str) -> Result<Vec<u8>> {
    let mut data = BASE64_STANDARD.decode(sealed)?;
    if data.len() < NONCE_BYTES {
        bail!("encrypted data is too short");
    }
    let (nonce, data) = data.split_at_mut(NONCE_BYTES);
    let nonce = aead::Nonce::try_assume_unique_for_key(nonce).expect("checked length");
    cipher(key)
        .open_in_place(nonce, aead::Aad::from(aad), data)
        .map(|plaintext| plaintext.to_vec())
        .map_err(|_| anyhow!("wrong key or modified data"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Vectors {
        email: String,
        password: String,
        password_decomposed: String,
        auth_key: String,
        account_key: String,
        timezone: String,
        wrapped: String,
        usage: Record,
        live: Record,
    }

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Record {
        node: String,
        #[serde(default)]
        day: String,
        #[serde(default)]
        provider: String,
        record_id: String,
        revision: i64,
        plaintext: String,
        sealed: String,
    }

    fn vectors() -> Vectors {
        let json = include_str!("../../fixtures/account-crypto-v1.json");
        serde_json::from_str(json).unwrap()
    }

    fn check(cipher: &RecordCipher, kind: RecordKind, record: &Record) {
        let id = cipher.record_id(&kind);
        assert_eq!(id, record.record_id);
        let plaintext = cipher.open(&id, record.revision, &record.sealed).unwrap();
        assert_eq!(plaintext, record.plaintext.as_bytes());
    }

    #[test]
    fn matches_the_vectors_shared_with_swift() {
        let v = vectors();
        let keys = PasswordKeys::derive(&v.email, &v.password).unwrap();
        assert_eq!(keys.auth_key(), v.auth_key);
        let again = PasswordKeys::derive(&v.email.to_uppercase(), &v.password_decomposed).unwrap();
        assert_eq!(again.auth_key(), v.auth_key);

        let secret = keys.unwrap(&v.wrapped).unwrap();
        assert_eq!(secret.account_key, v.account_key);
        assert_eq!(secret.timezone, v.timezone);
        let own = keys.wrap(&secret).unwrap();
        assert!(keys.unwrap(&own).unwrap() == secret);
        let cipher = RecordCipher::new(&secret).unwrap();
        let usage = RecordKind::Usage {
            node: &v.usage.node,
            day: &v.usage.day,
            provider: &v.usage.provider,
        };
        check(&cipher, usage, &v.usage);
        check(&cipher, RecordKind::Live { node: &v.live.node }, &v.live);
    }

    #[test]
    fn rejects_the_wrong_password_and_relabelled_records() {
        let v = vectors();
        let wrong = PasswordKeys::derive(&v.email, "not the password").unwrap();
        assert!(wrong.unwrap(&v.wrapped).is_err());

        let cipher = RecordCipher::new(&AccountSecret::generate("UTC".into()).unwrap()).unwrap();
        let sealed = cipher.seal("a", 1, b"data").unwrap();
        assert_eq!(cipher.open("a", 1, &sealed).unwrap(), b"data");
        assert!(cipher.open("b", 1, &sealed).is_err());
        assert!(cipher.open("a", 2, &sealed).is_err());
        assert!(cipher.open("a", 1, "AAAA").is_err());
        assert_ne!(cipher.seal("a", 1, b"data").unwrap(), sealed);
    }
}
