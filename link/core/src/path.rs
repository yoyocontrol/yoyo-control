//! Which road a session's packets take, for logs and the UI: `relay`, `lan`, `direct` or `punched`, and the client's
//! network interface.

use std::{
    collections::HashSet,
    fmt,
    net::{IpAddr, SocketAddr},
    time::Duration,
};

use iroh::TransportAddr;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PathKind {
    /// Through a relay server.
    Relay,
    /// The remote address is private, link-local, loopback or ULA.
    Lan,
    /// A public address the client dialed (the server's advertised one) — on the server: the address the
    /// connection came from.
    Direct,
    /// A public address learned by NAT traversal.
    Punched,
    /// No path selected (yet).
    None,
}

impl PathKind {
    pub fn as_str(self) -> &'static str {
        match self {
            PathKind::Relay => "relay",
            PathKind::Lan => "lan",
            PathKind::Direct => "direct",
            PathKind::Punched => "punched",
            PathKind::None => "none",
        }
    }

    pub fn parse(s: &str) -> PathKind {
        match s {
            "relay" => PathKind::Relay,
            "lan" => PathKind::Lan,
            "direct" => PathKind::Direct,
            "punched" => PathKind::Punched,
            _ => PathKind::None,
        }
    }
}

impl fmt::Display for PathKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// The client's network interface (the app knows it, e.g. from `NWPathMonitor`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Iface {
    Wifi,
    Cellular,
    Wired,
    #[default]
    Other,
}

impl Iface {
    pub fn as_str(self) -> &'static str {
        match self {
            Iface::Wifi => "wifi",
            Iface::Cellular => "cellular",
            Iface::Wired => "wired",
            Iface::Other => "other",
        }
    }

    pub fn parse(s: &str) -> Iface {
        match s {
            "wifi" => Iface::Wifi,
            "cellular" => Iface::Cellular,
            "wired" => Iface::Wired,
            _ => Iface::Other,
        }
    }
}

impl fmt::Display for Iface {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// The selected path of a session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathInfo {
    pub kind: PathKind,
    /// `ip:port`, or the relay URL.
    pub remote: Option<String>,
}

impl PathInfo {
    pub fn none() -> Self {
        PathInfo { kind: PathKind::None, remote: None }
    }
}

/// Private (RFC 1918), loopback, link-local, ULA (fc00::/7), IPv4-mapped forms of those.
pub fn is_local_ip(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.is_private() || v4.is_loopback() || v4.is_link_local(),
        IpAddr::V6(v6) => {
            v6.is_loopback() || (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80
        }
    }
}

/// Classifies a remote transport address. `known` = public addresses that count as `direct` (the client's dial
/// hints; the server's first remote address); every other public one was punched.
pub fn classify(remote: &TransportAddr, known: &HashSet<SocketAddr>) -> PathInfo {
    match remote {
        TransportAddr::Relay(url) => PathInfo { kind: PathKind::Relay, remote: Some(url.to_string()) },
        TransportAddr::Ip(addr) => {
            let kind = if is_local_ip(addr.ip()) {
                PathKind::Lan
            } else if known.contains(addr) || known.iter().any(|k| k.ip().to_canonical() == addr.ip().to_canonical()) {
                PathKind::Direct
            } else {
                PathKind::Punched
            };
            PathInfo { kind, remote: Some(addr.to_string()) }
        }
        other => PathInfo { kind: PathKind::Direct, remote: Some(format!("{other:?}")) },
    }
}

/// How much lower a local path's RTT counts when picking the path data goes on: a public path (the computer's mapped
/// address, which the home router turns around — a hairpin) wins over a working local one only when the local one is
/// this much slower. Same-network sessions took the hairpin when its RTT came in first: the router's NAT dropped 11 %
/// of a key frame's burst, and the rate started at the internet's step instead of the LAN's (2026-12-16 traces).
pub const LAN_RTT_ADVANTAGE: Duration = Duration::from_millis(30);
/// IPv6's advantage within a tier (as iroh's default selector).
const IPV6_RTT_ADVANTAGE: Duration = Duration::from_millis(3);
/// A path of the same tier takes over only when it is this much better (as iroh's default: no flapping on jitter).
const RTT_SWITCHING_MIN: Duration = Duration::from_millis(5);

/// A path a session could send on: relays are the backup tier, every IP path is primary; local IP paths count
/// `LAN_RTT_ADVANTAGE` faster, IPv6 `IPV6_RTT_ADVANTAGE`.
pub fn path_sort_key(remote: &TransportAddr, rtt: Duration) -> (u8, i128) {
    let rtt = rtt.as_nanos() as i128;
    match remote {
        TransportAddr::Ip(addr) => {
            let mut biased = rtt;
            if is_local_ip(addr.ip()) {
                biased -= LAN_RTT_ADVANTAGE.as_nanos() as i128;
            }
            if addr.is_ipv6() && addr.ip().to_canonical().is_ipv6() {
                biased -= IPV6_RTT_ADVANTAGE.as_nanos() as i128;
            }
            (0, biased)
        }
        TransportAddr::Relay(_) => (1, rtt),
        _ => (0, rtt),
    }
}

