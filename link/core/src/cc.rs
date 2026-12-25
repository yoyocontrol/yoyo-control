//! `MediaCc`: the QUIC congestion controller of every path of a session (docs/LINK.md「Congestion control」).
//!
//! Two windows; with no video stream open the larger one wins, with one the media window alone decides:
//!
//! - media: the media layer's rate controller owns the video rate; QUIC must neither become the bottleneck that
//!   stalls video nor build a queue of its own. So this window follows the rate controller's target:
//!   `max(2 × target × srtt, 16 × MTU)`. A loss on its own does not shrink it (FEC covers random loss; the rate
//!   controller reacts to delay). Persistent congestion (noq's signal: everything in flight lost for a while) drops
//!   the target to its floor, which takes the window to its minimum, and is counted so the rate controller can
//!   restart.
//! - bulk: a standard controller (noq's BBRv3) sees every event too. With only video in flight it is app-limited and
//!   stays small; a bulk transfer (an RPC download / upload) lets it probe the path, so bulk data is no longer held
//!   to `2 × target` (7 Mbps with no video) whatever the link. While its window is the larger one its pacing rate
//!   paces the path, which keeps the bottleneck queue short. Not while video is open: the queue BBR keeps (its
//!   probing) reads as congestion to the media layer's delay-based rate controller, which gives its bitrate up to
//!   the transfer (measured: 60 → 10 fps, not back for long after); bulk data beside video stays at the media
//!   window, as before.

