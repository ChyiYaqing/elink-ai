use std::sync::{Arc, Mutex};

use anyhow::{bail, Context, Result};
use lettre::message::{header::ContentType, Mailbox};
use lettre::{AsyncSmtpTransport, AsyncTransport, Message, Tokio1Executor};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mail {
    pub to: String,
    pub subject: String,
    pub body: String,
}

#[derive(Clone)]
pub enum Mailer {
    Smtp {
        transport: Box<AsyncSmtpTransport<Tokio1Executor>>,
        from: Mailbox,
    },
    /// Test inbox.
    Memory(Arc<Mutex<Vec<Mail>>>),
}

impl Mailer {
    /// `url` is a lettre SMTP URL, e.g. `smtp://user:pass@host:587?tls=required`.
    pub fn smtp(url: &str, from: &str) -> Result<Self> {
        if !is_private(url) {
            bail!("SMTP URL must use smtps:// or ?tls=required");
        }
        Ok(Self::Smtp {
            // The URL holds the SMTP password, so keep it out of the error.
            transport: Box::new(
                AsyncSmtpTransport::<Tokio1Executor>::from_url(url)
                    .map_err(|_| anyhow::anyhow!("invalid SMTP URL"))?
                    .build(),
            ),
            from: from.parse().context("invalid sender address")?,
        })
    }

    pub async fn send(&self, mail: Mail) -> Result<()> {
        match self {
            Self::Memory(inbox) => inbox.lock().expect("inbox lock").push(mail),
            Self::Smtp { transport, from } => {
                let message = Message::builder()
                    .from(from.clone())
                    .to(mail.to.parse()?)
                    .subject(mail.subject)
                    .header(ContentType::TEXT_PLAIN)
                    .body(mail.body)?;
                transport.send(message).await?;
            }
        }
        Ok(())
    }
}

/// lettre sends `smtp://` in the clear by default, and `tls=opportunistic`
/// falls back to that. Only a relay on this host may do so.
fn is_private(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("smtp://") else {
        return url.starts_with("smtps://");
    };
    let (address, query) = rest.split_once('?').unwrap_or((rest, ""));
    let host = address.rsplit('@').next().unwrap_or_default();
    let host = host.split(['/', ':']).next().unwrap_or_default();
    query.split('&').any(|option| option == "tls=required")
        || matches!(host, "localhost" | "127.0.0.1")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plaintext_smtp_is_allowed_only_on_this_host() {
        for url in [
            "smtps://u:p@mail.test",
            "smtp://u:p@mail.test:587?tls=required",
            "smtp://127.0.0.1:25",
        ] {
            assert!(Mailer::smtp(url, "a@x.test").is_ok(), "{url}");
        }
        for url in [
            "smtp://u:p@mail.test:587",
            "smtp://u:p@mail.test?tls=opportunistic",
            "smtp://localhost:p@mail.test",
        ] {
            assert!(Mailer::smtp(url, "a@x.test").is_err(), "{url}");
        }
    }
}
