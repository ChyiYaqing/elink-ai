use std::env;
use std::net::SocketAddr;
use std::path::Path;

use anyhow::{Context, Result};
use elink_cloud::api::{router, App, Registration};
use elink_cloud::mail::Mailer;
use elink_cloud::store::Store;

fn required(name: &str) -> Result<String> {
    env::var(name).with_context(|| format!("{name} is not set"))
}

#[tokio::main]
async fn main() -> Result<()> {
    let listen = env::var("ELINK_CLOUD_LISTEN").unwrap_or_else(|_| "127.0.0.1:8787".into());
    let store = Store::open(Path::new(&required("ELINK_CLOUD_DB")?))?;
    let mailer = Mailer::smtp(
        &required("ELINK_CLOUD_SMTP_URL")?,
        &required("ELINK_CLOUD_MAIL_FROM")?,
    )?;
    let registration = Registration::parse(&required("ELINK_CLOUD_REGISTRATION")?).context(
        "ELINK_CLOUD_REGISTRATION must be `open`, `gmail`, or a list of email addresses",
    )?;
    let app = App::new(store, mailer, registration);
    let listener = tokio::net::TcpListener::bind(&listen)
        .await
        .with_context(|| format!("cannot listen on {listen}"))?;
    println!("elink-cloud listening on {listen}");
    axum::serve(
        listener,
        router(app).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown())
    .await?;
    Ok(())
}

/// `docker stop` sends SIGTERM.
async fn shutdown() {
    use tokio::signal::unix::{signal, SignalKind};
    let mut terminate = signal(SignalKind::terminate()).expect("SIGTERM handler");
    tokio::select! {
        _ = terminate.recv() => {}
        _ = tokio::signal::ctrl_c() => {}
    }
}
