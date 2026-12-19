//! What a device's network took the last time (docs/LINK.md「第一帧的起步」): the rate a session's first key frame was
//! seen to arrive at, kept per device and network for the next session's first key frame — a TCP metrics cache for
//! the one burst a stream opens with. Process-wide (every endpoint of the process serves the same devices), in
//! memory only.

use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};

use crate::path::{PathInfo, PathKind};

/// How long what a session saw is good for: a phone's network a while later is another place, another cell.
const KEEP: Duration = Duration::from_secs(30 * 60);
const MAX_ENTRIES: usize = 256;

/// A round trip this much above the one a rate was seen at (× and +) is another network for this purpose: the same
/// carrier range from a weak cell, a congested hour. What was seen there isn't used.
const RTT_FACTOR: f64 = 1.5;
const RTT_SLACK: Duration = Duration::from_millis(30);

/// What a session's first key frame showed.
struct Seen {
    bps: u64,
    /// The session's round trip then.
    rtt: Option<Duration>,
    at: Instant,
}

static HINTS: LazyLock<Mutex<HashMap<String, Seen>>> = LazyLock::new(Default::default);

/// The network `device` is on, as this side sees it: the device and where its packets come from — the /16 of a public
/// IPv4 address, the /32 of an IPv6 one (a carrier's or a provider's range: the address itself changes from one
/// session to the next behind a carrier's NAT). None on a LAN (key frames burst there anyway), through a relay, or
/// with no path yet.
pub(crate) fn key(device: &str, path: &PathInfo) -> Option<String> {
    if !matches!(path.kind, PathKind::Direct | PathKind::Punched) || device.is_empty() {
        return None;
    }
    let addr: SocketAddr = path.remote.as_deref()?.parse().ok()?;
    let net = match addr.ip().to_canonical() {
        IpAddr::V4(v4) => format!("{}.{}", v4.octets()[0], v4.octets()[1]),
        IpAddr::V6(v6) => format!("{:x}:{:x}", v6.segments()[0], v6.segments()[1]),
    };
    Some(format!("{device} {net}"))
}

/// The rate remembered for `key` (bits/s), while it is fresh and the round trip now (`rtt`) is about the one it was
/// seen at.
pub(crate) fn get(key: &str, rtt: Option<Duration>) -> Option<u64> {
    get_at(key, rtt, Instant::now())
}

fn get_at(key: &str, rtt: Option<Duration>, now: Instant) -> Option<u64> {
    let hints = HINTS.lock().unwrap();
    let seen = hints.get(key)?;
    if now.saturating_duration_since(seen.at) >= KEEP {
        return None;
    }
    if let (Some(rtt), Some(then)) = (rtt, seen.rtt)
        && rtt > then.mul_f64(RTT_FACTOR) + RTT_SLACK
    {
        return None;
    }
    Some(seen.bps)
}

/// `rtt`: the session's round trip when its first key frame was measured.
pub(crate) fn put(key: String, bps: u64, rtt: Option<Duration>) {
    put_at(key, bps, rtt, Instant::now());
}

fn put_at(key: String, bps: u64, rtt: Option<Duration>, now: Instant) {
    let mut hints = HINTS.lock().unwrap();
    if hints.len() >= MAX_ENTRIES && !hints.contains_key(&key) {
        hints.retain(|_, h| now.saturating_duration_since(h.at) < KEEP);
        if hints.len() >= MAX_ENTRIES
            && let Some(oldest) = hints.iter().min_by_key(|(_, h)| h.at).map(|(k, _)| k.clone())
        {
            hints.remove(&oldest);
        }
    }
    hints.insert(key, Seen { bps, rtt, at: now });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn path(kind: PathKind, remote: &str) -> PathInfo {
        PathInfo { kind, remote: Some(remote.into()) }
    }

    #[test]
    fn the_key_is_the_device_and_the_range_its_packets_come_from() {
        let a = key("phone", &path(PathKind::Direct, "203.0.113.9:40000")).unwrap();
        assert_eq!(a, key("phone", &path(PathKind::Punched, "203.0.77.200:1234")).unwrap(), "the same /16");
        assert_ne!(a, key("phone", &path(PathKind::Direct, "198.51.100.7:40000")).unwrap());
        assert_ne!(a, key("tablet", &path(PathKind::Direct, "203.0.113.9:40000")).unwrap());
        assert_eq!(
            key("phone", &path(PathKind::Direct, "[2001:db8:1::7]:40000")),
            key("phone", &path(PathKind::Direct, "[2001:db8:ffff::9]:5")),
        );
        assert_eq!(
            key("phone", &path(PathKind::Direct, "[::ffff:203.0.113.9]:40000")).as_deref(),
            Some(a.as_str()),
            "an IPv4-mapped address is its IPv4 one"
        );
        assert_eq!(key("phone", &path(PathKind::Lan, "192.168.1.20:40000")), None);
        assert_eq!(key("phone", &path(PathKind::Relay, "https://relay.example.com/")), None);
        assert_eq!(key("phone", &PathInfo::none()), None);
        assert_eq!(key("", &path(PathKind::Direct, "203.0.113.9:40000")), None);
    }

    #[test]
    fn what_was_seen_is_kept_for_a_while() {
        let now = Instant::now();
        let k = "hints-test-device 203.0".to_string();
        assert_eq!(get_at(&k, None, now), None);
        put_at(k.clone(), 12_000_000, None, now);
        assert_eq!(get_at(&k, None, now + Duration::from_secs(60)), Some(12_000_000));
        put_at(k.clone(), 9_000_000, None, now + Duration::from_secs(120));
        assert_eq!(get_at(&k, None, now + KEEP), Some(9_000_000));
        assert_eq!(get_at(&k, None, now + Duration::from_secs(120) + KEEP), None);
    }

    #[test]
    fn a_much_longer_round_trip_is_another_network() {
        let now = Instant::now();
        let ms = Duration::from_millis;
        let k = "hints-test-rtt 203.0".to_string();
        put_at(k.clone(), 12_000_000, Some(ms(80)), now);
        assert_eq!(get_at(&k, Some(ms(60)), now), Some(12_000_000));
        assert_eq!(get_at(&k, Some(ms(150)), now), Some(12_000_000), "1.5 × 80 + 30");
        assert_eq!(get_at(&k, Some(ms(151)), now), None);
        assert_eq!(get_at(&k, Some(ms(650)), now), None, "the same carrier, a weak cell");
        assert_eq!(get_at(&k, None, now), Some(12_000_000), "no round trip known yet: what was seen");
    }
}
