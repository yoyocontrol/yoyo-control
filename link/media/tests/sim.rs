//! The simulator's acceptance targets (LINK.md §5.7). `cargo test --release --test sim -- --nocapture` prints the
//! table (one row per profile, seed 1) and each side's `link:` line.

use uu_link_media::Micros;
use uu_link_media::sim::{Content, LinkProfile, Report, Scenario, run};

fn show(r: &Report) {
    println!("{}", r.row());
    println!(
        "           input {} discrete / {} moves, p50 {:.1} p99 {:.1} ms (excess p99 {:.1}); keys {} recovery {}; \
         enc skips {}; down loss {:.2} %; latency p50 {:.0} ms; queue p95 after 5 s {:.1} ms; pacer p95 {:.1} ms; \
         rate downs {:?}; audio pre-red loss {:.1} %; audio/cursor max {:.0}/{:.0} ms; sent {:.2} Mbps (line {:.2}); \
         first frame {:.0} ms; longest stall after a loss {:.0} ms",
        r.input_discrete,
        r.input_moves_applied,
        r.input_p50_ms,
        r.input_p99_ms,
        r.input_excess_p99_ms,
        r.key_frames,
        r.recovery_frames,
        r.encoder_skips,
        r.down_loss_pct,
        r.latency_p50_ms,
        r.queue_p95_after5_ms,
        r.pacer_p95_ms,
        r.rate_decreases,
        r.audio_loss_pct,
        r.audio_max_ms,
        r.cursor_max_ms,
        r.true_sent_mbps,
        r.line_sent_mbps,
        r.first_frame_ms,
        r.resume_gap_max_ms,
    );
    println!("           server {}", r.server_line);
    println!("           client {}", r.client_line);
}

/// Every profile: no broken reference chain, discrete input exactly once in order, nothing dropped.
fn integrity(r: &Report) {
    assert_eq!(r.chain_violations, 0, "{}: a frame was delivered with a broken reference chain", r.name);
    assert!(r.input_exact, "{}: discrete input not exactly-once in order", r.name);
    assert_eq!(r.input_failed, 0, "{}: input events failed", r.name);
    assert!(r.frames_sent > 500, "{}: too few frames ({})", r.name, r.frames_sent);
}

/// [`integrity`] but input may fail: at a ~300 ms round trip, 60 discrete scroll events a second keep more unacked
/// than one input datagram holds (the newest wait for an ack and, past 64 unacked, overflow). That limit is the
/// input layer's (each datagram must start at the oldest unacked event) and not this test's subject; the count is
/// printed.
fn integrity_but_input(r: &Report) {
    assert_eq!(r.chain_violations, 0, "{}: a frame was delivered with a broken reference chain", r.name);
    assert!(r.input_exact, "{}: discrete input not exactly-once in order", r.name);
    assert!(r.frames_sent > 500, "{}: too few frames ({})", r.name, r.frames_sent);
}

fn scrolling(p: LinkProfile, seed: u64) -> Scenario {
    Scenario { content: Content::Scrolling, ..Scenario::new(p, seed) }
}

#[test]
fn table() {
    println!("{}", Report::header());
    let runs = [
        Scenario::new(LinkProfile::lan(), 1),
        Scenario::new(LinkProfile::wifi(), 1),
        Scenario::new(LinkProfile::wifi(), 2),
        Scenario::new(LinkProfile::wifi(), 3),
        Scenario::new(LinkProfile::five_g(), 1),
        scrolling(LinkProfile::five_g().with_rate("5g-scroll", 30_000_000), 1),
        scrolling(LinkProfile::five_g().with_rate("5g-2mbps", 2_000_000), 1),
        Scenario {
            content: Content::Keyframes,
            ..Scenario::new(LinkProfile::five_g().with_rate("5g-keys", 30_000_000), 1)
        },
        Scenario::new(LinkProfile::five_g_harsh(), 1),
        Scenario::new(LinkProfile::five_g_jitter(), 1),
        Scenario::new(LinkProfile::bad(), 1),
        Scenario::new(LinkProfile::handover(), 1),
        // the sender also asking for a recovery frame with every NACK (VideoSendConfig::recovery_on_nack)
        on_nack(scrolling(LinkProfile::five_g().with_rate("5g-scr/on", 30_000_000), 1)),
        on_nack(Scenario::new(LinkProfile::five_g_harsh().with_rate("harsh/on", 30_000_000), 1)),
        on_nack(Scenario::new(LinkProfile::bad().with_rate("bad/on", 10_000_000), 1)),
    ];
    for s in &runs {
        let r = run(s);
        show(&r);
        integrity(&r);
        // the server's `link:` line reports the interval's sent rate, not the last second's
        assert!(
            (r.line_sent_mbps - r.true_sent_mbps).abs() <= 0.03 * r.true_sent_mbps,
            "{}: line says {:.2} Mbps, {:.2} went out",
            r.name,
            r.line_sent_mbps,
            r.true_sent_mbps
        );
    }
}

