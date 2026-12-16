//! The probe's exit modes (docs/LINK.md「出口」):
//!
//!     uu-link-probe target [--port 47990] [--bind <ip>]
//!     uu-link-probe socks <id> <ip:port>[,…] [--listen 127.0.0.1:1080] [--token <t>] [--relay <url>] [--bind <ip>]
//!     uu-link-probe exit-bench <id> <ip:port>[,…] --target <ip:port> [--mib 64] [--connects 40] [--parallel 8]
//!             [--direct] [--token <t>] [--relay <url>] [--bind <ip>]
//!
//! `target` is something to reach: a TCP server whose connections start with a line — `D <bytes>` (it sends that
//! many), `U` (it reads to the end and answers the count), `E` (echo) — and a UDP echo on the same port. `socks` is a
//! SOCKS5 proxy (CONNECT) whose connections leave through the server's exit: point curl or a browser at it.
//! `exit-bench` measures the exit against a `target`: time to the first byte of a new connection, a download and an
//! upload, parallel downloads, a UDP echo's round trips, a DNS query through the server's resolver; `--direct` runs
//! the same from this machine without the link, for the ratio.

use std::{
    net::SocketAddr,
    process::exit,
    sync::Arc,
    time::{Duration, Instant},
};

use bytes::Bytes;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream, UdpSocket},
};
use uu_link::{
    DialOptions, DialTarget, Endpoint, EndpointConfig, FlowDest, FlowStatus, Session, UdpDatagram, UdpPeer,
    binding::generate_link_key,
};

use crate::{bind_ips, flag, pct, probe_hello, usage};

// MARK: target

pub async fn target(args: &[String]) {
    let port: u16 = flag(args, "--port").map(|p| p.parse().unwrap_or_else(|_| usage())).unwrap_or(47990);
    let ip = flag(args, "--bind").unwrap_or_else(|| "0.0.0.0".into());
    let addr: SocketAddr = format!("{ip}:{port}").parse().unwrap_or_else(|_| usage());
    let tcp = TcpListener::bind(addr).await.unwrap_or_else(|e| {
        eprintln!("probe: {addr}: {e}");
        exit(1)
    });
    let udp = UdpSocket::bind(addr).await.unwrap_or_else(|e| {
        eprintln!("probe: udp {addr}: {e}");
        exit(1)
    });
    println!("target {addr} (tcp: D <bytes> / U / E; udp: echo)");
    tokio::spawn(async move {
        let mut buf = vec![0u8; 65536];
        while let Ok((n, from)) = udp.recv_from(&mut buf).await {
            let _ = udp.send_to(&buf[..n], from).await;
        }
    });
    loop {
        let Ok((c, _)) = tcp.accept().await else { continue };
        tokio::spawn(target_conn(c));
    }
}

async fn target_conn(c: TcpStream) {
    let _ = c.set_nodelay(true);
    let (r, mut w) = c.into_split();
    let mut r = BufReader::new(r);
    let mut line = String::new();
    if r.read_line(&mut line).await.is_err() {
        return;
    }
    let mut words = line.split_whitespace();
    match words.next() {
        Some("D") => {
            let mut left: u64 = words.next().and_then(|n| n.parse().ok()).unwrap_or(0);
            let chunk = vec![0x5au8; 256 * 1024];
            while left > 0 {
                let n = left.min(chunk.len() as u64) as usize;
                if w.write_all(&chunk[..n]).await.is_err() {
                    return;
                }
                left -= n as u64;
            }
            let _ = w.shutdown().await;
        }
        Some("U") => {
            let mut buf = vec![0u8; 256 * 1024];
            let mut total = 0u64;
            loop {
                match r.read(&mut buf).await {
                    Ok(0) => break,
                    Ok(n) => total += n as u64,
                    Err(_) => return,
                }
            }
            let _ = w.write_all(format!("{total}\n").as_bytes()).await;
            let _ = w.shutdown().await;
        }
        Some("E") => {
            let mut buf = vec![0u8; 64 * 1024];
            loop {
                match r.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if w.write_all(&buf[..n]).await.is_err() {
                            break;
                        }
                    }
                }
            }
        }
        _ => {}
    }
}

// MARK: dialing an exit

