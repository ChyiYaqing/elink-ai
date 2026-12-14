//! Drives the account API the way a client does.

use std::sync::{Arc, Mutex};

use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::Router;
use base64::prelude::*;
use elink_cloud::api::{router, App, Registration};
use elink_cloud::mail::{Mail, Mailer};
use elink_cloud::store::Store;
use http_body_util::BodyExt;
use serde_json::{json, Value};
use tower::ServiceExt;

const EMAIL: &str = "me@example.test";

struct Server {
    router: Router,
    inbox: Arc<Mutex<Vec<Mail>>>,
}

fn key(byte: u8) -> String {
    BASE64_STANDARD.encode([byte; 32])
}

impl Server {
    fn new(registration: &str) -> Self {
        let inbox = Arc::new(Mutex::new(Vec::new()));
        let app = App::new(
            Store::in_memory().unwrap(),
            Mailer::Memory(inbox.clone()),
            Registration::parse(registration).unwrap(),
        );
        Self {
            router: router(app),
            inbox,
        }
    }

    async fn call(&self, line: &str, token: Option<&str>, body: Value) -> (StatusCode, Value) {
        let (method, path) = line.split_once(' ').unwrap();
        let mut request = Request::builder()
            .method(method)
            .uri(path)
            .header("content-type", "application/json")
            .header("x-forwarded-for", "192.0.2.1");
        if let Some(token) = token {
            request = request.header("authorization", format!("Bearer {token}"));
        }
        let response = self
            .router
            .clone()
            .oneshot(request.body(Body::from(body.to_string())).unwrap())
            .await
            .unwrap();
        let status = response.status();
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn mail_after_code(&self, email: &str, purpose: &str) -> Option<Mail> {
        self.inbox.lock().unwrap().clear();
        let body = json!({"email": email, "purpose": purpose});
        let (status, _) = self.call("POST /v1/codes", None, body).await;
        assert_eq!(status, StatusCode::ACCEPTED);
        tokio::task::yield_now().await;
        self.inbox.lock().unwrap().pop()
    }

    async fn code(&self, email: &str, purpose: &str) -> String {
        let mail = self.mail_after_code(email, purpose).await.unwrap();
        assert_eq!(mail.to, email.to_ascii_lowercase());
        mail.subject.rsplit(' ').next().unwrap().to_string()
    }

    async fn register(&self, email: &str, auth: u8, device: &str) -> String {
        let code = self.code(email, "register").await;
        let (status, body) = self
            .call(
                "POST /v1/register",
                None,
                secret(email, &code, auth, device),
            )
            .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body["token"].as_str().unwrap().to_string()
    }

    async fn login(&self, email: &str, auth: u8, device: &str) -> (StatusCode, Value) {
        let body = json!({"email": email, "auth_key": key(auth),
                          "device_id": device, "device_name": "Mac"});
        self.call("POST /v1/login", None, body).await
    }

    async fn signed_in(&self, token: &str) -> bool {
        self.call("GET /v1/devices", Some(token), Value::Null)
            .await
            .0
            == StatusCode::OK
    }
}

fn secret(email: &str, code: &str, auth: u8, device: &str) -> Value {
    json!({"email": email, "code": code, "auth_key": key(auth), "kdf_version": 1,
           "wrapped": format!("wrapped-{auth}"), "device_id": device, "device_name": "Mac"})
}

#[tokio::test]
async fn a_new_machine_joins_with_only_the_password() {
    let server = Server::new("open");
    let first = server.register("Me@Example.Test", 1, "a").await;
    let (status, body) = server.login(EMAIL, 1, "b").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body["wrapped"], "wrapped-1");

    let (_, list) = server
        .call("GET /v1/devices", Some(&first), Value::Null)
        .await;
    assert_eq!(list["current"], "a");
    assert_eq!(list["devices"].as_array().unwrap().len(), 2);

    assert_eq!(
        server.login(EMAIL, 2, "b").await.0,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        server.login("other@example.test", 1, "b").await,
        server.login(EMAIL, 2, "b").await,
        "a wrong password and an unknown email must look the same"
    );
}

#[tokio::test]
async fn a_removed_machine_is_signed_out_and_accounts_are_isolated() {
    let server = Server::new("open");
    let first = server.register(EMAIL, 1, "a").await;
    let other = server.register("other@example.test", 2, "x").await;
    let second = server.login(EMAIL, 1, "b").await.1["token"]
        .as_str()
        .unwrap()
        .to_string();

    server
        .call("DELETE /v1/devices/b", Some(&other), Value::Null)
        .await;
    assert!(
        server.signed_in(&second).await,
        "another account cannot remove it"
    );
    let (status, _) = server
        .call("DELETE /v1/devices/b", Some(&first), Value::Null)
        .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert!(!server.signed_in(&second).await);
    assert!(server.signed_in(&first).await);
}

