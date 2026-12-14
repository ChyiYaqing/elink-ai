//! Fixed-window request limits, kept in memory.

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::Mutex;

const PRUNE_AT: usize = 10_000;

#[derive(Default)]
pub struct Limiter {
    /// key -> (window end, requests so far)
    windows: Mutex<HashMap<String, (i64, u32)>>,
}

impl Limiter {
    pub fn allow(&self, key: String, max: u32, window_seconds: i64, now: i64) -> bool {
        let mut windows = self.windows.lock().expect("limiter lock");
        if windows.len() >= PRUNE_AT {
            windows.retain(|_, (end, _)| *end > now);
        }
        let entry = windows.entry(key).or_insert((now + window_seconds, 0));
        if entry.0 <= now {
            *entry = (now + window_seconds, 0);
        }
        entry.1 = entry.1.saturating_add(1);
        entry.1 <= max
    }
}

/// One IPv6 customer usually controls a whole /64, so count that as one source.
pub fn source_key(ip: IpAddr) -> String {
    match ip.to_canonical() {
        IpAddr::V4(ip) => ip.to_string(),
        IpAddr::V6(ip) => {
            let s = ip.segments();
            format!("{:x}:{:x}:{:x}:{:x}::/64", s[0], s[1], s[2], s[3])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window_blocks_after_max_and_then_reopens() {
        let limiter = Limiter::default();
        let hit = |now| limiter.allow("k".into(), 2, 60, now);
        assert!(hit(0));
        assert!(hit(1));
        assert!(!hit(59));
        assert!(hit(60));
        assert!(limiter.allow("other".into(), 2, 60, 59));
    }

    #[test]
    fn ipv6_neighbours_share_a_key_and_mapped_ipv4_matches_ipv4() {
        let key = |ip: &str| source_key(ip.parse().unwrap());
        assert_eq!(key("2001:db8:1:2::1"), key("2001:db8:1:2:ffff::9"));
        assert_ne!(key("2001:db8:1:2::1"), key("2001:db8:1:3::1"));
        assert_eq!(key("::ffff:192.0.2.1"), key("192.0.2.1"));
    }
}