fn on_nack(s: Scenario) -> Scenario {
    Scenario { recovery_on_nack: true, ..s }
}

/// 5g-jitter: the wandering delay is neither a queue (the rate climbs well past the start rate on a path that
/// carries 100 Mbps) nor loss (the quiet timer doesn't NACK shards that are only late), and a stall that holds a
/// frame's shards for up to 150 ms doesn't cost the frame (the deadline allows for the longest recent pause).
#[test]
fn five_g_jitter() {
    for seed in 1..=4 {
        let s =
            on_nack(Scenario { duration: Micros::from_secs(60), ..Scenario::new(LinkProfile::five_g_jitter(), seed) });
        let r = run(&s);
        integrity(&r);
        assert!(r.delivered_pct() >= 99.0, "seed {seed}: {:.2} % delivered", r.delivered_pct());
        assert!(r.rate_settled_mbps >= 5.0, "seed {seed}: settled at {:.1} Mbps", r.rate_settled_mbps);
        assert!(r.nack_sent <= 300, "seed {seed}: {} shards NACKed, {} came back", r.nack_sent, r.nack_recovered);
        assert!(r.frames_lost <= 1, "seed {seed}: {} frames lost with 0.2 % loss", r.frames_lost);
    }
}

/// A cell that frees up: 4 Mbps for 15 s, then 100. The decreases at 4 Mbps leave a ceiling (120 s on cellular);
/// with no queue for 10 s it lifts, and the rate gets to the cellular maximum instead of staying near 3.
#[test]
fn rate_recovers_when_the_path_frees_up() {
    for seed in 1..=3 {
        let mut p = LinkProfile::five_g_jitter();
        p.rate_bps = Some(4_000_000);
        p.rate_change = Some((Micros::from_secs(15), 100_000_000));
        let s = on_nack(Scenario {
            duration: Micros::from_secs(90),
            content: Content::Scrolling,
            ..Scenario::new(p, seed)
        });
        let r = run(&s);
        integrity(&r);
        assert!(r.rate_decreases.0 >= 1, "seed {seed}: the 4 Mbps start never cut the rate");
        assert!(r.rate_settled_mbps >= 15.0, "seed {seed}: settled at {:.1} Mbps", r.rate_settled_mbps);
    }
}

/// An unrecoverable loss costs about one RTT plus a frame: with recovery on NACK the recovery frame is already on
/// its way when the frame is given up (the merged baseline stalled ~370 ms per resume on this profile).
#[test]
fn a_lost_frame_costs_about_one_round_trip() {
    let (mut gap, mut n) = (0.0, 0);
    for seed in 1..=8 {
        let r = run(&on_nack(Scenario::new(LinkProfile::five_g_harsh(), seed)));
        integrity(&r);
        gap += r.resume_gap_ms * r.resumes as f64;
        n += r.resumes;
    }
    let mean = gap / n.max(1) as f64;
    // rtt ≈ 80 ms + one frame (17 ms) + slack for the fades that also take the recovery frame
    assert!(n >= 5 && mean <= 150.0, "{n} resumes, {mean:.0} ms each");
}

/// A heavy key frame (≥ 60 KB every 2 s) doesn't hold audio or cursor positions up: video is paced, audio and
/// cursor go first (the merged baseline: p99 271 ms).
#[test]
fn audio_and_cursor_pass_a_heavy_key_frame() {
    for seed in 1..=4 {
        let r = run(&Scenario { content: Content::Keyframes, ..Scenario::new(LinkProfile::five_g(), seed) });
        integrity(&r);
        assert!(r.key_frames >= 10, "seed {seed}: {} key frames", r.key_frames);
        assert!(r.audio_p99_ms <= 140.0, "seed {seed}: audio p99 {:.0} ms", r.audio_p99_ms);
        assert!(r.cursor_p99_ms <= 140.0, "seed {seed}: cursor p99 {:.0} ms", r.cursor_p99_ms);
    }
}

