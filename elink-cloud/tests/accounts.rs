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
        Self::with_store(registration, Store::in_memory().unwrap())
    }

    fn with_store(registration: &str, store: Store) -> Self {
        let inbox = Arc::new(Mutex::new(Vec::new()));
        let app = App::new(
            store,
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
async fn gmail_registration_accepts_only_the_exact_domain() {
    let server = Server::new("gmail");
    server.register("Me+Test@GMail.Com", 1, "a").await;
    for denied in [
        "a@notgmail.com",
        "a@sub.gmail.com",
        "a@gmail.com.example",
        "a@googlemail.com",
    ] {
        assert!(server.mail_after_code(denied, "register").await.is_none());
    }
}

#[tokio::test]
async fn switching_to_gmail_blocks_pending_registrations_but_keeps_existing_accounts() {
    let path = std::env::temp_dir().join(format!("elink-gmail-{}.db", std::process::id()));
    std::fs::File::create_new(&path).unwrap();
    let server = Server::with_store("open", Store::open(&path).unwrap());
    server.register(EMAIL, 1, "a").await;
    let pending = "pending@example.test";
    let code = server.code(pending, "register").await;
    drop(server);

    let server = Server::with_store("gmail", Store::open(&path).unwrap());
    let request = secret(pending, &code, 2, "b");
    assert_eq!(
        server.call("POST /v1/register", None, request).await,
        (StatusCode::FORBIDDEN, json!({"error":"invalid_code"}))
    );
    assert!(server.mail_after_code(EMAIL, "register").await.is_none());
    assert_eq!(server.login(EMAIL, 1, "b").await.0, StatusCode::OK);
    let code = server.code(EMAIL, "reset").await;
    let mut reset = secret(EMAIL, &code, 3, "c");
    reset["data"] = json!("erase");
    assert_eq!(
        server.call("POST /v1/reset", None, reset).await.0,
        StatusCode::OK
    );
    drop(server);
    std::fs::remove_file(path).unwrap();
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
    let original = server.sync(&first, 0, &[record(1, 1, 32)]).await;
    let mut keep = secret(EMAIL, &code, 3, "a");
    keep["data"] = json!("keep");
    for token in [None, Some(stranger.as_str())] {
        let (status, _) = server.call("POST /v1/reset", token, keep.clone()).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }
    let (status, body) = server.call("POST /v1/reset", Some(&first), keep).await;
    assert_eq!((status, &body["token"]), (StatusCode::OK, &Value::Null));
    assert_eq!(server.sync(&first, 0, &[]).await, original);

    let code = server.code(EMAIL, "reset").await;
    let mut erase = secret(EMAIL, &code, 4, "c");
    erase["data"] = json!("erase");
    let (status, body) = server.call("POST /v1/reset", None, erase).await;
    assert_eq!(status, StatusCode::OK);
    let new_token = body["token"].as_str().unwrap();
    assert_eq!(server.sync(new_token, 0, &[]).await["cursor"], 0);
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

#[tokio::test]
async fn reset_codes_expire_on_password_change_and_account_replacement() {
    let server = Server::new("open");
    let first = server.register(EMAIL, 1, "a").await;
    let code = server.code(EMAIL, "reset").await;
    let change =
        json!({"current_auth_key": key(1), "auth_key": key(2), "kdf_version": 1, "wrapped": "w2"});
    assert_eq!(
        server
            .call("POST /v1/password", Some(&first), change)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    let mut erase = secret(EMAIL, &code, 3, "a");
    erase["data"] = json!("erase");
    assert_eq!(
        server.call("POST /v1/reset", None, erase.clone()).await.0,
        StatusCode::FORBIDDEN
    );

    erase["code"] = json!(server.code(EMAIL, "reset").await);
    assert_eq!(
        server
            .call(
                "DELETE /v1/account",
                Some(&first),
                json!({"auth_key":key(2)})
            )
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    let next = server.register(EMAIL, 4, "a").await;
    assert_eq!(
        server.call("POST /v1/reset", None, erase).await.0,
        StatusCode::FORBIDDEN
    );
    assert!(server.signed_in(&next).await);
}

#[tokio::test]
async fn revocation_while_reading_the_body_prevents_deletion() {
    let server = Server::new("open");
    let first = server.register(EMAIL, 1, "a").await;
    let second = server.login(EMAIL, 1, "b").await.1;
    let (mut tx, body) =
        http_body_util::channel::Channel::<axum::body::Bytes, std::convert::Infallible>::new(1);
    let request = Request::delete("/v1/account")
        .header("content-type", "application/json")
        .header(
            "authorization",
            format!("Bearer {}", second["token"].as_str().unwrap()),
        )
        .body(Body::new(body))
        .unwrap();
    let mut pending = std::pin::pin!(server.router.clone().oneshot(request));
    tokio::select! {
        biased;
        _ = &mut pending => panic!("expected the request to wait for the body"),
        _ = std::future::ready(()) => {}
    }
    assert_eq!(
        server
            .call("DELETE /v1/devices/b", Some(&first), Value::Null)
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    tx.send_data(json!({"auth_key":key(1)}).to_string().into())
        .await
        .unwrap();
    drop(tx);
    assert_eq!(pending.await.unwrap().status(), StatusCode::UNAUTHORIZED);
    assert!(server.signed_in(&first).await);
}

#[tokio::test]
async fn failed_account_changes_preserve_a_pending_reset() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let code = server.code(EMAIL, "reset").await;
    let change =
        json!({"current_auth_key": key(9), "auth_key": key(2), "kdf_version": 1, "wrapped": "w2"});
    for (line, body) in [
        ("POST /v1/password", change),
        ("DELETE /v1/account", json!({"auth_key":key(9)})),
    ] {
        assert_eq!(
            server.call(line, Some(&token), body).await.0,
            StatusCode::UNAUTHORIZED
        );
    }
    let mut keep = secret(EMAIL, &code, 3, "a");
    keep["data"] = json!("keep");
    assert_eq!(
        server.call("POST /v1/reset", Some(&token), keep).await.0,
        StatusCode::OK
    );
}

fn record(id: usize, revision: i64, size: usize) -> Value {
    json!({"record_id": format!("{id:064x}"), "revision": revision,
           "sealed": BASE64_STANDARD.encode(vec![revision as u8; size])})
}

impl Server {
    async fn sync(&self, token: &str, cursor: i64, records: &[Value]) -> Value {
        let request = json!({"cursor": cursor, "records": records});
        let (status, page) = self.call("POST /v1/sync", Some(token), request).await;
        assert_eq!(status, StatusCode::OK, "{page}");
        page
    }
}

#[tokio::test]
async fn sync_only_advances_for_newer_versions_within_one_account() {
    let server = Server::new("open");
    let a = server.register(EMAIL, 1, "a").await;
    let b = server.register("other@example.test", 2, "a").await;
    let first = record(1, 2, 32);
    let batch = [first.clone(), record(1, 1, 32), record(1, 2, 64)];
    let page = server.sync(&a, 0, &batch).await;
    assert_eq!(page, json!({"cursor":1,"records":[first],"has_more":false}));
    assert_eq!(server.sync(&a, 0, &batch).await, page);
    let empty = json!({"cursor":0,"records":[],"has_more":false});
    assert_eq!(server.sync(&b, 0, &[]).await, empty);
    assert_eq!(server.sync(&b, 0, &[record(1, 5, 32)]).await["cursor"], 1);
    assert_eq!(server.sync(&a, 0, &[]).await, page);
    let update = record(1, 3, 32);
    assert_eq!(
        server.sync(&a, 1, std::slice::from_ref(&update)).await,
        json!({"cursor":2,"records":[update],"has_more":false})
    );
}

#[tokio::test]
async fn sync_filters_tagged_records_before_paging_for_legacy_clients() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let mut tagged = record(1, 1, 32);
    tagged["stream"] = json!("sessions");
    let legacy = record(2, 1, 32);
    let mut tail = record(3, 1, 32);
    tail["stream"] = json!("sessions");
    let records = [tagged, legacy.clone(), tail];
    let upload = json!({"cursor":0,"records":records,"streams":[]});
    let (status, page) = server
        .call("POST /v1/sync/streams", Some(&token), upload)
        .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        page,
        json!({"cursor":2,"records":[legacy],"has_more":false,
               "supported_streams":["sessions","history"]})
    );
    let page = server.sync(&token, 0, &[]).await;
    assert_eq!(
        page,
        json!({"cursor":2,"records":[legacy],"has_more":false})
    );
    assert_eq!(
        server.sync(&token, 2, &[]).await,
        json!({"cursor":2,"records":[],"has_more":false})
    );
    let request = json!({"cursor":0,"records":[],"streams":["sessions"]});
    let (status, page) = server.call("POST /v1/sync", Some(&token), request).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        page,
        json!({"cursor":3,"records":records,"has_more":false,
                            "supported_streams":["sessions","history"]})
    );
    let request = json!({"cursor":0,"records":[],"streams":["other"]});
    let (_, page) = server.call("POST /v1/sync", Some(&token), request).await;
    assert_eq!(page["records"], json!([legacy]));
}

#[tokio::test]
async fn sync_ignores_unsubscribed_history_before_paging() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let history: Vec<_> = (0..257)
        .map(|id| {
            let mut item = record(id, 1, 28);
            item["stream"] = json!("history");
            item
        })
        .collect();
    let mut session = record(257, 1, 28);
    session["stream"] = json!("sessions");
    let usage = record(258, 1, 28);
    server.sync(&token, 0, &history[..256]).await;
    server
        .sync(
            &token,
            0,
            &[session.clone(), usage.clone(), history[256].clone()],
        )
        .await;
    assert_eq!(
        server.sync(&token, 0, &[]).await,
        json!({"cursor":258,"records":[usage],"has_more":false})
    );
    for (cursor, records) in [(0, json!([session, usage])), (258, json!([]))] {
        let request = json!({"cursor":cursor,"records":[],"streams":["sessions"]});
        let (status, page) = server.call("POST /v1/sync", Some(&token), request).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(page["cursor"], 258);
        assert_eq!(page["records"], records);
        assert_eq!(page["has_more"], false);
    }
    let request = json!({"cursor":258,"records":[],"streams":["history"]});
    let (status, page) = server.call("POST /v1/sync", Some(&token), request).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(page["cursor"], 259);
    assert_eq!(page["records"], json!([history[256]]));
    assert_eq!(page["has_more"], false);
}

#[tokio::test]
async fn sync_pages_follow_the_last_returned_sequence_even_across_gaps() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let records: Vec<_> = (0..256).map(|id| record(id, 1, 28)).collect();
    server.sync(&token, 0, &records).await;
    let last = record(0, 2, 28);
    let extra = record(256, 1, 28);
    let page = server.sync(&token, 0, &[extra.clone(), last.clone()]).await;
    let mut expected = records[1..].to_vec();
    expected.push(extra);
    assert_eq!(
        page,
        json!({"cursor":257,"records":expected,"has_more":true})
    );
    assert_eq!(
        server.sync(&token, 257, &[]).await,
        json!({"cursor":258,"records":[last],"has_more":false})
    );
    assert_eq!(
        server.sync(&token, 258, &[]).await,
        json!({"cursor":258,"records":[],"has_more":false})
    );
}

