use std::collections::HashSet;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use axum::extract::rejection::JsonRejection;
use axum::extract::{ConnectInfo, DefaultBodyLimit, FromRequest, FromRequestParts, Path, State};
use axum::http::{header, request::Parts, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::Router;
use base64::prelude::*;
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::limit::{source_key, Limiter};
use crate::mail::{Mail, Mailer};
use crate::store::{
    AddDevice, NewDevice, Purpose, Record, Secret, Session, Store, SyncResult, MAX_SYNC_RECORDS,
};

const MAX_BODY_BYTES: usize = 16 * 1024;
const MAX_SYNC_BODY_BYTES: usize = 1024 * 1024;
const MAX_SEALED_BYTES: usize = 64 * 1024;
const MAX_WRAPPED_BYTES: usize = 4 * 1024;
const KDF_VERSION: u32 = 1;

pub enum Registration {
    Open,
    Gmail,
    Only(HashSet<String>),
}

impl Registration {
    /// `open`, `gmail`, or a comma-separated list of addresses.
    pub fn parse(value: &str) -> Option<Self> {
        match value.trim() {
            "open" => Some(Self::Open),
            "gmail" => Some(Self::Gmail),
            list => list
                .split(',')
                .map(normalize_email)
                .collect::<Option<_>>()
                .map(Self::Only),
        }
    }

    fn allows(&self, email: &str) -> bool {
        match self {
            Self::Open => true,
            Self::Gmail => email.ends_with("@gmail.com"),
            Self::Only(emails) => emails.contains(email),
        }
    }
}

pub struct App {
    store: Mutex<Store>,
    mailer: Mailer,
    registration: Registration,
    limiter: Limiter,
}

impl App {
    pub fn new(store: Store, mailer: Mailer, registration: Registration) -> Arc<Self> {
        Arc::new(Self {
            store: Mutex::new(store),
            mailer,
            registration,
            limiter: Limiter::default(),
        })
    }

    fn store(&self) -> MutexGuard<'_, Store> {
        self.store.lock().expect("store lock")
    }

    fn limit(&self, key: String, max: u32, window: i64) -> Result<(), ApiError> {
        if self.limiter.allow(key, max, window, now()) {
            Ok(())
        } else {
            Err(ApiError::TooMany)
        }
    }
}

pub fn router(app: Arc<App>) -> Router {
    let sync_route = post(sync).layer(DefaultBodyLimit::max(MAX_SYNC_BODY_BYTES));
    Router::new()
        .route("/v1/health", get(|| async { "ok" }))
        .route("/v1/codes", post(send_code))
        .route("/v1/register", post(register))
        .route("/v1/login", post(login))
        .route("/v1/password", post(change_password))
        .route("/v1/reset", post(reset))
        .route("/v1/devices", get(devices))
        .route("/v1/devices/{id}", delete(remove_device))
        .route("/v1/account", delete(delete_account))
        .layer(DefaultBodyLimit::max(MAX_BODY_BYTES))
        .route("/v1/sync", sync_route.clone())
        // Tagged writes fail closed if routed to an older server after negotiation.
        .route("/v1/sync/streams", sync_route)
        .with_state(app)
}

#[derive(Debug)]
pub enum ApiError {
    Invalid(&'static str),
    Unauthorized,
    InvalidCode,
    TooManyDevices,
    QuotaExceeded,
    TooMany,
    Internal(anyhow::Error),
}

impl<E: Into<anyhow::Error>> From<E> for ApiError {
    fn from(error: E) -> Self {
        Self::Internal(error.into())
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, code) = match self {
            Self::Invalid(field) => {
                let body = json!({"error": "invalid_request", "field": field});
                return (StatusCode::BAD_REQUEST, axum::Json(body)).into_response();
            }
            Self::Unauthorized => (StatusCode::UNAUTHORIZED, "unauthorized"),
            Self::InvalidCode => (StatusCode::FORBIDDEN, "invalid_code"),
            Self::TooManyDevices => (StatusCode::CONFLICT, "too_many_devices"),
            Self::QuotaExceeded => (StatusCode::PAYLOAD_TOO_LARGE, "quota_exceeded"),
            Self::TooMany => (StatusCode::TOO_MANY_REQUESTS, "rate_limited"),
            Self::Internal(error) => {
                eprintln!("internal error: {error:#}");
                (StatusCode::INTERNAL_SERVER_ERROR, "internal")
            }
        };
        (status, axum::Json(json!({"error": code}))).into_response()
    }
}

