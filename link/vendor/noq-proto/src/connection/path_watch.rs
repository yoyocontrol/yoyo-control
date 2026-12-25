//! uu patch: giving up on a path that stopped answering long before its idle timeout, and going back to it only
//! once it answers steadily.
//!
//! A path over which nothing comes back is closed by its idle timeout, 15 s and more: the application's data waits
//! on it all that time, though another path of the connection works. Here a path that carries data and leaves a
//! packet unanswered for [`SUSPECT_AFTER`] is suspected: it and every other path are asked for an answer. It is given up (closed
//! as timed out, which tells the peer over another path) once it has been silent for [`GIVE_UP_AFTER`] *and* another
//! path answered all along: when nothing answers (no other path, the radio is away, the process was held up) there
//! is nothing better to go to, and everything stays as it was.
//!
//! A path to an address that was given up lately is on probation when it opens again: it is asked for answers and carries
//! nothing, and [`PathEvent::Established`] waits, until it answered without a gap for a while (longer every time).
//!
//! Nothing here runs unless the congestion controller asks for it ([`Controller::path_watch`]).
//!
//! [`Controller::path_watch`]: crate::congestion::Controller::path_watch

use core::net::IpAddr;

use alloc::vec::Vec;
use tracing::debug;

use crate::{
    Duration, Event, Instant, TransportErrorCode,
    congestion::{PathWatch, PathWatchEvent},
};

use super::{
    Connection, PathAbandonReason, PathEvent, PathId, SpaceKind,
    spaces::OpenStatus,
    timer::{ConnTimer, Timer},
};

/// A packet unanswered this long, with nothing received meanwhile: the path is suspected. Also how long a path in
/// use may be quiet before it is pinged ([`PathWatch::active`]).
const SUSPECT_AFTER: Duration = Duration::from_millis(500);
/// How often the paths are asked while one is suspected ...
const PROBE_EVERY: Duration = Duration::from_millis(200);
/// ... and once none of them has answered for `GIVE_UP_AT_MOST` (the peer is away: a suspended phone).
const PROBE_SELDOM_EVERY: Duration = Duration::from_secs(1);
/// Silent this long, the path is given up (at least three of its PTOs, up to `GIVE_UP_AT_MOST`).
const GIVE_UP_AFTER: Duration = Duration::from_millis(1200);
const GIVE_UP_AT_MOST: Duration = Duration::from_secs(3);
/// The path must have been asked this long ago, and again since, with another path answering: after a pause of the
/// whole network the first answer comes over either path, and the others' follow within a moment.
const ASKED_FOR: Duration = Duration::from_millis(400);
/// The other path answers: it brought something this lately.
const OTHER_ANSWERED_WITHIN: Duration = Duration::from_millis(600);
/// A check this late means that the process itself was held up (suspended, starved): what it missed says nothing
/// about the paths.
const HELD_UP: Duration = Duration::from_millis(400);

/// The first probation; doubled with every failure in a row.
const PROBATION: Duration = Duration::from_secs(3);
const PROBATION_AT_MOST: Duration = Duration::from_secs(60);
/// A failure this old is forgotten.
const FAILURES_REMEMBERED: Duration = Duration::from_secs(300);
/// A path on probation is asked this often ...
const PROBATION_PROBE_EVERY: Duration = Duration::from_millis(500);
/// ... and starts over when it did not answer for this long.
const PROBATION_GAP: Duration = Duration::from_secs(1);
const FAILURES_KEPT: usize = 16;

/// The connection's part.
#[derive(Debug, Default)]
pub(super) struct PathWatchState {
    /// A path in use is suspected.
    suspicious: bool,
    /// When the paths were asked with another one answering, first.
    asked_since: Option<Instant>,
    /// When the next check was meant to run.
    due: Option<Instant>,
    failures: Vec<Failure>,
}

#[derive(Debug)]
struct Failure {
    remote: IpAddr,
    in_a_row: u32,
    last: Instant,
}

