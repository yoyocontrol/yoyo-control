// A session whose direct path dies while a relay is there (docs/LINK.md「直连不通时换路」): the picture must go on over the
// relay within about two seconds, and nothing short of that may move it. The client reaches the server directly only
// through a UDP proxy that can drop, delay or pause (server on 127.0.0.1, client on ::1), and the relay through a TCP
// proxy that can pause.

use std::{
    net::SocketAddr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering::Relaxed},
    },
    time::{Duration, Instant},
};

use async_trait::async_trait;
use serde_json::json;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
};
use uu_link::{
    AuthDecision, AuthRequest, Authenticator, DialOptions, DialTarget, Endpoint, EndpointConfig, Hello, ServerInfo,
    ServerOptions, Session,
    binding::generate_link_key,
    media::{ClientEvent, Codec, FrameKind, FrameMeta, ServerEvent},
    path::PathKind,
};

struct Anyone;

#[async_trait]
impl Authenticator for Anyone {
    async fn authenticate(&self, _r: AuthRequest) -> AuthDecision {
        AuthDecision::Accept { principal: json!({}), features: None }
    }
}

/// What the network between the two does right now.
#[derive(Default)]
struct Net {
    /// Nothing passes on the direct path.
    direct_down: AtomicBool,
    /// Nothing passes towards the client on the direct path.
    to_client_down: AtomicBool,
    /// The relay's bytes wait.
    relay_stalled: AtomicBool,
    /// Per mille of the direct path's packets lost, and up to this many ms of delay each.
    loss: AtomicU64,
    jitter_ms: AtomicU64,
}

impl Net {
    fn direct(&self, up: bool) {
        self.direct_down.store(!up, Relaxed);
    }
}

async fn udp_proxy(net: Arc<Net>, server: SocketAddr) -> SocketAddr {
    let front = Arc::new(UdpSocket::bind("[::1]:0").await.unwrap());
    let back = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
    let addr = front.local_addr().unwrap();
    let client: Arc<Mutex<Option<SocketAddr>>> = Arc::default();
    for up in [true, false] {
        let (net, front, back, client) = (net.clone(), front.clone(), back.clone(), client.clone());
        tokio::spawn(async move {
            let mut buf = vec![0; 65536];
            loop {
                let got = if up { front.recv_from(&mut buf).await } else { back.recv_from(&mut buf).await };
                let Ok((n, from)) = got else { continue };
                if up {
                    *client.lock().unwrap() = Some(from);
                }
                let down = net.direct_down.load(Relaxed) || (!up && net.to_client_down.load(Relaxed));
                if down || rand::random::<u64>() % 1000 < net.loss.load(Relaxed) {
                    continue;
                }
                let (out, to) = match (up, *client.lock().unwrap()) {
                    (true, _) => (back.clone(), server),
                    (false, Some(c)) => (front.clone(), c),
                    (false, None) => continue,
                };
                let jitter = net.jitter_ms.load(Relaxed);
                if jitter == 0 {
                    let _ = out.send_to(&buf[..n], to).await;
                } else {
                    let (packet, wait) = (buf[..n].to_vec(), rand::random::<u64>() % (jitter + 1));
                    tokio::spawn(async move {
                        tokio::time::sleep(Duration::from_millis(wait)).await;
                        let _ = out.send_to(&packet, to).await;
                    });
                }
            }
        });
    }
    addr
}

async fn tcp_proxy(net: Arc<Net>, to: SocketAddr) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((a, _)) = listener.accept().await {
            let Ok(b) = TcpStream::connect(to).await else { continue };
            let ((ar, aw), (br, bw)) = (a.into_split(), b.into_split());
            for (mut r, mut w) in [(ar, bw), (br, aw)] {
                let net = net.clone();
                tokio::spawn(async move {
                    let mut buf = vec![0; 65536];
                    while let Ok(n @ 1..) = r.read(&mut buf).await {
                        while net.relay_stalled.load(Relaxed) {
                            tokio::time::sleep(Duration::from_millis(5)).await;
                        }
                        if w.write_all(&buf[..n]).await.is_err() {
                            break;
                        }
                    }
                });
            }
        }
    });
    addr
}

struct Rig {
    net: Arc<Net>,
    client: Session,
    server: Session,
    /// When each frame arrived.
    frames: Arc<Mutex<Vec<Instant>>>,
    /// The client's paths since the start.
    paths: Arc<Mutex<Vec<PathKind>>>,
    moving: Arc<AtomicBool>,
    direct: SocketAddr,
    _keep: (Option<iroh_relay::server::Server>, Endpoint, Endpoint),
}

