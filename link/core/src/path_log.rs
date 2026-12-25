//! What a session's log says about its paths (docs/LINK.md「直连不通时换路」): when each path last brought something,
//! why the session changed path, and what the network interfaces did around it. The client's lines also travel to
//! the server in `link.stats`, so that one log holds both ends of a break. Addresses and interface names only, never
//! keys or tokens.

use std::{
    collections::{BTreeMap, VecDeque},
    sync::{Arc, Mutex, Weak},
    time::{Duration, Instant},
};

use iroh::Watcher as _;
use noq_proto::congestion::PathWatchEvent;

use crate::{
    log::debug,
    path::{Iface, PathInfo, PathKind},
};

/// The path in use is quiet this long while a picture is open: worth a line. (It is pinged after 0.5 s.)
const SILENT: Duration = Duration::from_secs(1);
/// A path that ended is still named in the next lines for this long.
const KEEP_ENDED: Duration = Duration::from_secs(5);
/// Network changes kept for the sessions to log, and lines kept for the peer.
const KEEP: usize = 16;
/// The peer's lines are bounded: this many a message, this long each.
pub(crate) const NOTES_PER_MESSAGE: usize = 8;
pub(crate) const NOTE_MAX: usize = 300;

fn secs(d: Duration) -> String {
    format!("{:.1} s", d.as_secs_f64())
}

fn name(p: &PathInfo) -> String {
    format!("{} ({})", p.kind, p.remote.as_deref().unwrap_or("?"))
}

/// The machine's network changes, kept by an endpoint for the logs of its sessions.
#[derive(Debug, Default)]
pub(crate) struct NetLog(Mutex<(u64, VecDeque<String>)>);

impl NetLog {
    /// Watches the interfaces until the endpoint is gone.
    pub(crate) fn watch(self: &Arc<Self>) {
        let log = Arc::downgrade(self);
        tokio::spawn(async move {
            let monitor = match netwatch::netmon::Monitor::new().await {
                Ok(m) => m,
                Err(e) => return debug!("link: interface changes are not logged: {e}"),
            };
            let mut states = monitor.interface_state();
            let mut old = Interfaces::from(states.get());
            loop {
                let Ok(state) = states.updated().await else { return };
                let new = Interfaces::from(state);
                let Some(log) = Weak::upgrade(&log) else { return };
                if let Some(line) = new.changes(&old) {
                    log.push(line);
                }
                old = new;
            }
        });
    }

    /// What the app said about the network (`Endpoint::network_changed`).
    pub(crate) fn app_said(&self, iface: Option<Iface>) {
        match iface {
            Some(i) => self.push(format!("the app reports a change, now on {i}")),
            None => self.push("the app reports a change".into()),
        }
    }

    fn push(&self, line: String) {
        let mut g = self.0.lock().unwrap();
        g.0 += 1;
        g.1.push_back(line);
        if g.1.len() > KEEP {
            g.1.pop_front();
        }
    }

    fn since(&self, seen: &mut u64) -> Vec<String> {
        let g = self.0.lock().unwrap();
        let new = (g.0 - *seen).min(g.1.len() as u64) as usize;
        *seen = g.0;
        g.1.iter().skip(g.1.len() - new).cloned().collect()
    }
}

/// The interfaces that are up with their addresses, and the one the default route goes over.
#[derive(Debug, Default, PartialEq)]
struct Interfaces {
    up: BTreeMap<String, Vec<String>>,
    default_route: Option<String>,
}

impl From<netwatch::interfaces::State> for Interfaces {
    fn from(s: netwatch::interfaces::State) -> Self {
        let up = s
            .interfaces
            .values()
            .filter(|i| i.is_up())
            .map(|i| {
                let mut addrs: Vec<String> = i.addrs().map(|a| a.addr().to_string()).collect();
                addrs.sort();
                (i.name().to_string(), addrs)
            })
            .collect();
        Interfaces { up, default_route: s.default_route_interface }
    }
}

impl Interfaces {
    fn changes(&self, old: &Interfaces) -> Option<String> {
        let mut parts = Vec::new();
        for name in self.up.keys().filter(|n| !old.up.contains_key(*n)) {
            parts.push(format!("{name} came up"));
        }
        for name in old.up.keys().filter(|n| !self.up.contains_key(*n)) {
            parts.push(format!("{name} went away"));
        }
        for (name, addrs) in &self.up {
            if old.up.get(name).is_some_and(|o| o != addrs) {
                parts.push(format!("{name} has other addresses"));
            }
        }
        if self.default_route != old.default_route {
            let or_none = |r: &Option<String>| r.clone().unwrap_or_else(|| "none".into());
            parts.push(format!("default route {} → {}", or_none(&old.default_route), or_none(&self.default_route)));
        }
        (!parts.is_empty()).then(|| parts.join(", "))
    }
}