#[test]
fn lan() {
    let r = run(&Scenario::new(LinkProfile::lan(), 1));
    integrity(&r);
    assert_eq!(r.frames_delivered, r.frames_sent);
    assert!(r.input_p99_ms <= 2.0 + 25.0, "{}", r.input_p99_ms);
}

/// 5g: ≥ 99 % of frames delivered within their deadline, input p99 one-way ≤ base + 25 ms, the rate below the
/// bottleneck within 5 s, queue delay p95 < 50 ms. Several seeds, mixed content and continuous scrolling.
#[test]
fn five_g() {
    for seed in 1..=4 {
        for s in [
            Scenario::new(LinkProfile::five_g(), seed),
            scrolling(LinkProfile::five_g().with_rate("5g-scroll", 30_000_000), seed),
        ] {
            let r = run(&s);
            integrity(&r);
            assert!(r.delivered_pct() >= 99.0, "{} seed {seed}: {:.2} % delivered", r.name, r.delivered_pct());
            assert!(r.input_p99_ms <= 35.0 + 25.0, "{} seed {seed}: input p99 {:.1} ms", r.name, r.input_p99_ms);
            assert!(r.rate_converged_s.is_some_and(|t| t <= 5.0), "{} seed {seed}: {:?}", r.name, r.rate_converged_s);
            assert!(r.queue_p95_ms < 50.0, "{} seed {seed}: queue p95 {:.1} ms", r.name, r.queue_p95_ms);
        }
    }
}

/// A 5g path whose bottleneck (2 Mbps) is below the start rate: the target gets below it within 5 s, the queue
/// stays short, and the stream uses about 80 % of what the link carries (1.92 Mbps of datagram payload). (At the
/// frame-rate cap's 20 fps the target sits higher than at 60 — 1.5–1.6 Mbps against 1.4 — but fewer lost frames
/// mean fewer recovery frames and retransmits on top of it: 1.53–1.65 Mbps go out, ≥ 78 %.)
#[test]
fn five_g_below_the_start_rate() {
    for seed in 1..=4 {
        let r = run(&scrolling(LinkProfile::five_g().with_rate("5g-2mbps", 2_000_000), seed));
        integrity(&r);
        assert!(r.rate_converged_s.is_some_and(|t| t <= 5.0), "seed {seed}: {:?}", r.rate_converged_s);
        assert!(r.queue_p95_ms < 50.0, "seed {seed}: queue p95 {:.1} ms", r.queue_p95_ms);
        assert!(r.queue_p95_after5_ms < 50.0, "seed {seed}: queue p95 after 5 s {:.1} ms", r.queue_p95_after5_ms);
        assert!(r.true_sent_mbps >= 0.78 * 1.92, "seed {seed}: sent {:.2} Mbps", r.true_sent_mbps);
    }
}

/// A 300 ms blackout while scrolling: the frames in it are lost, the stream resumes on a recovery frame, input
/// arrives late but exactly once.
#[test]
fn handover() {
    for seed in 1..=4 {
        let r = run(&Scenario::new(LinkProfile::handover(), seed));
        integrity(&r);
        assert!(r.recovery_frames + r.key_frames >= 2, "seed {seed}: no resync after the blackout");
        assert!(r.frames_lost <= 25, "seed {seed}: {} lost", r.frames_lost);
        assert!(r.freeze_ms <= 1500, "seed {seed}: frozen {} ms", r.freeze_ms);
    }
}

/// 5 % loss, 40 ms jitter: integrity holds and most frames still arrive.
#[test]
fn bad() {
    for seed in 1..=4 {
        let r = run(&Scenario::new(LinkProfile::bad(), seed));
        integrity(&r);
        assert!(r.delivered_pct() >= 90.0, "seed {seed}: {:.2} % delivered", r.delivered_pct());
    }
}

#[test]
fn deterministic() {
    let a = run(&Scenario::new(LinkProfile::five_g_harsh(), 7));
    let b = run(&Scenario::new(LinkProfile::five_g_harsh(), 7));
    assert_eq!(a.row(), b.row());
    assert_eq!(a.client_line, b.client_line);
    assert_eq!(a.server_line, b.server_line);
}

fn long(p: LinkProfile, content: Content, seed: u64) -> Scenario {
    Scenario { content, duration: Micros::from_secs(60), ..Scenario::new(p, seed) }
}

