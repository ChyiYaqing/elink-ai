use std::net::IpAddr;

/// Names that only resolve inside a local network.
const LOCAL_SUFFIXES: [&str; 4] = [".local", ".lan", ".internal", ".home.arpa"];

/// Whether a web page may be behind this request.
///
/// The local services have no login, so any site open in a browser on this
/// host could otherwise use them. Browsers put `Origin` on every cross-site
/// POST. A DNS rebinding attack can avoid that for reads, but it needs a public
/// domain name in `Host`; our own clients use an address or a local name.
pub fn from_website(host: Option<&str>, origin: Option<&str>) -> bool {
    origin.is_some() || host.is_some_and(|host| !is_local_name(host))
}

fn is_local_name(host: &str) -> bool {
    let name = match host.strip_prefix('[') {
        Some(rest) => rest.split(']').next().unwrap_or_default(),
        None => host.split(':').next().unwrap_or_default(),
    };
    let name = name.trim_end_matches('.').to_ascii_lowercase();
    !name.contains('.')
        || name.parse::<IpAddr>().is_ok()
        || LOCAL_SUFFIXES.iter().any(|suffix| name.ends_with(suffix))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_names_pass_and_websites_do_not() {
        for host in [
            "127.0.0.1:8765",
            "192.0.2.5",
            "[::1]:8765",
            "localhost:8765",
            "mac:8765",
            "Studio.local.:8765",
            "pi.lan",
        ] {
            assert!(!from_website(Some(host), None), "{host}");
        }
        assert!(!from_website(None, None));
        for host in [
            "evil.example",
            "evil.example.:8765",
            "127.0.0.1.evil.example",
            "local.evil.example",
        ] {
            assert!(from_website(Some(host), None), "{host}");
        }
        for origin in ["https://evil.example", "null", "http://127.0.0.1:8765"] {
            assert!(
                from_website(Some("127.0.0.1:8765"), Some(origin)),
                "{origin}"
            );
        }
    }
}