/// Like `axum::Json`, but a bad body gets the same error shape as the rest.
struct Body<T>(T);

impl<T, S> FromRequest<S> for Body<T>
where
    axum::Json<T>: FromRequest<S, Rejection = JsonRejection>,
    S: Send + Sync,
{
    type Rejection = ApiError;

    async fn from_request(
        request: axum::extract::Request,
        state: &S,
    ) -> Result<Self, Self::Rejection> {
        match axum::Json::<T>::from_request(request, state).await {
            Ok(axum::Json(value)) => Ok(Self(value)),
            Err(_) => Err(ApiError::Invalid("body")),
        }
    }
}

fn authenticate(store: &Store, headers: &HeaderMap) -> Result<Session, ApiError> {
    let token = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .ok_or(ApiError::Unauthorized)?;
    store
        .authenticate(token, now())?
        .ok_or(ApiError::Unauthorized)
}

/// The caller's address for rate limits. The reverse proxy appends the address
/// it saw, so only the last entry is trustworthy. The server must not be
/// reachable except through that proxy.
struct Source(String);

impl<S: Send + Sync> FromRequestParts<S> for Source {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, _: &S) -> Result<Self, Self::Rejection> {
        let forwarded = parts
            .headers
            .get_all("x-forwarded-for")
            .iter()
            .next_back()
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.rsplit(',').next())
            .and_then(|value| value.trim().parse::<IpAddr>().ok());
        let peer = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|info| info.0.ip());
        Ok(Self(
            forwarded
                .or(peer)
                .map_or_else(|| "unknown".into(), source_key),
        ))
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs() as i64)
}

fn random<const N: usize>() -> anyhow::Result<[u8; N]> {
    let mut bytes = [0u8; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| anyhow::anyhow!("secure random generator failed"))?;
    Ok(bytes)
}

fn new_token() -> anyhow::Result<String> {
    Ok(BASE64_URL_SAFE_NO_PAD.encode(random::<32>()?))
}

fn new_code() -> anyhow::Result<String> {
    // 2^64 is so much larger than 10^6 that the modulo bias is negligible.
    Ok(format!("{:06}", u64::from_le_bytes(random()?) % 1_000_000))
}

/// Clients salt their keys with this exact form, so it must match theirs.
fn normalize_email(value: &str) -> Option<String> {
    let email = value.trim().to_ascii_lowercase();
    let (user, host) = email.split_once('@')?;
    let valid = (3..=254).contains(&email.len())
        && email.bytes().all(|byte| byte.is_ascii_graphic())
        && !user.is_empty()
        && !host.is_empty()
        && !host.contains('@');
    valid.then_some(email)
}

fn parse_email(value: &str) -> Result<String, ApiError> {
    normalize_email(value).ok_or(ApiError::Invalid("email"))
}

fn parse_auth_key(value: &str) -> Result<Vec<u8>, ApiError> {
    BASE64_STANDARD
        .decode(value)
        .ok()
        .filter(|key| key.len() == 32)
        .ok_or(ApiError::Invalid("auth_key"))
}

#[derive(Deserialize)]
struct SecretBody {
    auth_key: String,
    kdf_version: u32,
    wrapped: String,
}

impl SecretBody {
    fn parse(&self) -> Result<(Vec<u8>, u32, &str), ApiError> {
        if self.kdf_version != KDF_VERSION {
            return Err(ApiError::Invalid("kdf_version"));
        }
        if self.wrapped.is_empty() || self.wrapped.len() > MAX_WRAPPED_BYTES {
            return Err(ApiError::Invalid("wrapped"));
        }
        Ok((
            parse_auth_key(&self.auth_key)?,
            self.kdf_version,
            &self.wrapped,
        ))
    }
}

#[derive(Deserialize)]
struct DeviceBody {
    device_id: String,
    device_name: String,
}