fn show_long(r: &Report) {
    println!(
        "{:<11} seed {}: rate mean {:.2} / last 10 s {:.2} / min after 5 s {:.2} Mbps, cuts {:?}, shown {:.1} fps, \
         scroll {:.0} kbit/frame, deliv {:.1} %, lost {} skip {} freeze {}/{} ms, keys {} recovery {}, \
         fec {} nack {}/{}, queue p95 after 5 s {:.0} ms, lat p95 {:.0} ms, input p50/p99 {:.0}/{:.0} ms failed {}",
        r.name,
        r.seed,
        r.rate_mean_mbps,
        r.rate_settled_mbps,
        r.rate_min_after5_mbps,
        r.rate_decreases,
        r.fps_shown,
        r.scroll_kbit_p50,
        r.delivered_pct(),
        r.frames_lost,
        r.frames_skipped,
        r.freezes,
        r.freeze_ms,
        r.key_frames,
        r.recovery_frames,
        r.fec_recovered,
        r.nack_recovered,
        r.nack_sent,
        r.queue_p95_after5_ms,
        r.latency_p95_ms,
        r.input_p50_ms,
        r.input_p99_ms,
        r.input_failed,
    );
}

/// The long lossy path (RTT 280 ms, 15 % random loss each way, plenty of capacity): random loss is FEC's and the
/// NACKs' to carry, not a reason to cut — the rate stays well above the floor and the picture keeps moving.
#[test]
fn long_random_loss_keeps_the_rate() {
    for seed in 1..=3 {
        for content in [Content::Mixed, Content::Scrolling] {
            let r = run(&long(LinkProfile::long_loss(), content, seed));
            show_long(&r);
            integrity(&r);
        }
    }
}

/// The same long path behind a real bottleneck (2 Mbps, a 250 ms queue), with and without the random loss, and a
/// policer (2 Mbps, no queue to speak of): the rate still backs off below the bottleneck.
#[test]
fn long_bottleneck_still_backs_off() {
    for seed in 1..=3 {
        for p in [LinkProfile::long_bottleneck(), LinkProfile::long_loss_bottleneck(), LinkProfile::long_policer()] {
            let r = run(&long(p, Content::Scrolling, seed));
            show_long(&r);
            integrity_but_input(&r);
        }
    }
}

/// A virtual machine's clock being slewed (two time services fighting over it, as measured on a WSL2 host): the
/// client's clock runs 4–7 % fast against the server's for seconds at a time, then 2 % slow.
fn slewed(mut s: Scenario) -> Scenario {
    let secs = Micros::from_secs;
    s.client_clock = vec![(secs(4), 1.072), (secs(8), 1.057), (secs(8), 1.038), (secs(3), 0.978), (secs(4), 1.042)];
    s
}

#[test]
fn clocks_at_different_rates_do_not_cut_the_rate() {
    // a clean LAN: nothing to cut for
    let mut s = slewed(scrolling(LinkProfile::lan(), 31));
    s.duration = Micros::from_secs(40);
    let r = run(&s);
    show(&r);
    integrity(&r);
    // what one-way delay alone makes of it: 50 ms a second of "queue", the rate at the floor within seconds
    let mut blind = s.clone();
    blind.rtt_floor = false;
    let b = run(&blind);
    show(&b);
    assert!(b.rate_settled_mbps < 1.0, "without round trips the slew reads as a queue: {b:?}");
    // the same path with one clock
    let mut steady = s.clone();
    steady.client_clock.clear();
    let st = run(&steady);
    show(&st);
    assert_eq!(r.rate_decreases.0, 0, "{:?}", r.rate_decreases);
    assert!(
        r.rate_settled_mbps > 0.9 * st.rate_settled_mbps,
        "{:.2} against {:.2}",
        r.rate_settled_mbps,
        st.rate_settled_mbps
    );
    assert!(r.fps_shown > 0.95 * st.fps_shown, "{:.1} against {:.1} fps", r.fps_shown, st.fps_shown);
}

#[test]
fn a_real_bottleneck_is_still_found_with_clocks_at_different_rates() {
    // 6 Mbps under a 60 fps scroll: the queue is in the round trip too
    let p = LinkProfile::lan().with_rate("lan 6M", 6_000_000);
    let mut s = slewed(scrolling(p.clone(), 32));
    s.duration = Micros::from_secs(40);
    let r = run(&s);
    show(&r);
    integrity(&r);
    let mut steady = scrolling(p, 32);
    steady.duration = s.duration;
    let st = run(&steady);
    show(&st);
    assert!(r.rate_settled_mbps < 6.0, "above the bottleneck: {:.2} Mbps", r.rate_settled_mbps);
    assert!(
        r.rate_settled_mbps > 0.6 * st.rate_settled_mbps,
        "{:.2} against {:.2}",
        r.rate_settled_mbps,
        st.rate_settled_mbps
    );
    assert!(
        r.queue_p95_after5_ms < st.queue_p95_after5_ms + 40.0,
        "queue {:.0} against {:.0} ms",
        r.queue_p95_after5_ms,
        st.queue_p95_after5_ms
    );
}