pub(crate) async fn dial_exit(args: &[String]) -> (Endpoint, Session) {
    if args.len() < 2 {
        usage();
    }
    let id = args[0].clone();
    let direct: Vec<String> = args[1].split(',').filter(|a| !a.is_empty()).map(String::from).collect();
    let token = flag(args, "--token").unwrap_or_else(|| "probe".into());
    let relays: Vec<String> = flag(args, "--relay").into_iter().collect();
    let mut cfg = EndpointConfig::client(generate_link_key());
    cfg.relays = relays.clone();
    cfg.bind_ips = bind_ips(args);
    let ep = Endpoint::bind(cfg).await.unwrap();
    let t0 = Instant::now();
    let opts = DialOptions { exit: true, compact: args.iter().any(|a| a == "--compact"), ..DialOptions::default() };
    let s = match ep.dial(&DialTarget { id, relays, direct }, &probe_hello(&token), &opts).await {
        Ok(s) => s,
        Err(e) => {
            eprintln!("probe: {e}");
            exit(1)
        }
    };
    if !s.exit_available() {
        eprintln!("probe: the server is no exit (serve --exit)");
        exit(1)
    }
    eprintln!(
        "session: {:.1} ms to welcome, path {:?}, max datagram {}",
        t0.elapsed().as_secs_f64() * 1e3,
        s.path().kind,
        s.max_datagram_size()
    );
    (ep, s)
}

// MARK: socks

pub async fn socks(args: &[String]) {
    let (_ep, s) = dial_exit(args).await;
    let listen = flag(args, "--listen").unwrap_or_else(|| "127.0.0.1:1080".into());
    let l = TcpListener::bind(&listen).await.unwrap_or_else(|e| {
        eprintln!("probe: {listen}: {e}");
        exit(1)
    });
    println!("socks5 {listen}");
    let stats = s.clone();
    tokio::spawn(async move {
        let mut last = stats.exit_stats();
        loop {
            tokio::time::sleep(Duration::from_secs(10)).await;
            let now = stats.exit_stats();
            if now != last {
                eprintln!(
                    "exit: tcp {} flows ({} failed) up {:.1} MB down {:.1} MB",
                    now.tcp_opened,
                    now.tcp_failed,
                    now.tcp_up as f64 / 1e6,
                    now.tcp_down as f64 / 1e6
                );
                last = now;
            }
        }
    });
    loop {
        tokio::select! {
            c = l.accept() => {
                if let Ok((c, _)) = c {
                    tokio::spawn(socks_conn(s.clone(), c));
                }
            }
            info = s.closed() => {
                eprintln!("probe: session closed: {}", info.describe());
                exit(1)
            }
        }
    }
}

async fn socks_conn(s: Session, mut c: TcpStream) -> Option<()> {
    let _ = c.set_nodelay(true);
    // greeting: version, methods → no authentication
    let mut h = [0u8; 2];
    c.read_exact(&mut h).await.ok()?;
    if h[0] != 5 {
        return None;
    }
    let mut methods = vec![0u8; h[1] as usize];
    c.read_exact(&mut methods).await.ok()?;
    c.write_all(&[5, 0]).await.ok()?;
    // request: version, command, reserved, address type
    let mut r = [0u8; 4];
    c.read_exact(&mut r).await.ok()?;
    let dest = match r[3] {
        1 => {
            let mut a = [0u8; 6];
            c.read_exact(&mut a).await.ok()?;
            FlowDest::Addr(SocketAddr::from(([a[0], a[1], a[2], a[3]], u16::from_be_bytes([a[4], a[5]]))))
        }
        4 => {
            let mut a = [0u8; 18];
            c.read_exact(&mut a).await.ok()?;
            let mut o = [0u8; 16];
            o.copy_from_slice(&a[..16]);
            FlowDest::Addr(SocketAddr::from((o, u16::from_be_bytes([a[16], a[17]]))))
        }
        3 => {
            let mut n = [0u8; 1];
            c.read_exact(&mut n).await.ok()?;
            let mut name = vec![0u8; n[0] as usize + 2];
            c.read_exact(&mut name).await.ok()?;
            let port = u16::from_be_bytes([name[n[0] as usize], name[n[0] as usize + 1]]);
            name.truncate(n[0] as usize);
            FlowDest::Name(String::from_utf8(name).ok()?, port)
        }
        _ => return None,
    };
    if r[1] != 1 {
        c.write_all(&[5, 7, 0, 1, 0, 0, 0, 0, 0, 0]).await.ok()?;
        return None;
    }
    let mut flow = s.open_flow(&dest).await.ok()?;
    let reply = match flow.reader.status().await {
        Ok(FlowStatus::Connected) => 0,
        Ok(FlowStatus::Refused) => 5,
        Ok(FlowStatus::Unreachable | FlowStatus::NoSuchHost) => 4,
        Ok(FlowStatus::NotAllowed) => 2,
        Ok(FlowStatus::TimedOut) => 6,
        _ => 1,
    };
    c.write_all(&[5, reply, 0, 1, 0, 0, 0, 0, 0, 0]).await.ok()?;
    if reply != 0 {
        return None;
    }
    let (mut cr, mut cw) = c.into_split();
    let (mut fw, mut fr) = (flow.writer, flow.reader);
    let up = async {
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            match cr.read(&mut buf).await {
                Ok(0) => {
                    let _ = fw.finish().await;
                    return true;
                }
                Ok(n) => {
                    if fw.write_all(&buf[..n]).await.is_err() {
                        return false;
                    }
                }
                Err(_) => return false,
            }
        }
    };
    let down = async {
        loop {
            match fr.read_chunk(64 * 1024).await {
                Ok(Some(b)) => {
                    if cw.write_all(&b).await.is_err() {
                        return false;
                    }
                }
                Ok(None) => {
                    let _ = cw.shutdown().await;
                    return true;
                }
                Err(_) => return false,
            }
        }
    };
    tokio::pin!(up, down);
    tokio::select! {
        ok = &mut up => if ok { down.await; },
        ok = &mut down => if ok { up.await; },
    }
    Some(())
}