use std::{
    any::Any,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use iroh::endpoint::{Controller, ControllerFactory, ControllerMetrics, RttEstimator};
use noq_proto::congestion::{Bbr3Config, PathWatch, PathWatchEvent};

/// Start rate (StreamFlow's): 3.5 Mbps.
pub const DEFAULT_TARGET_BPS: u64 = 3_500_000;
/// Floor of the rate controller: 300 kbps.
pub const FLOOR_TARGET_BPS: u64 = 300_000;
/// The window never goes below this many full packets.
pub const MIN_WINDOW_PACKETS: u64 = 16;

/// The target bitrate shared by the rate controller (writer) and every path's `MediaCc` (readers) of one session.
///
/// With the media layer attached (`with_media`, every server session) the target is its rate controller's
/// `TargetRate`; `set` is then a floor beside it (`max(set, rate controller)`; 0 by default). Without it (`new`) the
/// value is whatever `set` says. It sizes the media window only: bulk transfers get their window from `MediaCc`'s
/// bulk controller and need nothing set here.
#[derive(Debug, Clone)]
pub struct TargetBitrate(Arc<TargetInner>);

#[derive(Debug)]
struct TargetInner {
    bps: AtomicU64,
    media: Option<uu_link_media::TargetRate>,
    floor_bps: AtomicU64,
    persistent_congestion: AtomicU64,
    /// The lowest `now − sent` among the packets acked since it was last taken (µs; `u64::MAX`: none).
    rtt_floor_us: AtomicU64,
    /// The session's open video streams (a bit per stream number).
    video: [AtomicU64; 4],
    /// A session of bulk data alone (an exit's): no media window beside the bulk controller's.
    bulk_only: std::sync::atomic::AtomicBool,
    /// Silent paths are left to their idle timeout (`set_path_watch`).
    path_watch_off: AtomicBool,
    /// What the path watch did, for the session's log.
    path_events: Mutex<Vec<(Instant, PathWatchEvent)>>,
}

impl Default for TargetBitrate {
    fn default() -> Self {
        TargetBitrate::new(DEFAULT_TARGET_BPS)
    }
}

impl TargetBitrate {
    pub fn new(bps: u64) -> Self {
        TargetBitrate(Arc::new(TargetInner {
            bps: AtomicU64::new(bps.max(1)),
            media: None,
            floor_bps: AtomicU64::new(FLOOR_TARGET_BPS),
            persistent_congestion: AtomicU64::new(0),
            rtt_floor_us: AtomicU64::new(u64::MAX),
            video: Default::default(),
            bulk_only: Default::default(),
            path_watch_off: Default::default(),
            path_events: Default::default(),
        }))
    }

    /// Follows the media layer's rate controller.
    pub fn with_media(rate: uu_link_media::TargetRate) -> Self {
        TargetBitrate(Arc::new(TargetInner {
            bps: AtomicU64::new(0),
            media: Some(rate),
            floor_bps: AtomicU64::new(FLOOR_TARGET_BPS),
            persistent_congestion: AtomicU64::new(0),
            rtt_floor_us: AtomicU64::new(u64::MAX),
            video: Default::default(),
            bulk_only: Default::default(),
            path_watch_off: Default::default(),
            path_events: Default::default(),
        }))
    }

    /// The session carries bulk data alone (an exit session's flows): the bulk controller decides everything. The
    /// media window follows a target nobody steers there (the start rate, 2 x 3.5 Mbps a round trip, whatever the
    /// path carries): on a slow path that is no congestion control at all.
    pub fn set_bulk_only(&self, on: bool) {
        self.0.bulk_only.store(on, Ordering::Relaxed);
    }

    pub fn bulk_only(&self) -> bool {
        self.0.bulk_only.load(Ordering::Relaxed)
    }

    /// Whether a path that stops answering is given up early (docs/LINK.md「直连不通时换路」); on by default.
    pub fn set_path_watch(&self, on: bool) {
        self.0.path_watch_off.store(!on, Ordering::Relaxed);
    }

    /// What the path watch did since the last call.
    pub(crate) fn take_path_events(&self) -> Vec<(Instant, PathWatchEvent)> {
        std::mem::take(&mut *self.0.path_events.lock().unwrap())
    }

    /// Bits per second.
    pub fn get(&self) -> u64 {
        let own = self.0.bps.load(Ordering::Relaxed);
        match &self.0.media {
            Some(m) => own.max(m.window_bps()).max(1),
            None => own.max(1),
        }
    }

    /// The target (without the media layer) or a floor beside the rate controller's (with it).
    pub fn set(&self, bps: u64) {
        self.0.bps.store(bps, Ordering::Relaxed);
    }

    pub fn follows_media(&self) -> bool {
        self.0.media.is_some()
    }

    pub fn floor(&self) -> u64 {
        self.0.floor_bps.load(Ordering::Relaxed)
    }

    pub fn set_floor(&self, bps: u64) {
        self.0.floor_bps.store(bps.max(1), Ordering::Relaxed);
    }

    /// How many times a path saw persistent congestion (the rate controller restarts from the floor when it grows).
    pub fn persistent_congestion_events(&self) -> u64 {
        self.0.persistent_congestion.load(Ordering::Relaxed)
    }

    /// The lowest round trip among the packets acked since the last call (any path's; the selected one carries the
    /// traffic), `now − sent` as the acks came in: the peer's ack delay is in it, and left out again by taking the
    /// lowest. None: nothing was acked. The media layer's rate controller tells a queue from clocks running at
    /// different rates with it (`uu_link_media::RateConfig::rtt_queue_slack`).
    pub fn take_rtt_floor(&self) -> Option<Duration> {
        let us = self.0.rtt_floor_us.swap(u64::MAX, Ordering::Relaxed);
        (us != u64::MAX).then(|| Duration::from_micros(us))
    }

    /// Video stream `stream` of the session opened / closed (`Session::open_video`, `close_video`). While any is
    /// open the media window alone decides (`MediaCc`).
    pub fn set_video_open(&self, stream: u8, open: bool) {
        let (word, bit) = (&self.0.video[stream as usize / 64], 1u64 << (stream % 64));
        if open {
            word.fetch_or(bit, Ordering::Relaxed);
        } else {
            word.fetch_and(!bit, Ordering::Relaxed);
        }
    }

    /// Whether a video stream of the session is open.
    pub fn video_open(&self) -> bool {
        self.0.video.iter().any(|w| w.load(Ordering::Relaxed) != 0)
    }

    fn on_round_trip(&self, rtt: Duration) {
        self.0.rtt_floor_us.fetch_min((rtt.as_micros() as u64).min(u64::MAX - 1), Ordering::Relaxed);
    }

    fn on_persistent_congestion(&self) {
        // without the media layer: straight to the floor; with it the session tells the rate controller, and an
        // app floor is dropped
        let to = if self.0.media.is_some() { 0 } else { self.floor() };
        self.0.bps.store(to, Ordering::Relaxed);
        self.0.persistent_congestion.fetch_add(1, Ordering::Relaxed);
    }
}

/// Builds a `MediaCc` for each new path of the connections it is configured on.
pub struct MediaCcFactory {
    target: TargetBitrate,
    bulk: Arc<dyn ControllerFactory + Send + Sync>,
}

impl MediaCcFactory {
    /// With BBRv3 as the bulk controller.
    pub fn new(target: TargetBitrate) -> Self {
        MediaCcFactory { target, bulk: Arc::new(Bbr3Config::default()) }
    }

    /// With another bulk controller.
    pub fn with_bulk(target: TargetBitrate, bulk: Arc<dyn ControllerFactory + Send + Sync>) -> Self {
        MediaCcFactory { target, bulk }
    }
}

impl std::fmt::Debug for MediaCcFactory {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MediaCcFactory").field("target", &self.target).finish_non_exhaustive()
    }
}