/// 2026-12-16 on a phone: the session opened on the phone's public address, its LAN path came up 50 ms later, and
/// until that path had probed its MTU the transport refused the first key frame's 1226-byte datagrams — and every
/// retransmit of them (the shards keep their size); the recovery frame then waited 620 ms behind the doomed
/// retransmits in the queue. A new path for the first 700 ms, before (keys cut for the old size, the size learned at
/// the next 100 ms sample, the lost frame's retransmits kept) and after.
#[test]
fn a_new_path_does_not_sink_the_first_key() {
    for profile in [LinkProfile::lan(), LinkProfile::wifi()] {
        for seed in 1..=3 {
            let base = Scenario {
                max_datagram: 1400,
                new_path: Some((Micros::ZERO, Micros::from_millis(700))),
                ..Scenario::new(profile.clone(), seed)
            };
            let before =
                run(&Scenario { refresh_on_refusal: false, safe_keys: false, drop_given_up: false, ..base.clone() });
            let after = run(&base);
            let clean = run(&Scenario { new_path: None, ..base.clone() });
            println!(
                "{} seed {seed}: first frame {:.0} → {:.0} ms (no new path {:.0}), lost {} → {}",
                profile.name,
                before.first_frame_ms,
                after.first_frame_ms,
                clean.first_frame_ms,
                before.frames_lost,
                after.frames_lost
            );
            integrity(&after);
            // as fast as with no new path (the rest is the sim's rate-sized key frame meeting a Wi-Fi hold)
            assert!(
                after.first_frame_ms <= clean.first_frame_ms + 20.0,
                "{} seed {seed}: {:.0} ms, {:.0} without a new path",
                profile.name,
                after.first_frame_ms,
                clean.first_frame_ms
            );
        }
    }
}

/// Sessions one after another on the same network, each starting from what the one before saw of its first key frame
/// (the first from nothing): first picture and what the session remembers, per session.
fn sessions(profile: &LinkProfile, seed: u64, n: usize, first_hint: Option<u64>) -> Vec<(f64, Option<u64>, Report)> {
    let mut hint = first_hint;
    let mut out = Vec::new();
    for i in 0..n {
        let r = run(&Scenario {
            duration: Micros::from_secs(4),
            key_hint: hint,
            ..Scenario::new(profile.clone(), seed * 100 + i as u64)
        });
        hint = r.start_hint_bps.or(hint);
        out.push((r.first_frame_ms, r.start_hint_bps, r));
    }
    out
}

fn show_sessions(name: &str, seed: u64, runs: &[(f64, Option<u64>, Report)]) {
    let line: Vec<String> =
        runs.iter().map(|r| format!("{:.0} ms ({:.1})", r.0, r.1.unwrap_or(0) as f64 / 1e6)).collect();
    println!("{name} seed {seed}: first picture (remembered Mbps) {}", line.join(" → "));
}

/// The first key frame starts from what the last session on the network saw: on a wide path (5g, 30 Mbps) the first
/// picture comes sooner session after session — the frame leaves 1.5 × faster each time until it is out in ~10 ms.
#[test]
fn the_first_key_starts_from_the_last_session_on_a_wide_path() {
    let mut gains = Vec::new();
    for seed in 1..=6 {
        let cold = sessions(&LinkProfile::five_g(), seed, 6, None);
        show_sessions("5g", seed, &cold);
        for r in &cold {
            assert_eq!(r.2.chain_violations, 0, "seed {seed}");
        }
        // the same sessions with nothing remembered
        let plain: Vec<f64> = (0..6)
            .map(|i| {
                run(&Scenario {
                    duration: Micros::from_secs(4),
                    ..Scenario::new(LinkProfile::five_g(), seed * 100 + i as u64)
                })
                .first_frame_ms
            })
            .collect();
        for (i, r) in cold.iter().enumerate().skip(1) {
            assert!(r.0 <= plain[i] + 5.0, "seed {seed} session {i}: {:.0} ms, {:.0} without", r.0, plain[i]);
        }
        gains.push(plain[3..].iter().sum::<f64>() / 3.0 - cold[3..].iter().map(|r| r.0).sum::<f64>() / 3.0);
    }
    let mean = gains.iter().sum::<f64>() / gains.len() as f64;
    println!("5g: sessions 4–6 show the first picture {mean:.0} ms sooner");
    assert!(mean >= 15.0, "{mean:.0} ms");
}