/// Each path's part.
#[derive(Debug)]
pub(super) struct PathLiveness {
    /// When a packet last arrived on the path.
    received_at: Instant,
    /// When the first ack-eliciting packet since then was sent.
    unanswered_since: Option<Instant>,
    /// Something arrived since the suspicion began.
    answered: bool,
    probation: Option<Probation>,
}

#[derive(Debug)]
struct Probation {
    lasts: Duration,
    steady_since: Instant,
}

impl PathLiveness {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            received_at: now,
            unanswered_since: None,
            answered: false,
            probation: None,
        }
    }

    pub(super) fn on_received(&mut self, now: Instant) {
        self.received_at = now;
        self.unanswered_since = None;
        self.answered = true;
    }

    pub(super) fn on_probation(&self) -> bool {
        self.probation.is_some()
    }

    fn unanswered_for(&self, now: Instant) -> Duration {
        self.unanswered_since
            .map_or(Duration::ZERO, |t| now.saturating_duration_since(t))
    }

    fn answers(&self, now: Instant) -> bool {
        self.answered
            && now.saturating_duration_since(self.received_at) <= OTHER_ANSWERED_WITHIN
    }
}

impl Connection {
    fn path_watch_policy(&self) -> Option<PathWatch> {
        if self.state.is_closed() || !self.is_multipath_negotiated() {
            return None;
        }
        self.paths.values().next()?.data.congestion.path_watch()
    }

    fn arm_path_watch(&mut self, now: Instant, at: Instant) {
        self.path_watch.due = Some(at);
        self.timers.set(
            Timer::Conn(ConnTimer::PathWatch),
            at,
            self.qlog.with_time(now),
        );
    }

    /// An ack-eliciting packet left on `path_id`.
    pub(super) fn path_watch_sent(&mut self, now: Instant, path_id: PathId) {
        let liveness = &mut self.path_data_mut(path_id).liveness;
        if liveness.unanswered_since.is_some() {
            return;
        }
        liveness.unanswered_since = Some(now);
        if self.path_watch.due.is_none() && self.path_watch_policy().is_some() {
            self.arm_path_watch(now, now + SUSPECT_AFTER);
        }
    }

    /// The paths that can carry data, on probation or not.
    fn live_paths(&self) -> Vec<PathId> {
        self.paths
            .iter()
            .filter(|(id, path)| {
                path.data.validated
                    && !self.abandoned_paths.contains(id)
                    && self.remote_cids.contains_key(id)
            })
            .map(|(id, _)| *id)
            .collect()
    }

    /// Asks for an answer on the path itself. A PING will not do: its ACK may come over any path, and comes over the
    /// one the peer prefers. A PATH_CHALLENGE is answered on the path it arrived on.
    fn probe_path(&mut self, path_id: PathId) {
        self.path_data_mut(path_id).pending_challenge = true;
    }

    /// Whether a question about the path, or the answer to the peer's, waits to be sent on it.
    pub(super) fn path_check_pending(&mut self, path_id: PathId) -> bool {
        if self.path_watch_policy().is_none() {
            return false;
        }
        let data = self.path_data(path_id);
        let (asks, network_path) = (data.pending_challenge, data.network_path);
        asks || self.spaces[SpaceKind::Data]
            .for_path(path_id)
            .pending_path_responses
            .has_pending_on_path(network_path)
    }