#[tokio::test]
async fn sync_rejects_invalid_batches_atomically() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    let valid = record(1, 1, 32);
    for (field, bad) in [
        ("record_id", json!("A".repeat(64))),
        ("record_id", json!("a".repeat(63))),
        ("revision", json!(0)),
        ("stream", json!("")),
        ("stream", json!("x".repeat(65))),
        ("sealed", json!("?")),
        ("sealed", json!(BASE64_STANDARD.encode([0; 27]))),
        ("sealed", json!(BASE64_STANDARD.encode(vec![0; 65537]))),
    ] {
        let mut invalid = valid.clone();
        invalid[field] = bad;
        let request = json!({"cursor":0,"records":[valid,invalid]});
        let result = server.call("POST /v1/sync", Some(&token), request).await;
        assert_eq!(
            result,
            (
                StatusCode::BAD_REQUEST,
                json!({"error":"invalid_request","field":field})
            )
        );
    }
    for request in [
        json!({"cursor":-1,"records":[]}),
        json!({"cursor":0,"records":[valid],"streams":[""]}),
        json!({"cursor":1,"records":[valid]}),
        json!({"cursor":0,"records":vec![valid;257]}),
        json!({"cursor":0,"records":vec![record(1,1,65536);12]}),
    ] {
        assert_eq!(
            server.call("POST /v1/sync", Some(&token), request).await.0,
            StatusCode::BAD_REQUEST
        );
    }
    assert_eq!(server.sync(&token, 0, &[]).await["cursor"], 0);
    server
        .call("DELETE /v1/devices/a", Some(&token), Value::Null)
        .await;
    let request = json!({"cursor":0,"records":[]});
    assert_eq!(
        server.call("POST /v1/sync", Some(&token), request).await.0,
        StatusCode::UNAUTHORIZED
    );
}