// MARK: exit-bench

/// One connection to the target: through the exit, or straight from here.
enum Conn {
    Flow(uu_link::Flow),
    Tcp(TcpStream),
}

impl Conn {
    async fn open(via: &Option<Session>, target: SocketAddr) -> Result<Conn, String> {
        match via {
            Some(s) => s.open_flow(&FlowDest::Addr(target)).await.map(Conn::Flow).map_err(|e| e.to_string()),
            None => {
                let c = TcpStream::connect(target).await.map_err(|e| e.to_string())?;
                let _ = c.set_nodelay(true);
                Ok(Conn::Tcp(c))
            }
        }
    }

    async fn write(&mut self, data: &[u8]) -> Result<(), String> {
        match self {
            Conn::Flow(f) => f.writer.write_all(data).await.map_err(|e| e.to_string()),
            Conn::Tcp(c) => c.write_all(data).await.map_err(|e| e.to_string()),
        }
    }

    async fn finish(&mut self) {
        match self {
            Conn::Flow(f) => {
                let _ = f.writer.finish().await;
            }
            Conn::Tcp(c) => {
                let _ = c.shutdown().await;
            }
        }
    }

    /// The next bytes (their count); 0 at the end.
    async fn read(&mut self, buf: &mut [u8]) -> Result<usize, String> {
        match self {
            Conn::Flow(f) => match f.reader.read_chunk(buf.len()).await {
                Ok(Some(b)) => {
                    buf[..b.len()].copy_from_slice(&b);
                    Ok(b.len())
                }
                Ok(None) => Ok(0),
                Err(e) => Err(e.to_string()),
            },
            Conn::Tcp(c) => c.read(buf).await.map_err(|e| e.to_string()),
        }
    }
}

async fn first_byte(via: &Option<Session>, target: SocketAddr) -> Result<f64, String> {
    let t = Instant::now();
    let mut c = Conn::open(via, target).await?;
    c.write(b"E\nx").await?;
    let mut b = [0u8; 16];
    match c.read(&mut b).await? {
        0 => Err("closed".into()),
        _ => Ok(t.elapsed().as_secs_f64() * 1e3),
    }
}

async fn download(via: &Option<Session>, target: SocketAddr, bytes: u64) -> Result<f64, String> {
    let t = Instant::now();
    let mut c = Conn::open(via, target).await?;
    c.write(format!("D {bytes}\n").as_bytes()).await?;
    let mut buf = vec![0u8; 256 * 1024];
    let mut got = 0u64;
    loop {
        match c.read(&mut buf).await? {
            0 => break,
            n => got += n as u64,
        }
    }
    if got != bytes {
        return Err(format!("{got} of {bytes} bytes"));
    }
    Ok(bytes as f64 * 8.0 / 1e6 / t.elapsed().as_secs_f64())
}

async fn upload(via: &Option<Session>, target: SocketAddr, bytes: u64) -> Result<f64, String> {
    let t = Instant::now();
    let mut c = Conn::open(via, target).await?;
    c.write(b"U\n").await?;
    let chunk = vec![0xa5u8; 256 * 1024];
    let mut left = bytes;
    while left > 0 {
        let n = left.min(chunk.len() as u64) as usize;
        c.write(&chunk[..n]).await?;
        left -= n as u64;
    }
    c.finish().await;
    let mut buf = [0u8; 64];
    let n = c.read(&mut buf).await?;
    let said: u64 = std::str::from_utf8(&buf[..n]).ok().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
    if said != bytes {
        return Err(format!("the target counted {said} of {bytes} bytes"));
    }
    Ok(bytes as f64 * 8.0 / 1e6 / t.elapsed().as_secs_f64())
}

