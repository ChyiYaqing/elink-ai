use std::net::{Ipv4Addr, Ipv6Addr};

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
    let (name, port) = match host.strip_prefix('[') {
        Some(rest) => match rest.split_once(']') {
            Some((name, port)) if name.parse::<Ipv6Addr>().is_ok() => ("v6", port),
            _ => return false,
        },
        None => host.split_at(host.find(':').unwrap_or(host.len())),
    };
    let port_ok = port.is_empty()
        || port
            .strip_prefix(':')
            .is_some_and(|port| port.bytes().all(|byte| byte.is_ascii_digit()));
    let name = name.strip_suffix('.').unwrap_or(name).to_ascii_lowercase();
    let name_ok = !name.is_empty()
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte));
    if !port_ok || !name_ok {
        return false;
    }
    !name.contains('.')
        || name.parse::<Ipv4Addr>().is_ok()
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
            "",
            ":8765",
            "mac:80.evil.example",
            "mac/evil.example",
            "[evil.example]",
            "[::1",
            "evil.example..",
        ] {
            assert!(from_website(Some(host), None), "{host}");
        }
        for origin in ["https://evil.example", "null", "", "http://127.0.0.1:8765"] {
            assert!(
                from_website(Some("127.0.0.1:8765"), Some(origin)),
                "{origin}"
            );
        }
    }
}