struct Peers {
    relay: bool,
    server_watches: bool,
    client_watches: bool,
}

const NEW: Peers = Peers { relay: true, server_watches: true, client_watches: true };
/// How it was: a dead path ends with its idle timeout.
const OLD: Peers = Peers { relay: true, server_watches: false, client_watches: false };

impl Rig {
    async fn new(p: Peers) -> Rig {
        let _ = tracing_subscriber::fmt()
            .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
            .with_test_writer()
            .try_init();
        let net = Arc::new(Net::default());
        let mut relays = Vec::new();
        let mut relay = None;
        if p.relay {
            let mut config = iroh_relay::server::testing::server_config();
            config.quic = None;
            config.relay.as_mut().unwrap().tls = None;
            let r = iroh_relay::server::Server::spawn(config).await.unwrap();
            relays = vec![format!("http://{}", tcp_proxy(net.clone(), r.http_addr().unwrap()).await)];
            relay = Some(r);
        }
        let mut cfg = EndpointConfig::server(generate_link_key(), 0);
        cfg.portmapper = Some(false);
        cfg.relays = relays.clone();
        cfg.bind_ips = vec!["127.0.0.1".parse().unwrap()];
        cfg.path_watch = p.server_watches;
        let se = Endpoint::bind(cfg).await.unwrap();
        let listener = se.listen(ServerOptions::new(ServerInfo::default(), Arc::new(Anyone))).unwrap();
        // (a server that has been up for a while is at its relay)
        let t0 = Instant::now();
        while p.relay && se.addr_info().relays.is_empty() {
            assert!(t0.elapsed() < Duration::from_secs(20), "the server is not at its relay");
            sleep_ms(20).await;
        }
        let mut cfg = EndpointConfig::client(generate_link_key());
        cfg.relays = relays.clone();
        cfg.bind_ips = vec!["::1".parse().unwrap()];
        cfg.path_watch = p.client_watches;
        let ce = Endpoint::bind(cfg).await.unwrap();
        let direct = udp_proxy(net.clone(), se.bound_sockets()[0]).await;
        // (what a client looks for when it has no direct path)
        se.add_external_addr(direct).await;
        let target = DialTarget { id: se.id(), relays, direct: vec![direct.to_string()] };
        let client = ce.dial(&target, &Hello::default(), &DialOptions::default()).await.unwrap();
        let server = listener.accept().await.unwrap();
        let rig = Rig {
            net,
            client,
            server,
            frames: Arc::default(),
            paths: Arc::default(),
            moving: Arc::new(AtomicBool::new(true)),
            direct,
            _keep: (relay, se, ce),
        };
        rig.run();
        rig.wait_for(PathKind::Lan, Duration::from_secs(10)).await;
        // (the relay's path opens beside it)
        tokio::time::sleep(Duration::from_secs(2)).await;
        rig
    }