fn cpu_seconds() -> f64 {
    // user + system time of this process
    let mut u = std::mem::MaybeUninit::<libc_rusage::Rusage>::uninit();
    // SAFETY: getrusage fills the struct it is given
    unsafe {
        if libc_rusage::getrusage(0, u.as_mut_ptr()) != 0 {
            return 0.0;
        }
        let u = u.assume_init();
        u.utime.sec as f64 + u.utime.usec as f64 / 1e6 + u.stime.sec as f64 + u.stime.usec as f64 / 1e6
    }
}

/// `getrusage` without a dependency (the probe has none on libc).
mod libc_rusage {
    #[repr(C)]
    pub struct Timeval {
        pub sec: i64,
        #[cfg(target_os = "macos")]
        pub usec: i32,
        #[cfg(not(target_os = "macos"))]
        pub usec: i64,
    }
    #[repr(C)]
    pub struct Rusage {
        pub utime: Timeval,
        pub stime: Timeval,
        pub rest: [i64; 14],
    }
    unsafe extern "C" {
        pub fn getrusage(who: i32, usage: *mut Rusage) -> i32;
    }
}

async fn udp_echo(s: &Session, target: SocketAddr, n: u32, size: usize) -> (Vec<f64>, u32) {
    let t0 = Instant::now();
    let mut rtts = Vec::new();
    let recv = async {
        while let Some(d) = s.recv_udp_flow().await {
            if d.flow != 7 || d.payload.len() < 8 {
                continue;
            }
            let sent = u64::from_be_bytes(d.payload[..8].try_into().unwrap());
            rtts.push(t0.elapsed().as_micros() as f64 / 1e3 - sent as f64 / 1e3);
        }
    };
    let send = async {
        let mut tick = tokio::time::interval(Duration::from_millis(20));
        for _ in 0..n {
            tick.tick().await;
            let mut p = vec![0u8; size.max(8)];
            p[..8].copy_from_slice(&(t0.elapsed().as_micros() as u64).to_be_bytes());
            let _ = s.send_udp_flow(&UdpDatagram { flow: 7, peer: UdpPeer::Addr(target), payload: Bytes::from(p) });
        }
        tokio::time::sleep(Duration::from_millis(1000)).await;
    };
    tokio::select! {
        _ = recv => {}
        _ = send => {}
    }
    let lost = n - rtts.len() as u32;
    (rtts, lost)
}

async fn dns_query(s: &Session, name: &str) -> Option<(f64, usize, u8)> {
    // one A question, recursion desired
    let mut q = vec![0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in name.split('.') {
        q.push(label.len() as u8);
        q.extend_from_slice(label.as_bytes());
    }
    q.extend_from_slice(&[0, 0, 1, 0, 1]);
    let t = Instant::now();
    s.send_udp_flow(&UdpDatagram { flow: 53, peer: UdpPeer::Resolver, payload: Bytes::from(q) }).ok()?;
    let answer = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let d = s.recv_udp_flow().await?;
            if d.flow == 53 && d.peer == UdpPeer::Resolver && d.payload.len() >= 12 {
                return Some(d);
            }
        }
    })
    .await
    .ok()??;
    let answers = u16::from_be_bytes([answer.payload[6], answer.payload[7]]) as usize;
    Some((t.elapsed().as_secs_f64() * 1e3, answers, answer.payload[3] & 0x0f))
}

