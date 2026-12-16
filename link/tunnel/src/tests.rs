// The tunnel end to end on loopback: a "device" (a smoltcp stack of its own, as an operating system's would be) whose
// packets go into a tunnel, an exit session to a server on 127.0.0.1, and real TCP / UDP servers there.

use std::{
    collections::VecDeque,
    net::{IpAddr, SocketAddr},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use async_trait::async_trait;
use bytes::Bytes;
use serde_json::json;
use smoltcp::{
    iface::{Config, Interface, SocketHandle, SocketSet},
    phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken},
    socket::tcp,
    time::Instant as SmolInstant,
    wire::{HardwareAddress, IpAddress, IpCidr, Ipv4Address},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
};
use uu_link::{
    AuthDecision, AuthRequest, Authenticator, DialOptions, DialTarget, Endpoint, EndpointConfig, ExitConfig, Hello,
    ServerInfo, ServerOptions, Session, binding::generate_link_key,
};

use crate::{
    Tunnel, TunnelConfig,
    packet::{Kind, classify, udp_packet},
};

// MARK: the exit

struct Anyone;

#[async_trait]
impl Authenticator for Anyone {
    async fn authenticate(&self, r: AuthRequest) -> AuthDecision {
        AuthDecision::Accept { principal: json!({"device": {"id": r.hello.device.id}}), features: None }
    }
}

/// A server that is an exit to its own loopback, and a client's exit session to it. (The endpoints are returned to
/// be kept: dropping one ends the session.)
async fn session(exit: ExitConfig) -> (Endpoint, Endpoint, Session) {
    let mut cfg = EndpointConfig::server(generate_link_key(), 0);
    cfg.portmapper = Some(false);
    let server = Endpoint::bind(cfg).await.unwrap();
    let mut opts = ServerOptions::new(
        ServerInfo { id: "srv".into(), name: "Home".into(), platform: "test".into() },
        Arc::new(Anyone),
    );
    opts.exit = Some(exit);
    let listener = server.listen(opts).unwrap();
    tokio::spawn(async move {
        let mut keep = Vec::new();
        while let Some(s) = listener.accept().await {
            keep.push(s);
        }
    });
    let client = Endpoint::bind(EndpointConfig::client(generate_link_key())).await.unwrap();
    let target = DialTarget { id: server.id(), relays: vec![], direct: vec![format!("127.0.0.1:{}", server.port())] };
    let hello = Hello {
        credential: "Bearer x".into(),
        device: uu_link::Device { id: "phone".into(), name: "Phone".into() },
        app: uu_link::AppInfo { name: "test".into(), version: "1".into() },
        features: vec![],
    };
    let s = client.dial(&target, &hello, &DialOptions { exit: true, ..DialOptions::default() }).await.unwrap();
    assert!(s.exit_available());
    (server, client, s)
}

fn local() -> ExitConfig {
    ExitConfig { local: true, ..ExitConfig::default() }
}

/// A TCP server on loopback. A connection's first byte says what it does: `e` echoes (and answers `bye` at the
/// client's end before its own), `d` + u32 sends that many bytes of the pattern, `u` reads to the end and answers the
/// count (u64) and the sum of the bytes (u64).
async fn tcp_server() -> SocketAddr {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut c, _)) = l.accept().await {
            tokio::spawn(async move {
                let mut mode = [0u8; 1];
                if c.read_exact(&mut mode).await.is_err() {
                    return;
                }
                let mut buf = vec![0u8; 64 * 1024];
                match mode[0] {
                    b'e' => loop {
                        match c.read(&mut buf).await {
                            Ok(0) => {
                                let _ = c.write_all(b"bye").await;
                                let _ = c.shutdown().await;
                                break;
                            }
                            Ok(n) => {
                                if c.write_all(&buf[..n]).await.is_err() {
                                    break;
                                }
                            }
                            Err(_) => break,
                        }
                    },
                    b'd' => {
                        let mut n = [0u8; 4];
                        if c.read_exact(&mut n).await.is_err() {
                            return;
                        }
                        let data = pattern(u32::from_be_bytes(n) as usize, 0);
                        let _ = c.write_all(&data).await;
                        let _ = c.shutdown().await;
                    }
                    b'u' => {
                        let (mut count, mut sum) = (0u64, 0u64);
                        loop {
                            match c.read(&mut buf).await {
                                Ok(0) => break,
                                Ok(n) => {
                                    count += n as u64;
                                    sum += buf[..n].iter().map(|b| *b as u64).sum::<u64>();
                                }
                                Err(_) => return,
                            }
                        }
                        let mut out = count.to_be_bytes().to_vec();
                        out.extend_from_slice(&sum.to_be_bytes());
                        let _ = c.write_all(&out).await;
                        let _ = c.shutdown().await;
                    }
                    _ => {}
                }
            });
        }
    });
    addr
}