    /// 60 fps, as a screen in motion; key frames when the receiver asks.
    fn run(&self) {
        self.server.open_video(1);
        self.client.open_video(1);
        let key = Arc::new(AtomicBool::new(true));
        let (s, k) = (self.server.clone(), key.clone());
        tokio::spawn(async move {
            while let Some(e) = s.recv_server_event().await {
                if matches!(e, ServerEvent::RecoveryNeeded { .. } | ServerEvent::KeyframeNeeded { .. }) {
                    k.store(true, Relaxed);
                }
            }
        });
        let (s, moving) = (self.server.clone(), self.moving.clone());
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_micros(16_667));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                tick.tick().await;
                if !moving.load(Relaxed) || !s.can_send_frame(1).unwrap_or(false) {
                    continue;
                }
                let kind = if key.swap(false, Relaxed) { FrameKind::Key } else { FrameKind::Delta };
                let meta = FrameMeta {
                    codec: Codec::Hevc,
                    kind,
                    width: 1920,
                    height: 1080,
                    capture_us: 0,
                    recovery_base: 0,
                    au_len: 0,
                };
                let size = if kind == FrameKind::Key { 40_000 } else { 6_000 };
                if s.send_frame(1, meta, &vec![7; size]).is_err() {
                    return;
                }
            }
        });
        let (c, frames) = (self.client.clone(), self.frames.clone());
        tokio::spawn(async move {
            while let Some(e) = c.recv_client_event().await {
                if let ClientEvent::Frame(f) = e {
                    let _ = c.frame_decoded(f.stream, f.frame, true);
                    frames.lock().unwrap().push(Instant::now());
                }
            }
        });
        let (mut w, paths) = (self.client.watch_path(), self.paths.clone());
        paths.lock().unwrap().push(self.client.path().kind);
        tokio::spawn(async move {
            while w.changed().await.is_ok() {
                let kind = w.borrow_and_update().kind;
                let mut p = paths.lock().unwrap();
                if p.last() != Some(&kind) {
                    p.push(kind);
                }
            }
        });
    }

    async fn wait_for(&self, kind: PathKind, at_most: Duration) -> Duration {
        let t0 = Instant::now();
        while self.client.path().kind != kind || self.server.path().kind != kind {
            assert!(
                t0.elapsed() < at_most,
                "not on {kind} after {at_most:?}: client {:?}, server {:?}",
                self.client.path(),
                self.server.path()
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        t0.elapsed()
    }

    /// Cuts the direct path and waits until the picture moves again (ten frames after the cut's silence): how long
    /// it stood.
    async fn cut(&self, at_most: Duration) -> Duration {
        self.net.direct(false);
        let cut = Instant::now();
        loop {
            tokio::time::sleep(Duration::from_millis(10)).await;
            {
                let f = self.frames.lock().unwrap();
                // (what was already on its way arrives within 100 ms)
                let after: Vec<_> = f.iter().filter(|t| **t > cut + Duration::from_millis(100)).collect();
                if after.len() >= 10 {
                    return *after[0] - cut;
                }
            }
            assert!(cut.elapsed() < at_most, "the picture stood for {at_most:?}");
        }
    }

    /// Has the client look for direct paths now, as a network change does, instead of within a minute.
    async fn look_again(&self) {
        self._keep.1.remove_external_addr(self.direct).await;
        sleep_ms(100).await;
        self._keep.1.add_external_addr(self.direct).await;
    }

    fn paths(&self) -> Vec<PathKind> {
        self.paths.lock().unwrap().clone()
    }

    /// The path never changed since the session settled on the LAN.
    fn assert_stayed(&self, before: &[PathKind], what: &str) {
        assert_eq!(self.paths(), before, "{what} moved the session");
        assert_eq!(self.server.path().kind, PathKind::Lan, "{what} moved the server");
    }
}

async fn sleep_ms(ms: u64) {
    tokio::time::sleep(Duration::from_millis(ms)).await;
}

/// The point of it: the direct path dies, the picture goes on over the relay.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dead_direct_path_gives_way_to_the_relay_in_two_seconds() {
    let rig = Rig::new(NEW).await;
    let stood = rig.cut(Duration::from_secs(30)).await;
    println!("picture stood for {:.2} s (path watch on)", stood.as_secs_f64());
    assert!(stood < Duration::from_millis(2500), "{stood:?}");
    rig.wait_for(PathKind::Relay, Duration::from_secs(1)).await;
}

/// The same with the watch off on both ends: how long it took before (its idle timeout, 15 s).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_the_watch_the_idle_timeout_decides() {
    let rig = Rig::new(OLD).await;
    let stood = rig.cut(Duration::from_secs(30)).await;
    println!("picture stood for {:.2} s (path watch off)", stood.as_secs_f64());
    assert!(stood > Duration::from_secs(10), "{stood:?}");
}

/// One end is enough: the other hears it from the peer (PATH_ABANDON over the relay), as old versions do.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_old_server_follows_a_new_client() {
    let rig = Rig::new(Peers { server_watches: false, ..NEW }).await;
    let stood = rig.cut(Duration::from_secs(30)).await;
    println!("picture stood for {:.2} s (new client, old server)", stood.as_secs_f64());
    assert!(stood < Duration::from_millis(2500), "{stood:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_old_client_follows_a_new_server() {
    let rig = Rig::new(Peers { client_watches: false, ..NEW }).await;
    let stood = rig.cut(Duration::from_secs(30)).await;
    println!("picture stood for {:.2} s (old client, new server)", stood.as_secs_f64());
    assert!(stood < Duration::from_millis(2500), "{stood:?}");
}

/// Only the way to the client is dead: the server still hears the client, the client has to notice.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn one_direction_dead_is_dead() {
    let rig = Rig::new(NEW).await;
    rig.net.to_client_down.store(true, Relaxed);
    let t0 = Instant::now();
    rig.wait_for(PathKind::Relay, Duration::from_millis(2500)).await;
    println!("left the direct path after {:.2} s", t0.elapsed().as_secs_f64());
}