struct Seen {
    info: PathInfo,
    packets: u64,
    last: Instant,
    ended: Option<Instant>,
}

/// One session's paths, looked at ten times a second.
pub(crate) struct PathLog {
    net: Arc<NetLog>,
    net_seen: u64,
    paths: Vec<Seen>,
    /// The path in use went silent (logged).
    silent: Option<PathInfo>,
    /// Why the last path ended, until the change of path is logged.
    why: Option<(Instant, String)>,
}

impl PathLog {
    pub(crate) fn new(net: Arc<NetLog>) -> Self {
        let net_seen = net.0.lock().unwrap().0;
        PathLog { net, net_seen, paths: Vec::new(), silent: None, why: None }
    }

    /// `open`: every open path with the number of packets received on it; `selected`: the one in use; `watching`: a
    /// video stream is open. The lines to log.
    pub(crate) fn look(
        &mut self,
        now: Instant,
        open: Vec<(PathInfo, u64)>,
        selected: &PathInfo,
        watching: bool,
        events: Vec<(Instant, PathWatchEvent)>,
    ) -> Vec<String> {
        let mut lines: Vec<String> =
            self.net.since(&mut self.net_seen).into_iter().map(|l| format!("network: {l}")).collect();
        for seen in &mut self.paths {
            if !open.iter().any(|(i, _)| *i == seen.info) {
                seen.ended.get_or_insert(now);
            }
        }
        self.paths.retain(|s| s.ended.is_none_or(|t| now.duration_since(t) < KEEP_ENDED));
        for (info, packets) in open {
            match self.paths.iter_mut().find(|s| s.info == info) {
                Some(s) => {
                    if s.packets != packets {
                        s.packets = packets;
                        s.last = now;
                    }
                    s.ended = None;
                }
                None => self.paths.push(Seen { info, packets, last: now, ended: None }),
            }
        }
        for (at, event) in events {
            match event {
                PathWatchEvent::GaveUp { silent } => {
                    self.why = Some((at, format!("no answer for {}, another path answers", secs(silent))));
                }
                PathWatchEvent::TimedOut { silent } => {
                    // (after `GaveUp`: the same end)
                    if self.why.as_ref().is_none_or(|(t, _)| at.duration_since(*t) > Duration::from_millis(100)) {
                        self.why = Some((at, format!("nothing received for {}", secs(silent))));
                    }
                }
                PathWatchEvent::PeerClosed { unstable } => {
                    let why = if unstable { "the peer gave it up" } else { "the peer closed it" };
                    self.why = Some((at, why.into()));
                }
                PathWatchEvent::OnProbation { lasts } => lines.push(format!(
                    "path: one that failed answers again, watched for {} before it is used",
                    secs(lasts)
                )),
                PathWatchEvent::Restored => lines.push("path: it answers steadily, may be used again".into()),
                _ => {}
            }
        }
        if let Some(s) = self.paths.iter().find(|s| s.info == *selected && s.ended.is_none()) {
            let quiet = now.duration_since(s.last);
            if self.silent.as_ref() == Some(&s.info) {
                if quiet < SILENT {
                    lines.push(format!("path: {} answers again", name(&s.info)));
                    self.silent = None;
                }
            } else if watching && quiet >= SILENT {
                lines.push(format!("path: {} is silent; last received: {}", name(&s.info), self.last_received(now)));
                self.silent = Some(selected.clone());
            }
        }
        lines
    }

    /// The session changed path: the line that says why.
    pub(crate) fn changed(&mut self, now: Instant, old: &PathInfo, new: &PathInfo) -> String {
        let why = match self.why.take() {
            Some((t, why)) if now.duration_since(t) < KEEP_ENDED => why,
            _ if old.kind == PathKind::None => "first path".into(),
            _ => "a better path opened".into(),
        };
        self.silent = None;
        format!("path: {} → {}: {why}; last received: {}", name(old), name(new), self.last_received(now))
    }

    fn last_received(&self, now: Instant) -> String {
        let mut list = Vec::new();
        for s in &self.paths {
            list.push(format!("{} {} ago", name(&s.info), secs(now.duration_since(s.last))));
        }
        if list.is_empty() { "-".into() } else { list.join(", ") }
    }
}

/// The client's lines on their way to the server (`link.stats`'s `pathLog`).
#[derive(Debug, Default)]
pub(crate) struct Notes(Mutex<VecDeque<String>>);