#[tokio::test]
async fn sync_limits_page_bytes_and_rolls_back_an_over_quota_batch() {
    let server = Server::new("open");
    let token = server.register(EMAIL, 1, "a").await;
    for start in (0..320).step_by(10) {
        let batch: Vec<_> = (start..start + 10).map(|id| record(id, 1, 65536)).collect();
        assert_eq!(
            server.sync(&token, start as i64, &batch).await["cursor"],
            start + 10
        );
    }
    let page = server.sync(&token, 0, &[]).await;
    assert_eq!(page["cursor"], 12);
    assert_eq!(page["has_more"], true);
    let request = json!({"cursor":320,"records":[record(0,2,65536),record(320,1,28)]});
    assert_eq!(
        server.call("POST /v1/sync", Some(&token), request).await,
        (
            StatusCode::PAYLOAD_TOO_LARGE,
            json!({"error":"quota_exceeded"})
        )
    );
    assert_eq!(server.sync(&token, 320, &[]).await["records"], json!([]));
    let batch = [record(320, 1, 28), record(0, 2, 65508)];
    assert_eq!(server.sync(&token, 320, &batch).await["cursor"], 322);
    let batch = [
        record(320, 2, 100),
        record(320, 3, 28),
        record(320, 2, 65536),
    ];
    assert_eq!(
        server.sync(&token, 322, &batch).await,
        json!({"cursor":324,"records":[record(320,3,28)],"has_more":false})
    );
    let excess = json!({"cursor":324,"records":[record(320,4,29)]});
    assert_eq!(
        server.call("POST /v1/sync", Some(&token), excess).await.0,
        StatusCode::PAYLOAD_TOO_LARGE
    );
}