fn pattern(len: usize, from: usize) -> Vec<u8> {
    (from..from + len).map(|i| (i * 31 + i / 251) as u8).collect()
}

// MARK: the device

struct Wire {
    rx: VecDeque<Bytes>,
    tx: VecDeque<Bytes>,
    mtu: usize,
}

struct WRx(Bytes);
struct WTx<'a>(&'a mut VecDeque<Bytes>);

impl RxToken for WRx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}

impl TxToken for WTx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut b = vec![0u8; len];
        let r = f(&mut b);
        self.0.push_back(b.into());
        r
    }
}

impl Device for Wire {
    type RxToken<'a> = WRx;
    type TxToken<'a> = WTx<'a>;

    fn receive(&mut self, _: SmolInstant) -> Option<(WRx, WTx<'_>)> {
        let p = self.rx.pop_front()?;
        Some((WRx(p), WTx(&mut self.tx)))
    }

    fn transmit(&mut self, _: SmolInstant) -> Option<WTx<'_>> {
        Some(WTx(&mut self.tx))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut c = DeviceCapabilities::default();
        c.medium = Medium::Ip;
        c.max_transmission_unit = self.mtu;
        c
    }
}

const DEVICE: Ipv4Address = Ipv4Address::new(10, 111, 0, 2);

/// A device: its stack, its side of the interface, and the tunnel the interface's packets go through.
struct Phone {
    iface: Interface,
    sockets: SocketSet<'static>,
    wire: Wire,
    tunnel: Tunnel,
    t0: Instant,
    port: u16,
}

impl Phone {
    fn new(tunnel: Tunnel, mtu: usize) -> Phone {
        let mut wire = Wire { rx: VecDeque::new(), tx: VecDeque::new(), mtu };
        let mut iface = Interface::new(Config::new(HardwareAddress::Ip), &mut wire, SmolInstant::from_micros(0));
        iface.update_ip_addrs(|a| a.push(IpCidr::new(IpAddress::Ipv4(DEVICE), 24)).unwrap());
        iface.routes_mut().add_default_ipv4_route(Ipv4Address::new(10, 111, 0, 1)).unwrap();
        Phone { iface, sockets: SocketSet::new(Vec::new()), wire, tunnel, t0: Instant::now(), port: 40000 }
    }

    fn connect(&mut self, to: SocketAddr) -> SocketHandle {
        let mut s =
            tcp::Socket::new(tcp::SocketBuffer::new(vec![0; 256 * 1024]), tcp::SocketBuffer::new(vec![0; 256 * 1024]));
        s.set_nagle_enabled(false);
        self.port += 1;
        s.connect(self.iface.context(), to, self.port).unwrap();
        self.sockets.add(s)
    }

    fn sock(&mut self, h: SocketHandle) -> &mut tcp::Socket<'static> {
        self.sockets.get_mut(h)
    }

    /// Runs the device and the interface until `done` says so.
    async fn until(&mut self, what: &str, mut done: impl FnMut(&mut Phone) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let now = SmolInstant::from_micros(self.t0.elapsed().as_micros() as i64);
            self.iface.poll(now, &mut self.wire, &mut self.sockets);
            while let Some(p) = self.wire.tx.pop_front() {
                assert!(self.tunnel.send(p).await, "the tunnel stopped");
            }
            if done(self) {
                return;
            }
            assert!(Instant::now() < deadline, "timed out: {what}");
            if let Ok(Some(ps)) = tokio::time::timeout(Duration::from_millis(2), self.tunnel.recv(64)).await {
                self.wire.rx.extend(ps);
            }
        }
    }

    /// Writes all of `data` to the connection.
    async fn write(&mut self, h: SocketHandle, data: &[u8]) {
        let mut at = 0;
        self.until("write", |p| {
            let s = p.sock(h);
            if s.may_send() {
                at += s.send_slice(&data[at..]).unwrap();
            }
            at == data.len()
        })
        .await;
    }

    /// Reads `n` bytes (fewer when the far end closed first).
    async fn read(&mut self, h: SocketHandle, n: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(n);
        self.until("read", |p| {
            let s = p.sock(h);
            while s.can_recv() && out.len() < n {
                let want = n - out.len();
                let _ = s.recv(|buf| {
                    let k = buf.len().min(want);
                    out.extend_from_slice(&buf[..k]);
                    (k, ())
                });
            }
            out.len() == n || !s.may_recv()
        })
        .await;
        out
    }
}