impl Notes {
    pub(crate) fn push(&self, line: String) {
        let mut g = self.0.lock().unwrap();
        g.push_back(line);
        if g.len() > KEEP {
            g.pop_front();
        }
    }

    pub(crate) fn take(&self) -> Vec<String> {
        let mut g = self.0.lock().unwrap();
        let n = g.len().min(NOTES_PER_MESSAGE);
        g.drain(..n).collect()
    }

    /// A peer's lines, made fit for a log: few, short, one line each.
    pub(crate) fn from_peer(message: &serde_json::Map<String, serde_json::Value>) -> Vec<String> {
        let Some(list) = message.get("pathLog").and_then(|v| v.as_array()) else { return Vec::new() };
        list.iter()
            .take(NOTES_PER_MESSAGE)
            .filter_map(|v| v.as_str())
            .map(|s| s.chars().filter(|c| !c.is_control()).take(NOTE_MAX).collect())
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn path(kind: PathKind, remote: &str) -> PathInfo {
        PathInfo { kind, remote: Some(remote.into()) }
    }

    #[test]
    fn a_change_of_path_says_why_and_when_each_path_was_last_heard() {
        let t0 = Instant::now();
        let at = |ms: u64| t0 + Duration::from_millis(ms);
        let (lan, relay) = (path(PathKind::Lan, "192.0.2.1:7"), path(PathKind::Relay, "https://relay.example"));
        let mut log = PathLog::new(Arc::default());
        let both = |a, b| vec![(lan.clone(), a), (relay.clone(), b)];
        assert!(log.look(at(0), both(1, 1), &lan, true, vec![]).is_empty());
        assert!(log.look(at(900), both(1, 2), &lan, true, vec![]).is_empty());
        let l = log.look(at(1000), both(1, 3), &lan, true, vec![]);
        assert_eq!(l.len(), 1, "{l:?}");
        assert!(l[0].starts_with("path: lan (192.0.2.1:7) is silent"), "{l:?}");
        assert!(log.look(at(1100), both(1, 3), &lan, true, vec![]).is_empty(), "said once");
        let silent = Duration::from_millis(1300);
        let events =
            vec![(at(1300), PathWatchEvent::GaveUp { silent }), (at(1300), PathWatchEvent::TimedOut { silent })];
        assert!(log.look(at(1300), vec![(relay.clone(), 4)], &lan, true, events).is_empty());
        assert_eq!(
            log.changed(at(1300), &lan, &relay),
            "path: lan (192.0.2.1:7) → relay (https://relay.example): no answer for 1.3 s, another path answers; \
             last received: lan (192.0.2.1:7) 1.3 s ago, relay (https://relay.example) 0.0 s ago"
        );
    }

    #[test]
    fn a_still_session_is_not_called_silent_without_a_picture() {
        let t0 = Instant::now();
        let lan = path(PathKind::Lan, "192.0.2.1:7");
        let mut log = PathLog::new(Arc::default());
        log.look(t0, vec![(lan.clone(), 1)], &lan, false, vec![]);
        assert!(log.look(t0 + Duration::from_secs(4), vec![(lan.clone(), 1)], &lan, false, vec![]).is_empty());
    }

    #[test]
    fn interface_changes_are_named() {
        let of = |names: &[&str], route: &str| Interfaces {
            up: names.iter().map(|n| (n.to_string(), vec![])).collect(),
            default_route: Some(route.into()),
        };
        let old = of(&["en0", "utun5"], "en0");
        assert_eq!(old.changes(&old), None);
        assert_eq!(of(&["en0"], "en0").changes(&old).unwrap(), "utun5 went away");
        assert_eq!(of(&["en0", "utun5", "en8"], "en8").changes(&old).unwrap(), "en8 came up, default route en0 → en8");
        let net = NetLog::default();
        let mut seen = 0;
        net.push("a".into());
        assert_eq!(net.since(&mut seen), ["a"]);
        assert!(net.since(&mut seen).is_empty());
    }

    #[test]
    fn a_peers_lines_are_bounded() {
        let long = "x".repeat(1000);
        let v = serde_json::json!({ "pathLog": ["a\nb", long, 3, "4", "5", "6", "7", "8", "9", "10"] });
        let l = Notes::from_peer(v.as_object().unwrap());
        assert_eq!(l[0], "ab");
        assert_eq!(l[1].len(), NOTE_MAX);
        assert!(l.len() <= NOTES_PER_MESSAGE);
        assert!(Notes::from_peer(serde_json::json!({}).as_object().unwrap()).is_empty());
    }
}