pub async fn bench(args: &[String]) {
    let target: SocketAddr = flag(args, "--target").and_then(|t| t.parse().ok()).unwrap_or_else(|| usage());
    let mib: u64 = flag(args, "--mib").map(|v| v.parse().unwrap_or_else(|_| usage())).unwrap_or(64);
    let connects: u32 = flag(args, "--connects").map(|v| v.parse().unwrap_or_else(|_| usage())).unwrap_or(40);
    let parallel: u32 = flag(args, "--parallel").map(|v| v.parse().unwrap_or_else(|_| usage())).unwrap_or(8);
    let direct = args.iter().any(|a| a == "--direct");
    // `--tests first,down,up,par,udp,dns`: only these
    let tests = flag(args, "--tests");
    let on = |t: &str| tests.as_ref().is_none_or(|l| l.split(',').any(|x| x == t));
    let (ep, via) = if direct {
        (None, None)
    } else {
        let (ep, s) = dial_exit(args).await;
        (Some(ep), Some(s))
    };
    let label = if direct { "direct" } else { "exit" };
    let bytes = mib << 20;

    // let the path settle (hole punching, MTU discovery) before timing anything
    tokio::time::sleep(Duration::from_millis(if direct { 0 } else { 1500 })).await;
    if let Some(s) = &via {
        eprintln!("path {:?}, max datagram {}", s.path().kind, s.max_datagram_size());
    }

    let mut ms = Vec::new();
    let mut failed = 0;
    for _ in 0..if on("first") { connects } else { 0 } {
        match first_byte(&via, target).await {
            Ok(t) => ms.push(t),
            Err(_) => failed += 1,
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    if on("first") {
        if ms.is_empty() {
            eprintln!("probe: no connection to {target} worked");
            exit(1)
        }
        println!(
            "{label} first byte of a new connection: p50 {:.1} ms, p90 {:.1} ms, max {:.1} ms ({} ok, {failed} failed)",
            pct(&mut ms, 0.5),
            pct(&mut ms, 0.9),
            pct(&mut ms, 1.0),
            ms.len()
        );
    }

    let lost_before = via.as_ref().map(|s| s.stats().packets_lost).unwrap_or(0);
    let cpu = cpu_seconds();
    let t = Instant::now();
    if on("down") {
        match download(&via, target, bytes).await {
            Ok(mbps) => println!(
                "{label} download {mib} MiB: {mbps:.1} Mbps (this process {:.0} % of a core)",
                (cpu_seconds() - cpu) / t.elapsed().as_secs_f64() * 100.0
            ),
            Err(e) => println!("{label} download failed: {e}"),
        }
    }
    let cpu = cpu_seconds();
    let t = Instant::now();
    if on("up") {
        match upload(&via, target, bytes).await {
            Ok(mbps) => println!(
                "{label} upload {mib} MiB: {mbps:.1} Mbps (this process {:.0} % of a core; {} packets lost)",
                (cpu_seconds() - cpu) / t.elapsed().as_secs_f64() * 100.0,
                via.as_ref().map(|s| s.stats().packets_lost).unwrap_or(0) - lost_before
            ),
            Err(e) => println!("{label} upload failed: {e}"),
        }
    }
    if parallel > 1 && on("par") {
        let t = Instant::now();
        let via = Arc::new(via.clone());
        let each = bytes / parallel as u64;
        let mut set = tokio::task::JoinSet::new();
        for _ in 0..parallel {
            let via = via.clone();
            set.spawn(async move { download(&via, target, each).await });
        }
        let mut ok = 0;
        while let Some(r) = set.join_next().await {
            if matches!(r, Ok(Ok(_))) {
                ok += 1;
            }
        }
        println!(
            "{label} {parallel} downloads at once ({ok} ok): {:.1} Mbps together",
            (each * ok) as f64 * 8.0 / 1e6 / t.elapsed().as_secs_f64()
        );
    }
    if let Some(s) = via.as_ref().filter(|_| on("udp")) {
        let (mut rtts, lost) = udp_echo(s, target, 200, 200).await;
        if rtts.is_empty() {
            println!("exit udp echo: nothing came back ({lost} lost)");
        } else {
            println!(
                "exit udp echo 50 Hz: p50 {:.1} ms, p90 {:.1} ms, p99 {:.1} ms, {lost} of 200 lost",
                pct(&mut rtts, 0.5),
                pct(&mut rtts, 0.9),
                pct(&mut rtts, 0.99)
            );
        }
        let (rtts, lost) = udp_echo(s, target, 20, 1400).await;
        println!("exit udp echo of 1400 bytes (max datagram {}): {} of 20 back", s.max_datagram_size(), 20 - lost);
        let _ = rtts;
    }
    if let Some(s) = via.as_ref().filter(|_| on("dns")) {
        let name = flag(args, "--name").unwrap_or_else(|| "www.wikipedia.org".into());
        match dns_query(s, &name).await {
            Some((ms, answers, rcode)) => println!("exit dns {name}: {answers} answers (rcode {rcode}) in {ms:.1} ms"),
            None => println!("exit dns: no answer"),
        }
    }
    if let Some(s) = &via {
        let st = s.stats();
        println!(
            "link: rtt {:.1}/{:.1}/{:.1} ms, {} packets lost, path {:?}",
            st.rtt_min_ms, st.rtt_p50_ms, st.rtt_p90_ms, st.packets_lost, st.path
        );
        s.close(uu_link::CloseCode::Normal, "done").await;
    }
    if let Some(ep) = ep {
        ep.close().await;
    }
}