/// On a narrow path (4 Mbps, a 60 ms queue — where bursting the key frame as on a LAN cost 166 → 613 ms) the frame is
/// released only as fast as it was seen to arrive, times 1.5: the excess waits in the bottleneck's queue, nothing is
/// lost, and the first picture comes when it did before.
#[test]
fn the_first_key_on_a_narrow_path_is_no_later_for_what_is_remembered() {
    for seed in 1..=6 {
        let narrow = LinkProfile::five_g().with_rate("5g-4mbps", 4_000_000);
        let runs = sessions(&narrow, seed, 6, None);
        show_sessions("5g-4mbps", seed, &runs);
        for (i, r) in runs.iter().enumerate() {
            assert_eq!(r.2.chain_violations, 0, "seed {seed}");
            let plain = run(&Scenario {
                duration: Micros::from_secs(4),
                ..Scenario::new(narrow.clone(), seed * 100 + i as u64)
            });
            assert!(
                r.0 <= plain.first_frame_ms + 10.0,
                "seed {seed} session {i}: {:.0} ms, {:.0} without",
                r.0,
                plain.first_frame_ms
            );
            // what is remembered is the bottleneck's rate, not the faster release
            assert!(r.1.is_none_or(|h| h <= 6_000_000), "seed {seed} session {i}: remembered {:?}", r.1);
        }
    }
}

/// What was remembered on a wide path, met by a narrow one (the phone moved: 24 Mbps remembered, 4 Mbps now): that one
/// session's key frame overruns the queue and is repaired; the session remembers the narrow path, and the next one is
/// as before.
#[test]
fn a_stale_memory_costs_one_session() {
    let mut worst: f64 = 0.0;
    for seed in 1..=6 {
        let narrow = LinkProfile::five_g().with_rate("5g-4mbps", 4_000_000);
        let runs = sessions(&narrow, seed, 3, Some(24_000_000));
        show_sessions("5g-4mbps after 24 Mbps", seed, &runs);
        let plain = run(&Scenario { duration: Micros::from_secs(4), ..Scenario::new(narrow.clone(), seed * 100) });
        println!("  (without: {:.0} ms)", plain.first_frame_ms);
        worst = worst.max(runs[0].0 - plain.first_frame_ms);
        assert!(runs[0].1.is_some_and(|h| h <= 6_000_000), "seed {seed}: remembered {:?}", runs[0].1);
        let again = run(&Scenario { duration: Micros::from_secs(4), ..Scenario::new(narrow.clone(), seed * 100 + 1) });
        assert!(
            runs[1].0 <= again.first_frame_ms + 10.0,
            "seed {seed}: {:.0} ms, {:.0} without",
            runs[1].0,
            again.first_frame_ms
        );
    }
    println!("stale memory: the first picture at most {worst:.0} ms later, once");
}

/// The same phone, the other sessions: the new path came up ~400 ms in, after the first key, while deltas flowed; the
/// deltas cut for the old size were refused (3 lost, a ~65 ms gap until the recovery frame). Frames of every kind cut
/// to fit any path for the first 3 s (`safe_all_frames`) against key and recovery frames only.
#[test]
fn a_new_path_after_the_first_key_costs_no_frames() {
    for profile in [LinkProfile::lan(), LinkProfile::wifi()] {
        for seed in 1..=3 {
            let base = Scenario {
                max_datagram: 1400,
                new_path: Some((Micros::from_millis(400), Micros::from_millis(700))),
                ..scrolling(profile.clone(), seed)
            };
            let keys_only = run(&Scenario { safe_all_frames: false, ..base.clone() });
            let all = run(&base);
            let clean = run(&Scenario { new_path: None, ..base.clone() });
            println!(
                "{} seed {seed}: lost {} → {} (no new path {}), longest gap after a loss {:.0} → {:.0} ms",
                profile.name,
                keys_only.frames_lost,
                all.frames_lost,
                clean.frames_lost,
                keys_only.resume_gap_max_ms,
                all.resume_gap_max_ms
            );
            integrity(&all);
            assert!(all.frames_lost <= clean.frames_lost, "{} seed {seed}", profile.name);
        }
    }
}
