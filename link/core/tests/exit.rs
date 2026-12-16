// The exit (docs/LINK.md「出口」) on loopback: a server that takes flows, a client that sends TCP connections and UDP
// datagrams out through it to servers on 127.0.0.1 — who gets an exit, the policy, a connection's two directions and
// their ends, a refused connection, many flows at once, UDP both ways (whole and in pieces), the resolver.

use std::{
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};

use async_trait::async_trait;
use bytes::Bytes;
use serde_json::json;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
};
use uu_link::{
    AuthDecision, AuthRequest, Authenticator, DialOptions, DialTarget, Endpoint, EndpointConfig, ExitConfig, FlowDest,
    FlowStatus, Hello, LinkError, ServerInfo, ServerOptions, Session, UdpDatagram, UdpPeer, binding::generate_link_key,
};

/// Accepts everyone; `features` is what it answers with (None: the server's own list).
struct Anyone {
    features: Mutex<Option<Vec<String>>>,
}

#[async_trait]
impl Authenticator for Anyone {
    async fn authenticate(&self, r: AuthRequest) -> AuthDecision {
        AuthDecision::Accept {
            principal: json!({"device": {"id": r.hello.device.id}}),
            features: self.features.lock().unwrap().clone(),
        }
    }
}

struct Server {
    ep: Endpoint,
    auth: Arc<Anyone>,
    sessions: tokio::sync::mpsc::UnboundedReceiver<Session>,
}

async fn server(exit: Option<ExitConfig>) -> Server {
    let mut cfg = EndpointConfig::server(generate_link_key(), 0);
    cfg.portmapper = Some(false);
    let ep = Endpoint::bind(cfg).await.unwrap();
    let auth = Arc::new(Anyone { features: Mutex::new(None) });
    let mut opts =
        ServerOptions::new(ServerInfo { id: "srv".into(), name: "Home".into(), platform: "test".into() }, auth.clone());
    opts.features = vec!["link".into()];
    opts.exit = exit;
    let listener = ep.listen(opts).unwrap();
    let (tx, sessions) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(s) = listener.accept().await {
            if tx.send(s).is_err() {
                break;
            }
        }
    });
    Server { ep, auth, sessions }
}

fn local() -> ExitConfig {
    ExitConfig { local: true, ..ExitConfig::default() }
}

async fn dial(s: &Server, exit: bool) -> Session {
    let ep = Endpoint::bind(EndpointConfig::client(generate_link_key())).await.unwrap();
    let target = DialTarget { id: s.ep.id(), relays: vec![], direct: vec![format!("127.0.0.1:{}", s.ep.port())] };
    let hello = Hello {
        credential: "Bearer x".into(),
        device: uu_link::Device { id: "phone".into(), name: "Phone".into() },
        app: uu_link::AppInfo { name: "test".into(), version: "1".into() },
        // (a client can't say `exit` by its own list: only `DialOptions::exit` asks)
        features: vec![],
    };
    ep.dial(&target, &hello, &DialOptions { exit, ..DialOptions::default() }).await.unwrap()
}

/// A TCP server on loopback: echoes, and at the client's end answers `bye` before its own.
async fn echo_server() -> SocketAddr {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut c, _)) = l.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 64 * 1024];
                loop {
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
                }
            });
        }
    });
    addr
}