impl ControllerFactory for MediaCcFactory {
    fn build(self: Arc<Self>, now: Instant, current_mtu: u16) -> Box<dyn Controller> {
        let bulk = self.bulk.clone().build(now, current_mtu);
        Box::new(MediaCc::with_bulk(self.target.clone(), current_mtu, bulk))
    }
}

#[derive(Debug)]
pub struct MediaCc {
    target: TargetBitrate,
    mtu: u16,
    srtt: Duration,
    /// Sees every event but the losses `loss` holds back; its window, and then its pacing, take over while its
    /// window is the larger one.
    bulk: Box<dyn Controller>,
    loss: LossGate,
    /// The path is being watched before it is used again: it carries probes only, and losing those says nothing
    /// about the path the video is on.
    on_probation: bool,
}

impl Clone for MediaCc {
    fn clone(&self) -> Self {
        MediaCc {
            target: self.target.clone(),
            mtu: self.mtu,
            srtt: self.srtt,
            bulk: self.bulk.clone_box(),
            loss: self.loss,
            on_probation: self.on_probation,
        }
    }
}

/// Before the first RTT sample: the initial RTT every connection is configured with (`endpoint::transport_config`).
pub const INITIAL_RTT: Duration = Duration::from_millis(100);

/// The loss rate up to which losses are the path's own (radio, a lossy line) and kept from the bulk controller.
pub const LOSS_TOLERANCE: f64 = 0.20;
/// The loss rate is an average over about this many packets: long enough that a burst (a fade of 20–30 packets)
/// is not a rate.
const LOSS_PACKETS: f64 = 512.0;

/// Which losses the bulk controller hears of. BBRv3 takes a round with more than 2 % loss as "too much in flight"
/// and cuts; on a path that loses that much whatever is sent (cellular, a long lossy line: 3–5 % is ordinary there)
/// it cuts round after round down to nothing, though the path would carry the rate. So the losses stay with QUIC's
/// loss recovery, and the controller keeps its model (bandwidth x round trip) — until the loss rate says the path
/// is being overrun (a shallow queue overflowing under its probing, a policer): from `LOSS_TOLERANCE` on it hears
/// every loss, as designed.
#[derive(Debug, Clone, Copy, Default)]
struct LossGate {
    /// Share of the last ~`LOSS_PACKETS` packets that were lost.
    rate: f64,
}

impl LossGate {
    fn on_packet(&mut self, lost: bool) {
        self.rate += ((lost as u8 as f64) - self.rate) / LOSS_PACKETS;
    }

    fn congested(&self) -> bool {
        self.rate >= LOSS_TOLERANCE
    }
}

impl MediaCc {
    /// With BBRv3 as the bulk controller.
    pub fn new(target: TargetBitrate, mtu: u16) -> Self {
        let bulk = Arc::new(Bbr3Config::default()).build(Instant::now(), mtu);
        MediaCc::with_bulk(target, mtu, bulk)
    }

    pub fn with_bulk(target: TargetBitrate, mtu: u16, bulk: Box<dyn Controller>) -> Self {
        MediaCc { target, mtu, srtt: INITIAL_RTT, bulk, loss: LossGate::default(), on_probation: false }
    }

    /// `max(2 × target × srtt, 16 × MTU)` in bytes: the media window.
    pub fn window_for(target_bps: u64, srtt: Duration, mtu: u16) -> u64 {
        let bdp2 = (2.0 * target_bps as f64 / 8.0 * srtt.as_secs_f64()) as u64;
        bdp2.max(MIN_WINDOW_PACKETS * mtu as u64)
    }