    pub(super) fn on_path_watch_timeout(&mut self, now: Instant) {
        let due = self.path_watch.due.take();
        let Some(policy) = self.path_watch_policy() else {
            return;
        };
        if due.is_some_and(|due| now.saturating_duration_since(due) > HELD_UP) {
            self.path_watch.suspicious = false;
            for path in self.paths.values_mut() {
                let liveness = &mut path.data.liveness;
                if liveness.unanswered_since.is_some() {
                    liveness.unanswered_since = Some(now);
                }
                if let Some(p) = &mut liveness.probation {
                    p.steady_since = now;
                }
            }
        }

        let on_probation = self.check_probations(now);
        let live = self.live_paths();
        if live.len() < 2 {
            // nowhere to go: the path's own timers decide, as ever
            self.path_watch.suspicious = false;
            return;
        }

        let in_use: Vec<PathId> = live
            .iter()
            .copied()
            .filter(|id| self.scheduling_info(*id).may_send_data)
            .collect();
        let suspects: Vec<PathId> = in_use
            .iter()
            .copied()
            .filter(|id| self.path_data(*id).liveness.unanswered_for(now) >= SUSPECT_AFTER)
            .collect();
        if suspects.is_empty() {
            self.path_watch.suspicious = false;
            let mut next = on_probation.then_some(now + PROBATION_PROBE_EVERY);
            for id in in_use {
                let liveness = &self.path_data(id).liveness;
                let at = match liveness.unanswered_since {
                    Some(sent) => sent + SUSPECT_AFTER,
                    None if !policy.active => continue,
                    None => {
                        let quiet_until = liveness.received_at + SUSPECT_AFTER;
                        if quiet_until <= now {
                            self.ping_path(id).ok();
                            now + SUSPECT_AFTER
                        } else {
                            quiet_until
                        }
                    }
                };
                next = Some(next.map_or(at, |n| n.min(at)));
            }
            if let Some(at) = next {
                self.arm_path_watch(now, at);
            }
            return;
        }

        if !self.path_watch.suspicious {
            self.path_watch.suspicious = true;
            for id in &live {
                self.path_data_mut(*id).liveness.answered = false;
            }
            self.path_watch.asked_since = None;
        }
        let other_answers = live
            .iter()
            .any(|id| !suspects.contains(id) && self.path_data(*id).liveness.answers(now));
        let asked = match (other_answers, self.path_watch.asked_since) {
            (true, Some(t)) => now.saturating_duration_since(t) >= ASKED_FOR,
            (true, None) => {
                self.path_watch.asked_since = Some(now);
                false
            }
            (false, _) => {
                self.path_watch.asked_since = None;
                false
            }
        };
        for id in suspects {
            if !asked {
                break;
            }
            let silent = self.path_data(id).liveness.unanswered_for(now);
            let limit = (self.pto(SpaceKind::Data, id) * 3).clamp(GIVE_UP_AFTER, GIVE_UP_AT_MOST);
            if silent < limit {
                continue;
            }
            let answering = |on_probation: bool| {
                live.iter().copied().find(|other| {
                    let liveness = &self.path_data(*other).liveness;
                    *other != id
                        && !self.abandoned_paths.contains(other)
                        && liveness.on_probation() == on_probation
                        && liveness.answers(now)
                })
            };
            if answering(false).is_some() {
                debug!(%id, ?silent, "path given up: it stopped answering, another one answers");
                let event = PathWatchEvent::GaveUp { silent };
                self.path_data_mut(id).congestion.on_path_watch(event);
                self.close_path_inner(now, id, PathAbandonReason::TimedOut)
                    .ok();
            } else if let Some(other) = answering(true) {
                // the path that failed before is the one that works now
                self.end_probation(other);
            }
        }
        let mut every = PROBE_SELDOM_EVERY;
        for id in live {
            if self.abandoned_paths.contains(&id) {
                continue;
            }
            self.probe_path(id);
            let liveness = &self.path_data(id).liveness;
            if liveness.unanswered_for(now) < GIVE_UP_AT_MOST
                || now.saturating_duration_since(liveness.received_at) < PROBE_SELDOM_EVERY
            {
                every = PROBE_EVERY;
            }
        }
        self.arm_path_watch(now, now + every);
    }