/// A picture that stands still when the path dies: noticed all the same, before it moves again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_still_picture_changes_path_too() {
    let rig = Rig::new(NEW).await;
    rig.moving.store(false, Relaxed);
    sleep_ms(1500).await;
    rig.net.direct(false);
    let took = rig.wait_for(PathKind::Relay, Duration::from_millis(3000)).await;
    println!("still picture: on the relay after {:.2} s", took.as_secs_f64());
}

/// Short gaps, loss, jitter, a still picture and a pause of the whole network leave the session where it is.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hiccups_do_not_move_it() {
    let rig = Rig::new(NEW).await;
    let before = rig.paths();
    for gap in [200, 400, 600, 800] {
        rig.net.direct(false);
        sleep_ms(gap).await;
        rig.net.direct(true);
        sleep_ms(700).await;
        rig.assert_stayed(&before, &format!("a gap of {gap} ms"));
    }
    rig.net.loss.store(300, Relaxed);
    sleep_ms(4000).await;
    rig.assert_stayed(&before, "30 % loss");
    rig.net.loss.store(0, Relaxed);
    rig.net.jitter_ms.store(150, Relaxed);
    sleep_ms(4000).await;
    rig.assert_stayed(&before, "150 ms of jitter");
    rig.net.jitter_ms.store(0, Relaxed);
    rig.moving.store(false, Relaxed);
    sleep_ms(7000).await;
    rig.assert_stayed(&before, "a still picture");
    rig.moving.store(true, Relaxed);
    sleep_ms(500).await;
    // the radio is away, or the app is suspended: neither path answers
    for pause in [1500, 3000, 6000] {
        rig.net.relay_stalled.store(true, Relaxed);
        rig.net.direct(false);
        sleep_ms(pause).await;
        rig.net.direct(true);
        rig.net.relay_stalled.store(false, Relaxed);
        sleep_ms(1500).await;
        rig.assert_stayed(&before, &format!("a pause of {pause} ms of everything"));
    }
}

/// The direct path comes back: used again once it was steady, not before; and one that keeps failing is not gone
/// back to every time it answers.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn it_goes_back_once_the_direct_path_is_steady() {
    let rig = Rig::new(NEW).await;
    rig.cut(Duration::from_secs(5)).await;
    rig.wait_for(PathKind::Relay, Duration::from_secs(1)).await;
    let moves = rig.paths().len();
    // up for a second at a time: never steady
    for _ in 0..4 {
        rig.net.direct(true);
        rig.look_again().await;
        sleep_ms(1000).await;
        rig.net.direct(false);
        sleep_ms(1500).await;
    }
    assert_eq!(rig.paths().len(), moves, "no way back to a path that comes and goes: {:?}", rig.paths());
    let still = rig.frames.lock().unwrap().last().unwrap().elapsed();
    assert!(still < Duration::from_millis(500), "the picture went on over the relay ({still:?})");
    rig.net.direct(true);
    rig.look_again().await;
    let back = rig.wait_for(PathKind::Lan, Duration::from_secs(70)).await;
    println!("back on the direct path {:.1} s after it returned", back.as_secs_f64());
    assert!(back > Duration::from_secs(2), "it was watched first: {back:?}");
    assert_eq!(rig.paths().len(), moves + 1, "{:?}", rig.paths());
}

/// Without a relay nothing changes: the session waits, and goes on when the path returns within its idle timeout.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_a_relay_it_waits_as_before() {
    let mut stood = Vec::new();
    for watches in [false, true] {
        let rig = Rig::new(Peers { relay: false, server_watches: watches, client_watches: watches }).await;
        let before = rig.paths();
        rig.net.direct(false);
        sleep_ms(8000).await;
        rig.net.direct(true);
        let up = Instant::now();
        while rig.frames.lock().unwrap().last().is_none_or(|t| *t <= up) {
            assert!(up.elapsed() < Duration::from_secs(10), "the picture did not come back (watch {watches})");
            sleep_ms(10).await;
        }
        rig.assert_stayed(&before, "a break without a relay");
        stood.push(up.elapsed());
    }
    println!(
        "no relay, 8 s break: picture back {:.2} s after it ended (before {:.2} s)",
        stood[1].as_secs_f64(),
        stood[0].as_secs_f64()
    );
}