async fn read_exactly(r: &mut uu_link::FlowReader, n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    while out.len() < n {
        match r.read_chunk(n - out.len()).await.unwrap() {
            Some(b) => out.extend_from_slice(&b),
            None => break,
        }
    }
    out
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_exit_session_is_asked_for_and_granted() {
    // a server that is no exit: asked or not, none
    let s = server(None).await;
    let c = dial(&s, true).await;
    assert!(!c.exit_available());
    assert_eq!(c.welcome().features, vec!["link"]);
    assert!(matches!(
        c.open_flow(&FlowDest::Addr("1.1.1.1:443".parse().unwrap())).await,
        Err(LinkError::InvalidArgument(_))
    ));

    // an exit: only the session that asked
    let s = server(Some(local())).await;
    let plain = dial(&s, false).await;
    assert!(!plain.exit_available());
    assert_eq!(plain.welcome().features, vec!["link"]);
    let asked = dial(&s, true).await;
    assert!(asked.exit_available());
    assert_eq!(asked.welcome().features, vec!["link", "exit"]);

    // an authenticator with its own list grants it by naming it
    *s.auth.features.lock().unwrap() = Some(vec!["screen".into()]);
    assert!(!dial(&s, true).await.exit_available());
    *s.auth.features.lock().unwrap() = Some(vec!["screen".into(), "exit".into()]);
    let c = dial(&s, true).await;
    assert!(c.exit_available());
    // …and still only to a session that asked
    assert!(!dial(&s, false).await.exit_available());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_tcp_flow_carries_both_directions_and_their_ends() {
    let mut s = server(Some(local())).await;
    let target = echo_server().await;
    let c = dial(&s, true).await;
    let srv = s.sessions.recv().await.unwrap();

    let mut f = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
    // written before the server has answered: the first bytes travel with the request
    f.writer.write_all(b"hello").await.unwrap();
    assert_eq!(f.reader.status().await.unwrap(), FlowStatus::Connected);
    assert_eq!(read_exactly(&mut f.reader, 5).await, b"hello");

    // a megabyte each way
    let big: Vec<u8> = (0..1_000_000u32).map(|i| (i * 7) as u8).collect();
    let (mut w, mut r) = (f.writer, f.reader);
    let send = {
        let big = big.clone();
        tokio::spawn(async move {
            w.write_all(&big).await.unwrap();
            w
        })
    };
    assert_eq!(read_exactly(&mut r, big.len()).await, big);
    let mut w = send.await.unwrap();

    // the client's end reaches the far server (which says `bye` and ends too): a half-closed connection still reads
    w.finish().await.unwrap();
    assert_eq!(read_exactly(&mut r, 3).await, b"bye");
    assert_eq!(r.read_chunk(16).await.unwrap(), None);

    let (cs, ss) = (c.exit_stats(), srv.exit_stats());
    assert_eq!((cs.tcp_opened, cs.tcp_failed), (1, 0));
    assert_eq!(cs.tcp_up, 5 + big.len() as u64);
    assert_eq!(cs.tcp_down, 5 + big.len() as u64 + 3);
    assert_eq!((ss.tcp_opened, ss.tcp_up, ss.tcp_down), (1, cs.tcp_up, cs.tcp_down));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_name_is_resolved_by_the_server() {
    let s = server(Some(local())).await;
    let target = echo_server().await;
    let c = dial(&s, true).await;
    let mut f = c.open_flow(&FlowDest::Name("localhost".into(), target.port())).await.unwrap();
    f.writer.write_all(b"hi").await.unwrap();
    assert_eq!(read_exactly(&mut f.reader, 2).await, b"hi");
    let mut f = c.open_flow(&FlowDest::Name("no-such-host.invalid".into(), 80)).await.unwrap();
    assert_eq!(f.reader.status().await.unwrap(), FlowStatus::NoSuchHost);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn what_fails_says_why() {
    // a port nobody listens on
    let closed = {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        l.local_addr().unwrap()
    };
    let s = server(Some(local())).await;
    let c = dial(&s, true).await;
    let mut f = c.open_flow(&FlowDest::Addr(closed)).await.unwrap();
    assert_eq!(f.reader.status().await.unwrap(), FlowStatus::Refused);
    // reading on reports it, it doesn't hang
    assert!(matches!(f.reader.read_chunk(16).await, Err(LinkError::Closed(m)) if m.contains("refused")));
    assert_eq!(c.exit_stats().tcp_failed, 1);

    // the policy: an exit to the internet alone reaches neither this computer nor its network, by address or by name
    let target = echo_server().await;
    let s = server(Some(ExitConfig::default())).await;
    let c = dial(&s, true).await;
    for dest in [
        FlowDest::Addr(target),
        FlowDest::Addr("192.168.1.1:80".parse().unwrap()),
        FlowDest::Addr("[::1]:80".parse().unwrap()),
        FlowDest::Addr("0.0.0.0:80".parse().unwrap()),
        FlowDest::Name("localhost".into(), target.port()),
    ] {
        let mut f = c.open_flow(&dest).await.unwrap();
        assert_eq!(f.reader.status().await.unwrap(), FlowStatus::NotAllowed, "{dest}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn many_flows_at_once_and_the_limit() {
    let s = server(Some(ExitConfig { max_tcp_flows: 40, ..local() })).await;
    let target = echo_server().await;
    let c = dial(&s, true).await;
    // more than the 32 RPC streams a plain session has room for
    let mut flows = Vec::new();
    for i in 0..40u32 {
        let mut f = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
        f.writer.write_all(&i.to_be_bytes()).await.unwrap();
        flows.push(f);
    }
    for (i, f) in flows.iter_mut().enumerate() {
        assert_eq!(read_exactly(&mut f.reader, 4).await, (i as u32).to_be_bytes());
    }
    // the 41st: busy
    let mut over = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
    assert_eq!(over.reader.status().await.unwrap(), FlowStatus::Busy);
    // one ends, there is room again
    drop(flows.pop());
    tokio::time::sleep(Duration::from_millis(200)).await;
    let mut again = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
    assert_eq!(again.reader.status().await.unwrap(), FlowStatus::Connected);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_far_end_closing_ends_the_flow() {
    let s = server(Some(local())).await;
    // a server that says one thing and closes
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut c, _)) = l.accept().await {
            let _ = c.write_all(b"once").await;
        }
    });
    let c = dial(&s, true).await;
    let mut f = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
    assert_eq!(read_exactly(&mut f.reader, 4).await, b"once");
    assert_eq!(f.reader.read_chunk(16).await.unwrap(), None);
    // the client giving up: the server's side goes away (its writes stop)
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = l.local_addr().unwrap();
    let (tx, mut gone) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((mut c, _)) = l.accept().await {
            let tx = tx.clone();
            tokio::spawn(async move {
                let chunk = [0u8; 16 * 1024];
                while c.write_all(&chunk).await.is_ok() {}
                let _ = tx.send(());
            });
        }
    });
    let mut f = c.open_flow(&FlowDest::Addr(target)).await.unwrap();
    assert!(f.reader.read_chunk(1024).await.unwrap().is_some());
    drop(f);
    tokio::time::timeout(Duration::from_secs(5), gone.recv()).await.expect("the far connection was closed");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn udp_flows_both_ways() {
    let mut s = server(Some(local())).await;
    let echo = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let target = echo.local_addr().unwrap();
    let (seen_tx, mut seen) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        let mut buf = vec![0u8; 65536];
        while let Ok((n, from)) = echo.recv_from(&mut buf).await {
            let _ = seen_tx.send(from);
            let _ = echo.send_to(&buf[..n], from).await;
        }
    });
    let c = dial(&s, true).await;
    let srv = s.sessions.recv().await.unwrap();
    let send = |flow: u16, payload: Vec<u8>| {
        c.send_udp_flow(&UdpDatagram { flow, peer: UdpPeer::Addr(target), payload: Bytes::from(payload) })
    };
    let recv = || async { tokio::time::timeout(Duration::from_secs(3), c.recv_udp_flow()).await.unwrap().unwrap() };

    send(1, b"one".to_vec()).unwrap();
    let d = recv().await;
    assert_eq!((d.flow, d.peer, &d.payload[..]), (1, UdpPeer::Addr(target), &b"one"[..]));
    // a flow is one socket on the server: the same source port for every datagram of it, another for another flow
    send(1, b"again".to_vec()).unwrap();
    assert_eq!(&recv().await.payload[..], b"again");
    send(2, b"other".to_vec()).unwrap();
    assert_eq!(recv().await.flow, 2);
    let (a, b, other) = (seen.recv().await.unwrap(), seen.recv().await.unwrap(), seen.recv().await.unwrap());
    assert_eq!(a, b);
    assert_ne!(a.port(), other.port());

    // larger than one of the link's datagrams: in two pieces, whole again on both sides
    let big: Vec<u8> = (0..1460u32).map(|i| (i * 3) as u8).collect();
    assert!(big.len() + 10 > c.max_datagram_size());
    send(1, big.clone()).unwrap();
    let d = recv().await;
    assert_eq!((d.flow, &d.payload[..]), (1, &big[..]));
    // far too large: not carried
    assert!(send(1, vec![0u8; 4000]).is_err());

    // not allowed: dropped, and counted
    let lan = UdpPeer::Addr("192.168.1.1:53".parse().unwrap());
    c.send_udp_flow(&UdpDatagram { flow: 3, peer: lan, payload: Bytes::from_static(b"x") }).unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    let (cs, ss) = (c.exit_stats(), srv.exit_stats());
    assert_eq!((cs.udp_up, cs.udp_down), (5, 4));
    assert_eq!((ss.udp_up, ss.udp_down), (4, 4));
    assert_eq!(ss.udp_dropped, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resolver_datagrams_go_to_the_servers_resolver() {
    // a "resolver" on loopback that answers every question with its bytes reversed
    let dns = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let dns_addr = dns.local_addr().unwrap();
    tokio::spawn(async move {
        let mut buf = vec![0u8; 2048];
        while let Ok((n, from)) = dns.recv_from(&mut buf).await {
            let mut a = buf[..n].to_vec();
            a.reverse();
            let _ = dns.send_to(&a, from).await;
        }
    });
    // (the resolver the server is configured with is reached whatever the policy says: it is the server's own)
    let s = server(Some(ExitConfig { dns: vec![dns_addr], ..ExitConfig::default() })).await;
    let c = dial(&s, true).await;
    c.send_udp_flow(&UdpDatagram { flow: 53, peer: UdpPeer::Resolver, payload: Bytes::from_static(b"question") })
        .unwrap();
    let d = tokio::time::timeout(Duration::from_secs(3), c.recv_udp_flow()).await.unwrap().unwrap();
    assert_eq!((d.flow, d.peer, &d.payload[..]), (53, UdpPeer::Resolver, &b"noitseuq"[..]));
}