async fn phone(exit: ExitConfig, cfg: TunnelConfig) -> (Phone, (Endpoint, Endpoint, Session)) {
    let keep = session(exit).await;
    let mtu = cfg.mtu;
    let tunnel = Tunnel::start(keep.2.clone(), cfg).unwrap();
    (Phone::new(tunnel, mtu), keep)
}

// MARK: TCP

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_connection_goes_through_both_ways_and_ends_in_order() {
    let server = tcp_server().await;
    let (mut p, _keep) = phone(local(), TunnelConfig::default()).await;
    let c = p.connect(server);
    p.write(c, b"ehello").await;
    assert_eq!(p.read(c, 5).await, b"hello");
    p.write(c, b" again").await;
    assert_eq!(p.read(c, 6).await, b" again");
    // the device closes its side: the server hears the end, says `bye`, closes; the device reads it to the end
    p.sock(c).close();
    assert_eq!(p.read(c, 16).await, b"bye");
    p.until("closed", |p| !p.sock(c).is_open()).await;
    // …and the tunnel has let the connection go
    p.until("forgotten", |p| p.tunnel.stats().tcp_open == 0).await;
    let st = p.tunnel.stats();
    assert_eq!((st.tcp_flows, st.tcp_refused), (1, 0));
    let x = _keep.2.exit_stats();
    assert_eq!((x.tcp_opened, x.tcp_failed, x.tcp_up, x.tcp_down), (1, 0, 12, 14));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn megabytes_arrive_whole_in_each_direction() {
    let server = tcp_server().await;
    // (small buffers: everything waits on everything else many times over)
    let cfg = TunnelConfig { tcp_receive_buffer: 16 * 1024, tcp_send_buffer: 16 * 1024, ..TunnelConfig::default() };
    let (mut p, _keep) = phone(local(), cfg).await;
    const N: usize = 3 * 1024 * 1024 + 17;

    let down = p.connect(server);
    let mut ask = vec![b'd'];
    ask.extend_from_slice(&(N as u32).to_be_bytes());
    p.write(down, &ask).await;
    let got = p.read(down, N + 1).await;
    assert_eq!(got.len(), N);
    assert!(got == pattern(N, 0), "the download is not what was sent");

    let up = p.connect(server);
    let data = pattern(N, 7);
    p.write(up, b"u").await;
    p.write(up, &data).await;
    p.sock(up).close();
    let answer = p.read(up, 16).await;
    assert_eq!(answer.len(), 16);
    assert_eq!(u64::from_be_bytes(answer[..8].try_into().unwrap()), N as u64);
    assert_eq!(u64::from_be_bytes(answer[8..].try_into().unwrap()), data.iter().map(|b| *b as u64).sum::<u64>());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn downloads_nobody_reads_do_not_pile_up() {
    let server = tcp_server().await;
    let cfg = TunnelConfig { max_stalled: 1, ..TunnelConfig::default() };
    let (mut p, _keep) = phone(local(), cfg).await;
    // three downloads, each more than the device's and the tunnel's buffers hold, and the device reads none
    const N: usize = 2 * 1024 * 1024;
    let mut ask = vec![b'd'];
    ask.extend_from_slice(&(N as u32).to_be_bytes());
    let conns: Vec<SocketHandle> = (0..3).map(|_| p.connect(server)).collect();
    for c in &conns {
        p.write(*c, &ask).await;
    }
    // all but one are given up — the ones stalled longest
    p.until("shed", |p| p.tunnel.stats().tcp_shed == 2 && p.tunnel.stats().tcp_open == 1).await;
    // A reset reaches a device that is not reading only if nothing crossed it on the way (a window probe's byte
    // does); otherwise the device hears it as soon as it says anything — here, when it reads at last.
    let mut got = [0usize; 3];
    p.until("reset", |p| {
        for (i, c) in conns.iter().enumerate() {
            let s = p.sock(*c);
            while s.can_recv() {
                let n = s.recv(|b| (b.len(), b.len())).unwrap_or(0);
                if n == 0 {
                    break;
                }
                got[i] += n;
            }
        }
        conns.iter().filter(|c| p.sock(**c).state() == tcp::State::Closed).count() == 2
    })
    .await;
    // the one left goes on, and a new connection works as ever
    let left = conns.iter().position(|c| p.sock(*c).state() != tcp::State::Closed).unwrap();
    let had = got[left];
    let echo = p.connect(server);
    p.write(echo, b"ehello").await;
    assert_eq!(p.read(echo, 5).await, b"hello");
    let rest = p.read(conns[left], N + 1).await;
    assert_eq!(had + rest.len(), N);
    assert!(rest == pattern(N, 0)[had..], "the download left is not what was sent");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn many_connections_at_once() {
    let server = tcp_server().await;
    let (mut p, _keep) = phone(local(), TunnelConfig::default()).await;
    let conns: Vec<SocketHandle> = (0..40).map(|_| p.connect(server)).collect();
    for (i, c) in conns.iter().enumerate() {
        p.write(*c, format!("e{i:04}").as_bytes()).await;
    }
    for (i, c) in conns.iter().enumerate() {
        assert_eq!(p.read(*c, 4).await, format!("{i:04}").as_bytes());
    }
    assert_eq!(p.tunnel.stats().tcp_open, 40);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_connection_the_exit_cannot_make_is_reset() {
    // a port nobody listens on
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let closed = l.local_addr().unwrap();
    drop(l);
    let (mut p, _keep) = phone(local(), TunnelConfig::default()).await;
    let c = p.connect(closed);
    p.until("reset", |p| p.sock(c).state() == tcp::State::Closed).await;
    p.until("forgotten", |p| p.tunnel.stats().tcp_open == 0).await;

    // somewhere the exit does not go (its own loopback, by default)
    let server = tcp_server().await;
    let (mut p, _keep) = phone(ExitConfig::default(), TunnelConfig::default()).await;
    let c = p.connect(server);
    p.until("reset", |p| p.sock(c).state() == tcp::State::Closed).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_device_reset_ends_the_far_connection() {
    // a server that says when its connection ended, and how
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = l.local_addr().unwrap();
    let (tx, mut ended) = tokio::sync::mpsc::unbounded_channel();
    let arrived = Arc::new(AtomicUsize::new(0));
    let seen = arrived.clone();
    tokio::spawn(async move {
        let (mut c, _) = l.accept().await.unwrap();
        let mut buf = [0u8; 64];
        let mut got = Vec::new();
        loop {
            match c.read(&mut buf).await {
                Ok(0) => break tx.send((got, "end")).unwrap(),
                Ok(n) => {
                    got.extend_from_slice(&buf[..n]);
                    seen.store(got.len(), Ordering::SeqCst);
                }
                Err(_) => break tx.send((got, "reset")).unwrap(),
            }
        }
    });
    let (mut p, _keep) = phone(local(), TunnelConfig::default()).await;
    let c = p.connect(server);
    p.write(c, b"half").await;
    // (a reset takes what is still on the way with it, as a reset does: wait until the bytes are there)
    p.until("arrived", |_| arrived.load(Ordering::SeqCst) == 4).await;
    p.sock(c).abort();
    p.until("forgotten", |p| p.tunnel.stats().tcp_open == 0).await;
    let (got, how) = tokio::time::timeout(Duration::from_secs(10), ended.recv()).await.unwrap().unwrap();
    assert_eq!(got, b"half");
    // (the exit's socket is closed, not reset with an RST: the server reads the end either way)
    assert!(how == "end" || how == "reset");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn past_the_limit_a_connection_is_refused() {
    let server = tcp_server().await;
    let cfg = TunnelConfig { max_tcp_flows: 2, ..TunnelConfig::default() };
    let (mut p, _keep) = phone(local(), cfg).await;
    let (a, b) = (p.connect(server), p.connect(server));
    p.write(a, b"ea").await;
    p.write(b, b"eb").await;
    assert_eq!(p.read(a, 1).await, b"a");
    assert_eq!(p.read(b, 1).await, b"b");
    let c = p.connect(server);
    p.until("refused", |p| p.sock(c).state() == tcp::State::Closed).await;
    let st = p.tunnel.stats();
    assert_eq!((st.tcp_open, st.tcp_refused), (2, 1));
    // the two that are there are untouched
    p.write(a, b"x").await;
    assert_eq!(p.read(a, 1).await, b"x");
}

// MARK: UDP

async fn udp_echo() -> SocketAddr {
    let s = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = s.local_addr().unwrap();
    tokio::spawn(async move {
        let mut buf = vec![0u8; 65536];
        while let Ok((n, from)) = s.recv_from(&mut buf).await {
            let _ = s.send_to(&buf[..n], from).await;
        }
    });
    addr
}

/// The next UDP packet the tunnel hands the device: (from, to, payload).
async fn next_udp(t: &Tunnel) -> (SocketAddr, SocketAddr, Vec<u8>) {
    loop {
        let ps = tokio::time::timeout(Duration::from_secs(10), t.recv(1)).await.expect("no packet").expect("stopped");
        if let Kind::Udp { src, dst, payload } = classify(&ps[0]) {
            return (src, dst, ps[0][payload].to_vec());
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn udp_goes_out_and_comes_back_to_the_socket_that_sent_it() {
    let echo = udp_echo().await;
    let keep = session(local()).await;
    let t = Tunnel::start(keep.2.clone(), TunnelConfig::default()).unwrap();
    let (a, b): (SocketAddr, SocketAddr) = ("10.111.0.2:5001".parse().unwrap(), "10.111.0.2:5002".parse().unwrap());
    assert!(t.send(udp_packet(a, echo, b"from a", 1500).unwrap()).await);
    assert_eq!(next_udp(&t).await, (echo, a, b"from a".to_vec()));
    assert!(t.send(udp_packet(b, echo, b"from b", 1500).unwrap()).await);
    assert_eq!(next_udp(&t).await, (echo, b, b"from b".to_vec()));
    // a full-size datagram (more than one of the link's datagrams carries)
    let big = pattern(1472, 3);
    assert!(t.send(udp_packet(a, echo, &big, 1500).unwrap()).await);
    assert_eq!(next_udp(&t).await, (echo, a, big));
    let st = t.stats();
    assert_eq!((st.udp_flows, st.not_carried), (2, 0));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_name_question_goes_to_the_exits_resolver() {
    // the exit's resolver: answers every question with the question and a mark
    let resolver = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let resolver_addr = resolver.local_addr().unwrap();
    tokio::spawn(async move {
        let mut buf = vec![0u8; 2048];
        while let Ok((n, from)) = resolver.recv_from(&mut buf).await {
            let mut a = buf[..n].to_vec();
            a.extend_from_slice(b"!");
            let _ = resolver.send_to(&a, from).await;
        }
    });
    let exit = ExitConfig { dns: vec![resolver_addr], ..local() };
    let keep = session(exit).await;
    let dns: IpAddr = "10.111.0.1".parse().unwrap();
    let t = Tunnel::start(keep.2.clone(), TunnelConfig { dns: vec![dns], ..TunnelConfig::default() }).unwrap();
    let app: SocketAddr = "10.111.0.2:5353".parse().unwrap();
    let asked = SocketAddr::new(dns, 53);
    assert!(t.send(udp_packet(app, asked, b"who is example.com", 1500).unwrap()).await);
    // the answer comes from the address that was asked
    assert_eq!(next_udp(&t).await, (asked, app, b"who is example.com!".to_vec()));
}

// MARK: its end

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_tunnel_ends_with_its_session_or_when_told() {
    let (_server, _client, s) = session(local()).await;
    let t = Tunnel::start(s.clone(), TunnelConfig::default()).unwrap();
    s.close(uu_link::CloseCode::Normal, "done").await;
    assert!(tokio::time::timeout(Duration::from_secs(10), t.recv(8)).await.unwrap().is_none());
    assert!(t.is_stopped());
    assert!(!t.send(Bytes::from_static(b"x")).await || t.is_stopped());

    let (_server, _client, s) = session(local()).await;
    let t = Tunnel::start(s, TunnelConfig::default()).unwrap();
    t.stop();
    assert!(tokio::time::timeout(Duration::from_secs(10), t.recv(8)).await.unwrap().is_none());

    // a session that is no exit's has no tunnel
    let (_server, _client, s) = session(local()).await;
    assert!(Tunnel::start(s, TunnelConfig { mtu: 100, ..TunnelConfig::default() }).is_err());
}