impl DeviceBody {
    fn check(&self) -> Result<(), ApiError> {
        let id = &self.device_id;
        if !(1..=64).contains(&id.len())
            || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return Err(ApiError::Invalid("device_id"));
        }
        let name = &self.device_name;
        if !(1..=64).contains(&name.chars().count()) || name.chars().any(char::is_control) {
            return Err(ApiError::Invalid("device_name"));
        }
        Ok(())
    }

    fn with_token<'a>(&'a self, token: &'a str) -> NewDevice<'a> {
        NewDevice {
            id: &self.device_id,
            name: &self.device_name,
            token,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum PurposeBody {
    Register,
    Reset,
}

#[derive(Deserialize)]
struct CodeRequest {
    email: String,
    purpose: PurposeBody,
}

/// Always answers the same, so it never reveals who has an account.
async fn send_code(
    State(app): State<Arc<App>>,
    Source(source): Source,
    Body(request): Body<CodeRequest>,
) -> Result<StatusCode, ApiError> {
    let email = parse_email(&request.email)?;
    app.limit(format!("code-ip:{source}"), 20, 3600)?;
    app.limit(format!("code-email:{email}"), 5, 3600)?;
    if matches!(request.purpose, PurposeBody::Register) && !app.registration.allows(&email) {
        return Ok(StatusCode::ACCEPTED);
    }
    let mail = {
        let mut store = app.store();
        let (purpose, intro) = match (request.purpose, store.account_exists(&email)?) {
            (PurposeBody::Register, false) => (Purpose::Register, "create your Elink AI account"),
            (PurposeBody::Reset, true) => (Purpose::Reset, "reset your Elink AI password"),
            (PurposeBody::Register, true) => {
                let mail = Mail {
                    to: email,
                    subject: "You already have an Elink AI account".into(),
                    body: "Someone tried to create an Elink AI account with this address, \
                           which already has one. Sign in, or reset the password if you \
                           forgot it. If this was not you, ignore this message.\n"
                        .into(),
                };
                drop(store);
                deliver(&app, mail);
                return Ok(StatusCode::ACCEPTED);
            }
            _ => return Ok(StatusCode::ACCEPTED),
        };
        let code = new_code()?;
        store.put_code(&email, purpose, &code, now())?;
        Mail {
            to: email,
            subject: format!("Elink AI code: {code}"),
            body: format!(
                "Enter {code} to {intro}. It expires in 15 minutes.\n\n\
                 If you did not ask for this, ignore this message.\n"
            ),
        }
    };
    deliver(&app, mail);
    Ok(StatusCode::ACCEPTED)
}

/// Sends in the background: waiting for SMTP would reveal that a mail was sent.
fn deliver(app: &Arc<App>, mail: Mail) {
    let mailer = app.mailer.clone();
    tokio::spawn(async move {
        if let Err(error) = mailer.send(mail).await {
            eprintln!("mail delivery failed: {error:#}");
        }
    });
}

#[derive(Serialize)]
struct TokenResponse {
    token: String,
}

#[derive(Deserialize)]
struct RegisterRequest {
    email: String,
    code: String,
    #[serde(flatten)]
    secret: SecretBody,
    #[serde(flatten)]
    device: DeviceBody,
}

async fn register(
    State(app): State<Arc<App>>,
    Source(source): Source,
    Body(request): Body<RegisterRequest>,
) -> Result<axum::Json<TokenResponse>, ApiError> {
    let email = parse_email(&request.email)?;
    let (auth_key, kdf_version, wrapped) = request.secret.parse()?;
    request.device.check()?;
    app.limit(format!("verify-ip:{source}"), 30, 900)?;
    let token = new_token()?;
    let mut store = app.store();
    let created = app.registration.allows(&email)
        && store.take_code(&email, Purpose::Register, &request.code, now())?
        && store.register(
            &email,
            &Secret {
                auth_key: &auth_key,
                kdf_version,
                wrapped,
            },
            &request.device.with_token(&token),
            now(),
        )?;
    if !created {
        return Err(ApiError::InvalidCode);
    }
    Ok(axum::Json(TokenResponse { token }))
}

#[derive(Deserialize)]
struct LoginRequest {
    email: String,
    auth_key: String,
    #[serde(flatten)]
    device: DeviceBody,
}

#[derive(Serialize)]
struct LoginResponse {
    token: String,
    kdf_version: u32,
    wrapped: String,
}

async fn login(
    State(app): State<Arc<App>>,
    Source(source): Source,
    Body(request): Body<LoginRequest>,
) -> Result<axum::Json<LoginResponse>, ApiError> {
    let email = parse_email(&request.email)?;
    let auth_key = parse_auth_key(&request.auth_key)?;
    request.device.check()?;
    app.limit(format!("login-ip:{source}"), 50, 900)?;
    // Keyed by source too, so a stranger cannot lock the owner out.
    app.limit(format!("login:{source}:{email}"), 10, 900)?;
    let token = new_token()?;
    let mut store = app.store();
    let found = store
        .login(&email, &auth_key)?
        .ok_or(ApiError::Unauthorized)?;
    match store.add_device(found.account_id, &request.device.with_token(&token), now())? {
        AddDevice::Added => Ok(axum::Json(LoginResponse {
            token,
            kdf_version: found.kdf_version,
            wrapped: found.wrapped,
        })),
        AddDevice::TooMany => Err(ApiError::TooManyDevices),
    }
}

#[derive(Deserialize, Serialize)]
struct RecordBody {
    #[serde(skip_serializing_if = "Option::is_none")]
    stream: Option<String>,
    record_id: String,
    revision: i64,
    sealed: String,
}

fn valid_stream(name: &str) -> bool {
    (1..=64).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

impl RecordBody {
    fn parse(self) -> Result<Record, ApiError> {
        if self.record_id.len() != 64
            || !self
                .record_id
                .bytes()
                .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        {
            return Err(ApiError::Invalid("record_id"));
        }
        if self.stream.as_deref().is_some_and(|s| !valid_stream(s)) {
            return Err(ApiError::Invalid("stream"));
        }
        if self.revision <= 0 {
            return Err(ApiError::Invalid("revision"));
        }
        let sealed = BASE64_STANDARD
            .decode(self.sealed)
            .ok()
            .filter(|data| (28..=MAX_SEALED_BYTES).contains(&data.len()))
            .ok_or(ApiError::Invalid("sealed"))?;
        Ok(Record {
            stream: self.stream.unwrap_or_default(),
            record_id: self.record_id,
            revision: self.revision,
            sealed,
        })
    }
}

#[derive(Deserialize)]
struct SyncRequest {
    streams: Option<Vec<String>>,
    cursor: i64,
    records: Vec<RecordBody>,
}

#[derive(Serialize)]
struct SyncPage {
    #[serde(skip_serializing_if = "Option::is_none")]
    supported_streams: Option<[&'static str; 2]>,
    cursor: i64,
    records: Vec<RecordBody>,
    has_more: bool,
}

async fn sync(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Body(request): Body<SyncRequest>,
) -> Result<axum::Json<SyncPage>, ApiError> {
    if request.records.len() > MAX_SYNC_RECORDS {
        return Err(ApiError::Invalid("records"));
    }
    let streams = request.streams.as_deref().unwrap_or_default();
    if streams.len() > MAX_SYNC_RECORDS || !streams.iter().all(|s| valid_stream(s)) {
        return Err(ApiError::Invalid("streams"));
    }
    let records = request
        .records
        .into_iter()
        .map(RecordBody::parse)
        .collect::<Result<Vec<_>, _>>()?;
    let result = {
        let mut store = app.store();
        let session = authenticate(&store, &headers)?;
        store.sync(session.account_id, request.cursor, &records, streams)?
    };
    match result {
        SyncResult::InvalidCursor => Err(ApiError::Invalid("cursor")),
        SyncResult::QuotaExceeded => Err(ApiError::QuotaExceeded),
        SyncResult::Page {
            cursor,
            records,
            has_more,
        } => Ok(axum::Json(SyncPage {
            supported_streams: request.streams.map(|_| ["sessions", "history"]),
            cursor,
            records: records
                .into_iter()
                .map(|record| RecordBody {
                    stream: (!record.stream.is_empty()).then_some(record.stream),
                    record_id: record.record_id,
                    revision: record.revision,
                    sealed: BASE64_STANDARD.encode(record.sealed),
                })
                .collect(),
            has_more,
        })),
    }
}

#[derive(Deserialize)]
struct PasswordRequest {
    current_auth_key: String,
    #[serde(flatten)]
    secret: SecretBody,
}

async fn change_password(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Body(request): Body<PasswordRequest>,
) -> Result<StatusCode, ApiError> {
    let current = parse_auth_key(&request.current_auth_key)?;
    let (auth_key, kdf_version, wrapped) = request.secret.parse()?;
    let mut store = app.store();
    let session = authenticate(&store, &headers)?;
    app.limit(format!("password:{}", session.account_id), 10, 900)?;
    let secret = Secret {
        auth_key: &auth_key,
        kdf_version,
        wrapped,
    };
    if store.change_password(&session, Some(&current), &secret)? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::Unauthorized)
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum ResetData {
    /// The caller is signed in and wrapped the existing account key again.
    Keep,
    /// Nobody holds the account key any more; start over with a new one.
    Erase,
}

#[derive(Deserialize)]
struct ResetRequest {
    email: String,
    code: String,
    data: ResetData,
    #[serde(flatten)]
    secret: SecretBody,
    #[serde(flatten)]
    device: DeviceBody,
}

async fn reset(
    State(app): State<Arc<App>>,
    Source(source): Source,
    headers: HeaderMap,
    Body(request): Body<ResetRequest>,
) -> Result<axum::Json<ResetResponse>, ApiError> {
    let email = parse_email(&request.email)?;
    let (auth_key, kdf_version, wrapped) = request.secret.parse()?;
    request.device.check()?;
    app.limit(format!("verify-ip:{source}"), 30, 900)?;
    let secret = Secret {
        auth_key: &auth_key,
        kdf_version,
        wrapped,
    };
    let mut store = app.store();
    let session = headers
        .contains_key(header::AUTHORIZATION)
        .then(|| authenticate(&store, &headers))
        .transpose()?;
    match request.data {
        ResetData::Keep => {
            let session = session.ok_or(ApiError::Unauthorized)?;
            // Check the owner before spending the code.
            if store.email(session.account_id)?.as_deref() != Some(&email) {
                return Err(ApiError::Unauthorized);
            }
            if !store.take_code(&email, Purpose::Reset, &request.code, now())?
                || !store.change_password(&session, None, &secret)?
            {
                return Err(ApiError::InvalidCode);
            }
            Ok(axum::Json(ResetResponse { token: None }))
        }
        ResetData::Erase => {
            let token = new_token()?;
            if !store.take_code(&email, Purpose::Reset, &request.code, now())?
                || !store.erase_and_reset(
                    &email,
                    &secret,
                    &request.device.with_token(&token),
                    now(),
                )?
            {
                return Err(ApiError::InvalidCode);
            }
            Ok(axum::Json(ResetResponse { token: Some(token) }))
        }
    }
}

/// `token` is set only when the old one stopped working.
#[derive(Serialize)]
struct ResetResponse {
    token: Option<String>,
}

async fn devices(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
) -> Result<axum::Json<serde_json::Value>, ApiError> {
    let store = app.store();
    let session = authenticate(&store, &headers)?;
    let devices = store.devices(session.account_id)?;
    Ok(axum::Json(
        json!({"current": session.device_id, "devices": devices}),
    ))
}

async fn remove_device(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiError> {
    let store = app.store();
    let session = authenticate(&store, &headers)?;
    store.remove_device(session.account_id, &id)?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct DeleteRequest {
    auth_key: String,
}

async fn delete_account(
    State(app): State<Arc<App>>,
    headers: HeaderMap,
    Body(request): Body<DeleteRequest>,
) -> Result<StatusCode, ApiError> {
    let auth_key = parse_auth_key(&request.auth_key)?;
    let store = app.store();
    let session = authenticate(&store, &headers)?;
    app.limit(format!("password:{}", session.account_id), 10, 900)?;
    if store.delete_account(session.account_id, &auth_key)? {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::Unauthorized)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn email_is_normalized_and_rejects_header_injection() {
        assert_eq!(
            normalize_email(" Me@Example.Test ").as_deref(),
            Some("me@example.test")
        );
        for bad in [
            "",
            "me",
            "@x",
            "me@",
            "a@b@c",
            "me@x\r\nBcc:y@z",
            "a b@c",
            "é@x",
        ] {
            assert_eq!(normalize_email(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn registration_list_must_hold_only_valid_addresses() {
        assert!(Registration::parse("open").unwrap().allows("a@x"));
        assert!(Registration::parse(" gmail ")
            .unwrap()
            .allows("a@gmail.com"));
        assert!(Registration::parse("gmail,a@x.test").is_none());
        assert!(Registration::parse("gmail.com").is_none());
        let only = Registration::parse("A@x.test, b@x.test").unwrap();
        assert!(only.allows("a@x.test") && !only.allows("c@x.test"));
        assert!(Registration::parse("").is_none());
        assert!(Registration::parse("opne").is_none());
    }
}