    /// The window that follows the rate controller's target (a session of bulk data alone: its floor).
    pub fn media_window(&self) -> u64 {
        if self.target.bulk_only() {
            return MIN_WINDOW_PACKETS * self.mtu as u64;
        }
        MediaCc::window_for(self.target.get(), self.srtt, self.mtu)
    }

    /// The bulk controller's window.
    pub fn bulk_window(&self) -> u64 {
        self.bulk.window()
    }

    /// Whether the bulk controller's window and pacing are the path's: its window is the larger one and no video
    /// stream is open (with video the media window alone decides: BBR's queue would have the rate controller give
    /// up its bitrate to the bulk transfer).
    fn bulk_leads(&self, media_window: u64, bulk_window: u64) -> bool {
        bulk_window > media_window && !self.target.video_open()
    }
}

impl Controller for MediaCc {
    /// Pings of its own only while a picture is open; otherwise a path is looked at when it leaves something
    /// unanswered.
    fn path_watch(&self) -> Option<PathWatch> {
        let off = self.target.0.path_watch_off.load(Ordering::Relaxed);
        (!off).then(|| PathWatch { active: self.target.video_open() })
    }

    fn on_path_watch(&mut self, event: PathWatchEvent) {
        match event {
            PathWatchEvent::OnProbation { .. } => self.on_probation = true,
            PathWatchEvent::Restored => self.on_probation = false,
            _ => {}
        }
        let mut events = self.target.0.path_events.lock().unwrap();
        // (taken ten times a second; bounded for a session that is not running yet)
        if events.len() < 32 {
            events.push((Instant::now(), event));
        }
    }

    fn on_sent(&mut self, now: Instant, bytes: u64, largest_pn: u64) {
        self.bulk.on_sent(now, bytes, largest_pn);
    }

    fn on_packet_sent(&mut self, now: Instant, bytes: u16, pn: u64) {
        self.bulk.on_packet_sent(now, bytes, pn);
    }

    fn on_cwnd_limited(&mut self) {
        self.bulk.on_cwnd_limited();
    }

    fn on_ack(&mut self, now: Instant, sent: Instant, bytes: u64, pn: u64, app_limited: bool, rtt: &RttEstimator) {
        self.loss.on_packet(false);
        self.srtt = rtt.get();
        self.target.on_round_trip(now.saturating_duration_since(sent));
        self.bulk.on_ack(now, sent, bytes, pn, app_limited, rtt);
    }

    fn on_end_acks(&mut self, now: Instant, in_flight: u64, app_limited: bool, largest_packet_num_acked: Option<u64>) {
        self.bulk.on_end_acks(now, in_flight, app_limited, largest_packet_num_acked);
    }

    fn on_congestion_event(
        &mut self,
        now: Instant,
        sent: Instant,
        is_persistent_congestion: bool,
        is_ecn: bool,
        lost_bytes: u64,
        largest_lost_pn: u64,
    ) {
        if is_persistent_congestion && !self.on_probation {
            self.target.on_persistent_congestion();
        }
        // (an ECN mark and persistent congestion are congestion whatever the loss rate)
        if is_persistent_congestion || is_ecn || self.loss.congested() {
            self.bulk.on_congestion_event(now, sent, is_persistent_congestion, is_ecn, lost_bytes, largest_lost_pn);
        }
    }

    fn on_packet_lost(&mut self, lost_bytes: u16, pn: u64, now: Instant) {
        self.loss.on_packet(true);
        if self.loss.congested() {
            self.bulk.on_packet_lost(lost_bytes, pn, now);
        }
    }

    fn on_spurious_congestion_event(&mut self) {
        self.bulk.on_spurious_congestion_event();
    }

    fn on_mtu_update(&mut self, new_mtu: u16) {
        self.mtu = new_mtu;
        self.bulk.on_mtu_update(new_mtu);
    }

    fn on_ack_frequency_update(&mut self, ack_eliciting_threshold: u64, requested_max_ack_delay: Duration) {
        self.bulk.on_ack_frequency_update(ack_eliciting_threshold, requested_max_ack_delay);
    }

    fn window(&self) -> u64 {
        let (media, bulk) = (self.media_window(), self.bulk.window());
        if self.bulk_leads(media, bulk) { bulk } else { media }
    }