/// Which of `paths` (remote, RTT) data should go on, given the current one: the lowest `path_sort_key`; within the
/// same tier only when it beats the current by `RTT_SWITCHING_MIN`. None: keep the current one.
pub fn pick_path(current: Option<usize>, paths: &[(TransportAddr, Duration)]) -> Option<usize> {
    let keys: Vec<_> = paths.iter().map(|(a, rtt)| path_sort_key(a, *rtt)).collect();
    let best = (0..keys.len()).min_by_key(|&i| keys[i])?;
    let Some(cur) = current else { return Some(best) };
    let (ct, cb) = keys[cur];
    let (bt, bb) = keys[best];
    if bt != ct || bb + (RTT_SWITCHING_MIN.as_nanos() as i128) <= cb { Some(best) } else { None }
}

/// iroh's path selector for Link: `pick_path` over the connection's open paths.
#[derive(Debug, Default)]
pub struct LinkPathSelector;

impl iroh::endpoint::transports::PathSelector for LinkPathSelector {
    fn select(
        &self,
        ctx: &iroh::endpoint::transports::PathSelectionContext<'_>,
    ) -> iroh::endpoint::transports::PathSelection {
        let mut selection = iroh::endpoint::transports::PathSelection::none();
        let mut data = Vec::new();
        let mut paths: Vec<(TransportAddr, Duration)> = Vec::new();
        let mut current = None;
        for psd in ctx.paths() {
            let Some(stats) = psd.stats() else { continue };
            let remote = match psd.network_path().remote() {
                iroh::endpoint::transports::Addr::Ip(a) => TransportAddr::Ip(a),
                iroh::endpoint::transports::Addr::Relay(url, _) => TransportAddr::Relay(url),
                _ => continue,
            };
            // one path per connection to the same address: the lowest RTT stands for the address
            if let Some(i) = data.iter().position(|d: &iroh::endpoint::transports::PathSelectionData<'_>| {
                d.network_path() == psd.network_path()
            }) {
                if stats.rtt < paths[i].1 {
                    paths[i].1 = stats.rtt;
                }
                continue;
            }
            if Some(psd.network_path()) == ctx.current() {
                current = Some(paths.len());
            }
            paths.push((remote, stats.rtt));
            data.push(psd);
        }
        if let Some(i) = pick_path(current, &paths) {
            selection.set(&data[i]);
        }
        selection
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> TransportAddr {
        TransportAddr::Ip(s.parse().unwrap())
    }

    #[test]
    fn kinds() {
        let hints: HashSet<SocketAddr> = ["93.184.216.34:47820".parse().unwrap()].into_iter().collect();
        assert_eq!(classify(&ip("192.168.1.10:47820"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("10.1.2.3:1"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("169.254.1.1:1"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("[fd7a:115c::1]:1"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("[fe80::1]:1"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("[::ffff:192.168.0.2]:1"), &hints).kind, PathKind::Lan);
        assert_eq!(classify(&ip("93.184.216.34:47820"), &hints).kind, PathKind::Direct);
        // same public address, another port (the router's mapping changed): still the address we dialed
        assert_eq!(classify(&ip("93.184.216.34:40000"), &hints).kind, PathKind::Direct);
        assert_eq!(classify(&ip("198.51.100.7:5000"), &hints).kind, PathKind::Punched);
        let relay = TransportAddr::Relay("https://r1.example.com./".parse().unwrap());
        assert_eq!(classify(&relay, &hints).kind, PathKind::Relay);
    }

    fn ms(v: u64) -> Duration {
        Duration::from_millis(v)
    }

    #[test]
    fn a_working_local_path_wins_over_the_hairpin() {
        let lan = ip("192.168.1.20:61126");
        let hairpin = ip("203.0.113.9:61126");
        let relay = TransportAddr::Relay("https://r1.example.com./".parse().unwrap());
        // no current path: the LAN even when the hairpin's RTT came in lower
        assert_eq!(pick_path(None, &[(hairpin.clone(), ms(6)), (lan.clone(), ms(9))]), Some(1));
        // on the hairpin: moves to the LAN at once
        assert_eq!(pick_path(Some(0), &[(hairpin.clone(), ms(6)), (lan.clone(), ms(9))]), Some(1));
        // on the LAN: stays
        assert_eq!(pick_path(Some(1), &[(hairpin.clone(), ms(6)), (lan.clone(), ms(9))]), None);
        // the LAN much slower (a stalled Wi-Fi path, measured): the hairpin
        assert_eq!(pick_path(Some(1), &[(hairpin.clone(), ms(8)), (lan.clone(), ms(60))]), Some(0));
        // relays only when nothing else
        assert_eq!(pick_path(None, &[(relay.clone(), ms(1)), (hairpin.clone(), ms(400))]), Some(1));
        assert_eq!(pick_path(None, &[(relay, ms(40))]), Some(0));
        assert_eq!(pick_path(None, &[]), None);
    }

    #[test]
    fn same_tier_keeps_iroh_stickiness() {
        let a = ip("198.51.100.7:5000");
        let b = ip("203.0.113.9:5000");
        assert_eq!(pick_path(Some(0), &[(a.clone(), ms(20)), (b.clone(), ms(16))]), None);
        assert_eq!(pick_path(Some(0), &[(a.clone(), ms(20)), (b.clone(), ms(15))]), Some(1));
        let v6 = ip("[2001:db8::1]:5000");
        assert_eq!(pick_path(None, &[(a, ms(10)), (v6, ms(12))]), Some(1));
    }
}