#[tokio::test]
async fn registration_needs_the_mailed_code_and_hides_existing_accounts() {
    let server = Server::new("open");
    server.code(EMAIL, "register").await;
    let (status, body) = server
        .call("POST /v1/register", None, secret(EMAIL, "nope", 1, "a"))
        .await;
    assert_eq!(
        (status, &body["error"]),
        (StatusCode::FORBIDDEN, &json!("invalid_code"))
    );

    server.register(EMAIL, 1, "a").await;
    let mail = server.mail_after_code(EMAIL, "register").await.unwrap();
    assert!(mail.subject.contains("already have"));
    assert!(server
        .mail_after_code("nobody@example.test", "reset")
        .await
        .is_none());
}

#[tokio::test]
async fn an_allowlist_mails_only_listed_addresses() {
    let server = Server::new(EMAIL);
    assert!(server
        .mail_after_code("stranger@example.test", "register")
        .await
        .is_none());
    server.register(EMAIL, 1, "a").await;
}

#[tokio::test]
async fn changing_the_password_signs_out_other_machines() {
    let server = Server::new("open");
    let first = server.register(EMAIL, 1, "a").await;
    let second = server.login(EMAIL, 1, "b").await.1["token"]
        .as_str()
        .unwrap()
        .to_string();
    let change = |current: u8| json!({"current_auth_key": key(current), "auth_key": key(3), "kdf_version": 1, "wrapped": "w3"});
    let (status, _) = server
        .call("POST /v1/password", Some(&first), change(9))
        .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert!(server.signed_in(&second).await);

    let (status, _) = server
        .call("POST /v1/password", Some(&first), change(1))
        .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert!(server.signed_in(&first).await && !server.signed_in(&second).await);
    assert_eq!(
        server.login(EMAIL, 1, "b").await.0,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(server.login(EMAIL, 3, "b").await.1["wrapped"], "w3");
}

#[tokio::test]
async fn reset_keeps_data_only_from_a_machine_signed_in_to_that_account() {
    let server = Server::new("open");
    let first = server.register(EMAIL, 1, "a").await;
    let stranger = server.register("other@example.test", 2, "x").await;
    let code = server.code(EMAIL, "reset").await;
    let mut keep = secret(EMAIL, &code, 3, "a");
    keep["data"] = json!("keep");
    for token in [None, Some(stranger.as_str())] {
        let (status, _) = server.call("POST /v1/reset", token, keep.clone()).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }
    let (status, body) = server.call("POST /v1/reset", Some(&first), keep).await;
    assert_eq!((status, &body["token"]), (StatusCode::OK, &Value::Null));
    assert!(server.signed_in(&first).await);

    let code = server.code(EMAIL, "reset").await;
    let mut erase = secret(EMAIL, &code, 4, "c");
    erase["data"] = json!("erase");
    let (status, body) = server.call("POST /v1/reset", None, erase).await;
    assert_eq!(status, StatusCode::OK);
    assert!(server.signed_in(body["token"].as_str().unwrap()).await);
    assert!(
        !server.signed_in(&first).await,
        "an erased account keeps no sessions"
    );
}

#[tokio::test]
async fn deleting_the_account_needs_the_password() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let body = |auth: u8| json!({"auth_key": key(auth)});
    let (status, _) = server
        .call("DELETE /v1/account", Some(&token), body(2))
        .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (status, _) = server
        .call("DELETE /v1/account", Some(&token), body(1))
        .await;
    assert_eq!(status, StatusCode::NO_CONTENT);
    assert!(!server.signed_in(&token).await);
    server.register(EMAIL, 5, "a").await;
}

#[tokio::test]
async fn guessing_is_limited_and_bad_input_is_named() {
    let server = Server::new("open");
    server.register(EMAIL, 1, "a").await;
    for _ in 0..10 {
        assert_eq!(
            server.login(EMAIL, 2, "b").await.0,
            StatusCode::UNAUTHORIZED
        );
    }
    assert_eq!(
        server.login(EMAIL, 1, "b").await.0,
        StatusCode::TOO_MANY_REQUESTS
    );

    let mut bad = secret(EMAIL, "1", 1, "a/b");
    let (status, body) = server.call("POST /v1/register", None, bad.clone()).await;
    assert_eq!(
        (status, &body["field"]),
        (StatusCode::BAD_REQUEST, &json!("device_id"))
    );
    bad["auth_key"] = json!("short");
    let (_, body) = server.call("POST /v1/register", None, bad).await;
    assert_eq!(body["field"], "auth_key");
    let (status, _) = server.call("POST /v1/login", None, json!([])).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}