    fn metrics(&self) -> ControllerMetrics {
        let media = self.media_window();
        let bulk = self.bulk.metrics();
        let mut m = ControllerMetrics::default();
        if self.bulk_leads(media, bulk.congestion_window) {
            // BBR keeps the bottleneck queue short through its pacing rate
            m.congestion_window = bulk.congestion_window;
            m.ssthresh = bulk.ssthresh;
            m.pacing_rate = bulk.pacing_rate;
            m.send_quantum = bulk.send_quantum;
        } else {
            // noq paces the window over srtt
            m.congestion_window = media;
        }
        m.bandwidth_estimate = Some(self.target.get().max(bulk.bandwidth_estimate.unwrap_or(0)));
        m
    }

    fn clone_box(&self) -> Box<dyn Controller> {
        Box::new(self.clone())
    }

    fn initial_window(&self) -> u64 {
        let media = if self.target.bulk_only() {
            MIN_WINDOW_PACKETS * self.mtu as u64
        } else {
            MediaCc::window_for(self.target.get(), INITIAL_RTT, self.mtu)
        };
        let (media, bulk) = (media, self.bulk.initial_window());
        if self.bulk_leads(media, bulk) { bulk } else { media }
    }

    fn into_any(self: Box<Self>) -> Box<dyn Any> {
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_path_on_probation_does_not_cut_the_sessions_rate() {
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        let mut cc = MediaCc::new(target.clone(), 1200);
        let now = Instant::now();
        cc.on_path_watch(PathWatchEvent::OnProbation { lasts: Duration::from_secs(3) });
        cc.on_congestion_event(now, now, true, false, 1200, 1);
        assert_eq!(target.persistent_congestion_events(), 0);
        cc.on_path_watch(PathWatchEvent::Restored);
        cc.on_congestion_event(now, now, true, false, 1200, 2);
        assert_eq!(target.persistent_congestion_events(), 1);
        assert_eq!(target.take_path_events().len(), 2);
    }

    #[test]
    fn the_paths_are_pinged_only_while_a_picture_is_open() {
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        let cc = MediaCc::new(target.clone(), 1200);
        assert_eq!(cc.path_watch(), Some(PathWatch { active: false }));
        target.set_video_open(1, true);
        assert_eq!(cc.path_watch(), Some(PathWatch { active: true }));
        target.set_path_watch(false);
        assert_eq!(cc.path_watch(), None);
    }

    #[test]
    fn the_round_trip_floor_is_the_lowest_ack_since_it_was_taken() {
        // what `MediaCc::on_ack` reports (`now − sent`; noq's `RttEstimator` can't be built here)
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        assert_eq!(target.take_rtt_floor(), None);
        for ms in [30, 25, 6, 28] {
            target.on_round_trip(Duration::from_millis(ms));
        }
        assert_eq!(target.take_rtt_floor(), Some(Duration::from_millis(6)));
        assert_eq!(target.take_rtt_floor(), None);
        // every path's controller reports into the session's one target
        let other_path = target.clone();
        other_path.on_round_trip(Duration::from_millis(40));
        target.on_round_trip(Duration::from_millis(9));
        assert_eq!(target.take_rtt_floor(), Some(Duration::from_millis(9)));
    }

    impl MediaCcFactory {
        fn into_arc_build(self) -> Box<dyn Controller> {
            Arc::new(self).build(Instant::now(), 1200)
        }
    }

    fn now() -> Instant {
        Instant::now()
    }

    #[test]
    fn window_follows_target_and_rtt() {
        // 8 Mbps × 50 ms × 2 = 100 kB
        assert_eq!(MediaCc::window_for(8_000_000, Duration::from_millis(50), 1200), 100_000);
        // tiny target / LAN RTT: the 16-packet floor
        assert_eq!(MediaCc::window_for(300_000, Duration::from_millis(2), 1200), 16 * 1200);
    }

    #[test]
    fn random_loss_keeps_the_window_persistent_congestion_floors_it() {
        let target = TargetBitrate::new(8_000_000);
        let factory = Arc::new(MediaCcFactory::new(target.clone()));
        let mut cc = factory.build(now(), 1200);
        let w0 = cc.window();
        cc.on_congestion_event(now(), now(), false, false, 1200, 7);
        assert_eq!(cc.window(), w0, "a random loss must not shrink the window");
        assert_eq!(target.get(), 8_000_000);

        // the rate controller lowers the target: the window follows at once
        target.set(4_000_000);
        assert!(cc.window() < w0);

        cc.on_congestion_event(now(), now(), true, false, 12_000, 9);
        assert_eq!(target.get(), FLOOR_TARGET_BPS);
        assert_eq!(target.persistent_congestion_events(), 1);
        assert_eq!(cc.window(), MediaCc::window_for(FLOOR_TARGET_BPS, INITIAL_RTT, 1200));
    }

    #[test]
    fn follows_the_media_rate_with_an_app_floor() {
        let rate = uu_link_media::TargetRate::new(6_000_000);
        let t = TargetBitrate::with_media(rate);
        assert!(t.follows_media());
        assert_eq!(t.get(), 6_000_000);
        t.set(10_000_000);
        assert_eq!(t.get(), 10_000_000, "a floor above the rate controller");
        t.set(1_000_000);
        assert_eq!(t.get(), 6_000_000);
        let mut cc = MediaCcFactory::new(t.clone()).into_arc_build();
        cc.on_congestion_event(now(), now(), true, false, 1, 1);
        assert_eq!(t.persistent_congestion_events(), 1);
        assert_eq!(t.get(), 6_000_000, "the rate controller is told by the session, not here");
    }

    /// A bulk controller with a set window and pacing that counts what it is told.
    #[derive(Debug, Clone, Default)]
    struct Stub {
        window: u64,
        pacing: Option<u64>,
        bw: Option<u64>,
        calls: Arc<std::sync::Mutex<Vec<&'static str>>>,
    }

    impl Stub {
        fn log(&self, what: &'static str) {
            self.calls.lock().unwrap().push(what);
        }
    }

    impl Controller for Stub {
        fn on_sent(&mut self, _: Instant, _: u64, _: u64) {
            self.log("sent");
        }
        fn on_packet_sent(&mut self, _: Instant, _: u16, _: u64) {
            self.log("packet_sent");
        }
        fn on_cwnd_limited(&mut self) {
            self.log("cwnd_limited");
        }
        fn on_end_acks(&mut self, _: Instant, _: u64, _: bool, _: Option<u64>) {
            self.log("end_acks");
        }
        fn on_congestion_event(&mut self, _: Instant, _: Instant, persistent: bool, _: bool, _: u64, _: u64) {
            self.log(if persistent { "persistent" } else { "congestion" });
        }
        fn on_packet_lost(&mut self, _: u16, _: u64, _: Instant) {
            self.log("packet_lost");
        }
        fn on_spurious_congestion_event(&mut self) {
            self.log("spurious");
        }
        fn on_mtu_update(&mut self, _: u16) {
            self.log("mtu");
        }
        fn on_ack_frequency_update(&mut self, _: u64, _: Duration) {
            self.log("ack_frequency");
        }
        fn window(&self) -> u64 {
            self.window
        }
        fn metrics(&self) -> ControllerMetrics {
            let mut m = ControllerMetrics::default();
            m.congestion_window = self.window;
            m.pacing_rate = self.pacing;
            m.send_quantum = self.pacing.map(|_| 4 * 1200);
            m.bandwidth_estimate = self.bw;
            m
        }
        fn clone_box(&self) -> Box<dyn Controller> {
            Box::new(self.clone())
        }
        fn initial_window(&self) -> u64 {
            self.window
        }
        fn into_any(self: Box<Self>) -> Box<dyn Any> {
            self
        }
    }

    #[test]
    fn every_event_but_a_stray_loss_reaches_the_bulk_controller() {
        let stub = Stub { window: 1, ..Stub::default() };
        let calls = stub.calls.clone();
        let mut cc = MediaCc::with_bulk(TargetBitrate::new(DEFAULT_TARGET_BPS), 1200, Box::new(stub));
        cc.on_sent(now(), 1200, 1);
        cc.on_packet_sent(now(), 1200, 1);
        cc.on_cwnd_limited();
        cc.on_end_acks(now(), 0, true, Some(1));
        cc.on_congestion_event(now(), now(), false, false, 1200, 1);
        cc.on_packet_lost(1200, 1, now());
        cc.on_spurious_congestion_event();
        cc.on_mtu_update(1400);
        cc.on_ack_frequency_update(2, Duration::from_millis(25));
        cc.on_congestion_event(now(), now(), true, false, 1200, 2);
        // (the one loss in between is the path's own: held back, see `LossGate`)
        assert_eq!(
            *calls.lock().unwrap(),
            ["sent", "packet_sent", "cwnd_limited", "end_acks", "spurious", "mtu", "ack_frequency", "persistent"]
        );
        // a clone carries its own copy of the bulk controller (noq clones the controller with the path)
        let copy = cc.clone_box();
        assert_eq!(copy.window(), cc.window());
    }

    #[test]
    fn the_larger_window_wins_and_the_bulk_one_paces() {
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        let media = MediaCc::window_for(DEFAULT_TARGET_BPS, INITIAL_RTT, 1200);

        // only video (the bulk controller app-limited and small): as before, noq paces the window over srtt
        let small = Stub { window: 20_000, pacing: Some(1_000_000), bw: Some(2_000_000), ..Stub::default() };
        let cc = MediaCc::with_bulk(target.clone(), 1200, Box::new(small));
        assert_eq!(cc.window(), media);
        assert_eq!(cc.initial_window(), media);
        let m = cc.metrics();
        assert_eq!(m.congestion_window, media);
        assert_eq!(m.pacing_rate, None);
        assert_eq!(m.send_quantum, None);
        assert_eq!(m.bandwidth_estimate, Some(DEFAULT_TARGET_BPS));

        // a bulk transfer has grown the bulk window past the media one: it and its pacing take over
        let big = Stub { window: 4_000_000, pacing: Some(40_000_000), bw: Some(300_000_000), ..Stub::default() };
        let mut cc = MediaCc::with_bulk(target.clone(), 1200, Box::new(big));
        assert_eq!(cc.window(), 4_000_000);
        assert_eq!(cc.initial_window(), 4_000_000);
        let m = cc.metrics();
        assert_eq!(m.congestion_window, 4_000_000);
        assert_eq!(m.pacing_rate, Some(40_000_000));
        assert_eq!(m.send_quantum, Some(4 * 1200));
        assert_eq!(m.bandwidth_estimate, Some(300_000_000));
        assert_eq!(cc.media_window(), media, "the media window is unchanged beside it");

        // a random loss still leaves the media window alone
        cc.on_congestion_event(now(), now(), false, false, 1200, 7);
        assert_eq!(cc.media_window(), media);
        assert_eq!(target.get(), DEFAULT_TARGET_BPS);
    }

    #[test]
    fn with_video_open_the_media_window_alone_decides() {
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        let media = MediaCc::window_for(DEFAULT_TARGET_BPS, INITIAL_RTT, 1200);
        let big = Stub { window: 4_000_000, pacing: Some(40_000_000), bw: Some(300_000_000), ..Stub::default() };
        let cc = MediaCc::with_bulk(target.clone(), 1200, Box::new(big));
        assert_eq!(cc.window(), 4_000_000);

        target.set_video_open(1, true);
        target.set_video_open(200, true);
        assert!(target.video_open());
        assert_eq!(cc.window(), media);
        assert_eq!(cc.initial_window(), media);
        let m = cc.metrics();
        assert_eq!(m.congestion_window, media);
        assert_eq!(m.pacing_rate, None, "noq paces the media window, as before");
        assert_eq!(cc.bulk_window(), 4_000_000, "the bulk controller keeps its model meanwhile");

        target.set_video_open(1, false);
        assert_eq!(cc.window(), media, "stream 200 is still open");
        target.set_video_open(200, false);
        assert!(!target.video_open());
        assert_eq!(cc.window(), 4_000_000);
        assert_eq!(cc.metrics().pacing_rate, Some(40_000_000));
    }

    #[test]
    fn a_bulk_only_session_has_no_media_window() {
        let target = TargetBitrate::new(DEFAULT_TARGET_BPS);
        let big = Stub { window: 4_000_000, pacing: Some(40_000_000), bw: Some(300_000_000), ..Stub::default() };
        let small = Stub { window: 5_000, pacing: Some(100_000), bw: Some(800_000), ..Stub::default() };
        let (a, b) = (
            MediaCc::with_bulk(target.clone(), 1200, Box::new(big)),
            MediaCc::with_bulk(target.clone(), 1200, Box::new(small)),
        );
        assert_eq!(b.window(), MediaCc::window_for(DEFAULT_TARGET_BPS, INITIAL_RTT, 1200), "the start rate's window");
        target.set_bulk_only(true);
        assert_eq!(a.window(), 4_000_000);
        // a slow path: the controller's own small window, down to the floor — not 2 x 3.5 Mbps a round trip
        assert_eq!(b.window(), 16 * 1200);
        assert_eq!(b.initial_window(), 16 * 1200);
        // video opened on it anyway: the floor still
        target.set_video_open(1, true);
        assert_eq!(a.window(), 16 * 1200);
    }

    #[test]
    fn the_bulk_controller_hears_of_loss_only_when_it_is_congestion() {
        let stub = Stub { window: 1, ..Stub::default() };
        let calls = stub.calls.clone();
        let mut cc = MediaCc::with_bulk(TargetBitrate::new(DEFAULT_TARGET_BPS), 1200, Box::new(stub));
        let heard = |calls: &Arc<std::sync::Mutex<Vec<&'static str>>>| {
            let mut c = calls.lock().unwrap();
            let n = c.iter().filter(|c| matches!(**c, "packet_lost" | "congestion" | "persistent")).count();
            c.clear();
            n
        };
        // 4 % loss with bursts of 20 in a row (a cellular path): none of it
        let mut pn = 0;
        for round in 0..200 {
            for i in 0..500u64 {
                pn += 1;
                if (round % 2 == 0 && i < 20) || i % 50 == 7 {
                    cc.on_packet_lost(1200, pn, now());
                    cc.on_congestion_event(now(), now(), false, false, 1200, pn);
                } else {
                    cc.on_sent(now(), 1200, pn);
                }
                cc.loss.on_packet(false);
            }
        }
        assert_eq!(heard(&calls), 0, "the path's own loss stays with loss recovery");
        // an ECN mark, persistent congestion: always
        cc.on_congestion_event(now(), now(), false, true, 0, pn);
        cc.on_congestion_event(now(), now(), true, false, 1200, pn);
        assert_eq!(heard(&calls), 2);
        // the path overrun: a third of everything lost
        let mut told = 0;
        for i in 0..3000u64 {
            pn += 1;
            if i % 3 == 0 {
                cc.on_packet_lost(1200, pn, now());
                cc.on_congestion_event(now(), now(), false, false, 1200, pn);
            } else {
                cc.loss.on_packet(false);
            }
            told += heard(&calls);
        }
        assert!(told > 500, "from {LOSS_TOLERANCE} on every loss is told: {told}");
        // and back under it: quiet again
        for _ in 0..5000 {
            cc.loss.on_packet(false);
        }
        cc.on_packet_lost(1200, pn + 1, now());
        assert_eq!(heard(&calls), 0);
    }