    /// A path ends: remembers a failure, and tells the controller why.
    pub(super) fn path_watch_closed(
        &mut self,
        now: Instant,
        path_id: PathId,
        reason: &PathAbandonReason,
    ) {
        if self.path_watch_policy().is_none() {
            return;
        }
        let established = matches!(
            self.spaces[SpaceKind::Data].for_path(path_id).open_status,
            OpenStatus::Informed
        );
        let (failed, event) = match reason {
            PathAbandonReason::TimedOut => (
                true,
                Some(PathWatchEvent::TimedOut {
                    silent: now
                        .saturating_duration_since(self.path_data(path_id).liveness.received_at),
                }),
            ),
            PathAbandonReason::RemoteAbandoned { error_code } => {
                let unstable =
                    TransportErrorCode::from(*error_code) == TransportErrorCode::PATH_UNSTABLE_OR_POOR;
                (unstable, Some(PathWatchEvent::PeerClosed { unstable }))
            }
            _ => (false, None),
        };
        // a path that never opened, or was on probation, was not in use: nothing to tell
        if !established {
            return;
        }
        if let Some(event) = event {
            self.path_data_mut(path_id).congestion.on_path_watch(event);
        }
        if failed {
            let remote = self.path_data(path_id).network_path.remote.ip();
            let failures = &mut self.path_watch.failures;
            failures.retain(|f| now.saturating_duration_since(f.last) < FAILURES_REMEMBERED);
            if let Some(f) = failures.iter_mut().find(|f| f.remote == remote) {
                f.in_a_row = f.in_a_row.saturating_add(1);
                f.last = now;
            } else {
                if failures.len() == FAILURES_KEPT {
                    failures.remove(0);
                }
                failures.push(Failure {
                    remote,
                    in_a_row: 1,
                    last: now,
                });
            }
        }
    }

    /// The path answered for the first time. True: it failed lately and is on probation, nobody is told about it yet.
    pub(super) fn begin_probation(&mut self, now: Instant, path_id: PathId) -> bool {
        if self.path_watch_policy().is_none() {
            return false;
        }
        if self.path_data(path_id).liveness.on_probation() {
            return true;
        }
        let remote = self.path_data(path_id).network_path.remote.ip();
        let Some(failure) = self.path_watch.failures.iter().find(|f| {
            f.remote == remote && now.saturating_duration_since(f.last) < FAILURES_REMEMBERED
        }) else {
            return false;
        };
        if !self.live_paths().iter().any(|id| *id != path_id) {
            return false;
        }
        let lasts =
            (PROBATION * (1 << (failure.in_a_row - 1).min(8))).min(PROBATION_AT_MOST);
        debug!(%path_id, ?lasts, "path on probation");
        let data = self.path_data_mut(path_id);
        data.liveness.received_at = now;
        data.liveness.probation = Some(Probation {
            lasts,
            steady_since: now,
        });
        data.congestion
            .on_path_watch(PathWatchEvent::OnProbation { lasts });
        self.arm_path_watch(now, now + PROBATION_PROBE_EVERY);
        true
    }

    /// Whether any path is still on probation.
    fn check_probations(&mut self, now: Instant) -> bool {
        let live = self.live_paths();
        let alone = !live
            .iter()
            .any(|id| !self.path_data(*id).liveness.on_probation());
        let mut any = false;
        for id in live {
            let liveness = &mut self.path_data_mut(id).liveness;
            let received_at = liveness.received_at;
            let Some(probation) = &mut liveness.probation else {
                continue;
            };
            if now.saturating_duration_since(received_at) > PROBATION_GAP {
                probation.steady_since = now;
            }
            if alone || now.saturating_duration_since(probation.steady_since) >= probation.lasts {
                self.end_probation(id);
            } else {
                any = true;
                self.probe_path(id);
            }
        }
        any
    }

    fn end_probation(&mut self, path_id: PathId) {
        let data = self.path_data_mut(path_id);
        if data.liveness.probation.take().is_none() {
            return;
        }
        data.congestion.on_path_watch(PathWatchEvent::Restored);
        self.path_established(path_id);
    }

    /// Tells the application that the path is open.
    pub(super) fn path_established(&mut self, path_id: PathId) {
        self.events
            .push_back(Event::Path(PathEvent::Established { id: path_id }));
        self.spaces[SpaceKind::Data].for_path(path_id).open_status = OpenStatus::Informed;
        if let Some(observed) = self.path_data(path_id).last_observed_addr_report.as_ref() {
            let addr = observed.socket_addr();
            self.events
                .push_back(Event::Path(PathEvent::ObservedAddr { id: path_id, addr }));
        }
    }
}