    #[test]
    fn bbr_alone_does_not_change_the_window_without_bulk_data() {
        // fresh BBRv3: its initial window (10 packets) is below the media window's 16-packet floor, so a session
        // with no bulk data starts exactly where it did before
        let target = TargetBitrate::new(1);
        let cc = MediaCcFactory::new(target.clone()).into_arc_build();
        assert_eq!(cc.window(), 16 * 1200);
        assert_eq!(cc.initial_window(), 16 * 1200);
        assert_eq!(cc.metrics().pacing_rate, None);
        let cc = MediaCc::new(TargetBitrate::new(DEFAULT_TARGET_BPS), 1200);
        assert_eq!(cc.window(), MediaCc::window_for(DEFAULT_TARGET_BPS, INITIAL_RTT, 1200));
        assert!(cc.bulk_window() < cc.media_window());
    }

    #[test]
    fn every_path_shares_the_target_and_mtu_updates() {
        let target = TargetBitrate::new(2_000_000);
        let factory = Arc::new(MediaCcFactory::new(target.clone()));
        let mut a = factory.clone().build(now(), 1200);
        let b = factory.build(now(), 1200);
        target.set(20_000_000);
        assert_eq!(a.window(), b.window());
        assert_eq!(a.window(), MediaCc::window_for(20_000_000, INITIAL_RTT, 1200));
        a.on_mtu_update(1452);
        target.set(1);
        assert_eq!(a.window(), 16 * 1452);
        assert_eq!(a.metrics().congestion_window, 16 * 1452);
        assert_eq!(a.initial_window(), 16 * 1452);
    }
}
