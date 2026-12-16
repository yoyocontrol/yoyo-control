//! The exit: a session's client sends its internet traffic out through the server (docs/LINK.md「出口」). Not IP
//! packets in a tunnel: **flows**. A TCP connection is one QUIC stream the server joins to a socket of its own; UDP
//! goes in datagrams of channel 6, each naming its flow and its far address. So the lossy leg (the phone's) is
//! carried by the link's own transport — per-flow streams, its congestion control, no TCP inside TCP — and the
//! server needs no tunnel device, no routing, no privileges: it opens ordinary sockets.
//!
//! A server takes them when its options say so (`ServerOptions::exit`); its sessions' `welcome` then lists `exit`.
//! QUIC only (a browser has no use for it).

use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use bytes::{BufMut, Bytes, BytesMut};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, UdpSocket},
    sync::Semaphore,
};

use crate::{
    datagram,
    error::{LinkError, Result},
    log::debug,
    session::Inner,
    transport::{RecvHalf, SendHalf},
};

/// The `welcome` feature of a server that takes flows.
pub const EXIT_FEATURE: &str = "exit";
/// Byte 0 of a flow's stream. (An RPC stream starts with its head's length, a u32 ≤ 64 KiB: its byte 0 is 0.)
pub const FLOW_STREAM: u8 = 0xF1;
/// The datagram channel of UDP flows.
pub const FLOW_CHANNEL: u8 = 6;
/// TCP flows a session may have open at once (the QUIC stream limit of an exit session is this, the RPC streams and
/// the control stream).
pub const MAX_TCP_FLOWS: u32 = 1024;
/// UDP flows (the client's sockets) a session may have at once; past it the idlest gives way.
pub const MAX_UDP_FLOWS: usize = 1024;
/// A UDP flow nobody used for this long is forgotten (its socket closed).
pub const UDP_IDLE: Duration = Duration::from_secs(120);
/// A TCP flow with one direction ended and nothing moving in the other for this long is closed (what a NAT gives a
/// half-closed connection): the far side of a connection the client is done with may never close it.
pub const TCP_HALF_IDLE: Duration = Duration::from_secs(120);
/// What one flow's stream may hold unread (QUIC's stream receive window; both sides of an exit session). A stream
/// moves at most this much a round trip, so the default 1.25 MB is 250 Mbps at 40 ms; this is 800 Mbps at 40 ms and
/// 210 at 150 ms. Its bound is noq's stream buffer, which closes the connection ("too many gaps in stream buffer")
/// past 2048 chunks: the patched one (`vendor/noq-proto`) joins chunks that touch, so only real holes count, and
/// 4 000 000 bytes cannot hold 2048 of them even at the smallest packets (1200-byte MTU, a frame 5/6 of one).
pub(crate) const FLOW_WINDOW: u32 = 4_000_000;
/// What an exit session's streams may hold unread together on the server.
pub(crate) const SERVER_RECEIVE_WINDOW: u32 = 32 << 20;

/// What an exit session's client holds: unread in one flow's stream, unread in all of them together, sent and not
/// yet acknowledged (`None`: noq's bound), datagrams not yet taken.
#[derive(Debug, Clone, Copy)]
pub(crate) struct ClientWindows {
    pub stream: u32,
    pub receive: u32,
    pub send: Option<u64>,
    pub datagrams: usize,
}

impl ClientWindows {
    pub(crate) const FULL: ClientWindows =
        ClientWindows { stream: FLOW_WINDOW, receive: SERVER_RECEIVE_WINDOW, send: None, datagrams: 4 << 20 };
    /// `DialOptions::compact`: at most 10 MB in the transport whatever the device's apps do (a stream still moves
    /// 1 MB a round trip: 200 Mbps at 40 ms, 80 at 100 ms).
    pub(crate) const COMPACT: ClientWindows =
        ClientWindows { stream: 1_000_000, receive: 6_000_000, send: Some(3_000_000), datagrams: 1 << 20 };
}

const KIND_TCP: u8 = 1;
const ATYP_NAME: u8 = 3;
const ATYP_V4: u8 = 4;
const ATYP_V6: u8 = 6;
/// A UDP datagram for the server's own DNS resolver (no address on the wire).
const ATYP_RESOLVER: u8 = 1;
const FLAG_FRAGMENT: u8 = 0x10;
/// A fragmented datagram's pieces must arrive within this.
const REASSEMBLY: Duration = Duration::from_secs(2);

/// What a server lets its sessions reach, and how much.
#[derive(Debug, Clone)]
pub struct ExitConfig {
    /// Private networks (RFC 1918, CGNAT, link-local, ULA): the server's own LAN. Default no: only the internet.
    pub lan: bool,
    /// This computer itself (loopback). Default no.
    pub local: bool,
    /// Where resolver datagrams go; empty: the system's resolver (`/etc/resolv.conf`), else 1.1.1.1.
    pub dns: Vec<SocketAddr>,
    pub max_tcp_flows: u32,
    pub max_udp_flows: usize,
    pub connect_timeout: Duration,
    pub udp_idle: Duration,
    pub tcp_half_idle: Duration,
}

impl Default for ExitConfig {
    fn default() -> Self {
        ExitConfig {
            lan: false,
            local: false,
            dns: Vec::new(),
            max_tcp_flows: MAX_TCP_FLOWS,
            max_udp_flows: MAX_UDP_FLOWS,
            connect_timeout: Duration::from_secs(10),
            udp_idle: UDP_IDLE,
            tcp_half_idle: TCP_HALF_IDLE,
        }
    }
}

impl ExitConfig {
    /// The defaults with these reaches; `dns` as `ip` or `ip:port` (the bindings' settings).
    pub fn reaching(lan: bool, local: bool, dns: &[String]) -> std::result::Result<Self, String> {
        let dns = dns
            .iter()
            .map(|a| {
                a.parse::<SocketAddr>()
                    .or_else(|_| a.parse::<IpAddr>().map(|ip| SocketAddr::new(ip, 53)))
                    .map_err(|_| format!("exit dns {a:?} is no address"))
            })
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(ExitConfig { lan, local, dns, ..ExitConfig::default() })
    }

    /// Whether a session may reach `ip`.
    pub fn allows(&self, ip: IpAddr) -> bool {
        match classify(ip) {
            Reach::Never => false,
            Reach::Local => self.local,
            Reach::Lan => self.lan,
            Reach::Internet => true,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reach {
    Never,
    Local,
    Lan,
    Internet,
}

fn classify(ip: IpAddr) -> Reach {
    match ip.to_canonical() {
        IpAddr::V4(a) => {
            let o = a.octets();
            if a.is_unspecified() || a.is_multicast() || a.is_broadcast() || o[0] == 0 || o[0] >= 240 {
                Reach::Never
            } else if a.is_loopback() {
                Reach::Local
            } else if a.is_private() || a.is_link_local() || (o[0] == 100 && (64..128).contains(&o[1])) {
                Reach::Lan
            } else {
                Reach::Internet
            }
        }
        IpAddr::V6(a) => {
            let s = a.segments();
            if a.is_unspecified() || a.is_multicast() {
                Reach::Never
            } else if a.is_loopback() {
                Reach::Local
            } else if s[0] & 0xfe00 == 0xfc00 || s[0] & 0xffc0 == 0xfe80 {
                Reach::Lan
            } else {
                Reach::Internet
            }
        }
    }
}

/// How a TCP flow's connection attempt ended (the server's first byte on the stream).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FlowStatus {
    Connected,
    Refused,
    Unreachable,
    TimedOut,
    /// The server's policy does not let this session reach the address.
    NotAllowed,
    /// The name did not resolve.
    NoSuchHost,
    /// Too many flows.
    Busy,
    Failed,
}

impl FlowStatus {
    pub fn code(self) -> u8 {
        match self {
            FlowStatus::Connected => 0,
            FlowStatus::Refused => 1,
            FlowStatus::Unreachable => 2,
            FlowStatus::TimedOut => 3,
            FlowStatus::NotAllowed => 4,
            FlowStatus::NoSuchHost => 5,
            FlowStatus::Busy => 6,
            FlowStatus::Failed => 7,
        }
    }

    pub fn from_code(c: u8) -> FlowStatus {
        match c {
            0 => FlowStatus::Connected,
            1 => FlowStatus::Refused,
            2 => FlowStatus::Unreachable,
            3 => FlowStatus::TimedOut,
            4 => FlowStatus::NotAllowed,
            5 => FlowStatus::NoSuchHost,
            6 => FlowStatus::Busy,
            _ => FlowStatus::Failed,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            FlowStatus::Connected => "connected",
            FlowStatus::Refused => "refused",
            FlowStatus::Unreachable => "unreachable",
            FlowStatus::TimedOut => "timed out",
            FlowStatus::NotAllowed => "not allowed",
            FlowStatus::NoSuchHost => "no such host",
            FlowStatus::Busy => "busy",
            FlowStatus::Failed => "failed",
        }
    }

    fn of(e: &std::io::Error) -> FlowStatus {
        use std::io::ErrorKind as K;
        match e.kind() {
            K::ConnectionRefused => FlowStatus::Refused,
            K::TimedOut => FlowStatus::TimedOut,
            K::HostUnreachable | K::NetworkUnreachable | K::AddrNotAvailable | K::NetworkDown => {
                FlowStatus::Unreachable
            }
            _ => FlowStatus::Failed,
        }
    }
}

impl std::fmt::Display for FlowStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Where a TCP flow goes.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum FlowDest {
    Addr(SocketAddr),
    /// A host name the server resolves (a proxy client's; a tunnel sends addresses).
    Name(String, u16),
}

impl FlowDest {
    fn encode(&self, out: &mut BytesMut) -> Result<()> {
        match self {
            FlowDest::Addr(a) => put_addr(out, *a),
            FlowDest::Name(n, port) => {
                if n.is_empty() || n.len() > 255 {
                    return Err(LinkError::InvalidArgument("a host name is 1…255 bytes".into()));
                }
                out.put_u8(ATYP_NAME);
                out.put_u8(n.len() as u8);
                out.put_slice(n.as_bytes());
                out.put_u16(*port);
            }
        }
        Ok(())
    }
}

impl std::fmt::Display for FlowDest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FlowDest::Addr(a) => write!(f, "{a}"),
            FlowDest::Name(n, p) => write!(f, "{n}:{p}"),
        }
    }
}

fn put_addr(out: &mut BytesMut, a: SocketAddr) {
    match a.ip().to_canonical() {
        IpAddr::V4(ip) => {
            out.put_u8(ATYP_V4);
            out.put_slice(&ip.octets());
        }
        IpAddr::V6(ip) => {
            out.put_u8(ATYP_V6);
            out.put_slice(&ip.octets());
        }
    }
    out.put_u16(a.port());
}

/// Counters of a session's flows (both sides count their own).
#[derive(Debug, Default)]
pub struct ExitCounters {
    pub tcp_opened: AtomicU64,
    pub tcp_failed: AtomicU64,
    /// The server's: connections it made for flows and has closed again.
    pub tcp_closed: AtomicU64,
    /// Bytes client → internet / internet → client over TCP flows.
    pub tcp_up: AtomicU64,
    pub tcp_down: AtomicU64,
    pub udp_up: AtomicU64,
    pub udp_down: AtomicU64,
    pub udp_up_bytes: AtomicU64,
    pub udp_down_bytes: AtomicU64,
    /// Datagrams not carried (policy, too large, no room, a lost fragment).
    pub udp_dropped: AtomicU64,
}

/// A snapshot of [`ExitCounters`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ExitStats {
    pub tcp_opened: u64,
    pub tcp_failed: u64,
    pub tcp_closed: u64,
    pub tcp_up: u64,
    pub tcp_down: u64,
    pub udp_up: u64,
    pub udp_down: u64,
    pub udp_up_bytes: u64,
    pub udp_down_bytes: u64,
    pub udp_dropped: u64,
}

impl ExitCounters {
    pub fn snapshot(&self) -> ExitStats {
        let l = |a: &AtomicU64| a.load(Ordering::Relaxed);
        ExitStats {
            tcp_opened: l(&self.tcp_opened),
            tcp_failed: l(&self.tcp_failed),
            tcp_closed: l(&self.tcp_closed),
            tcp_up: l(&self.tcp_up),
            tcp_down: l(&self.tcp_down),
            udp_up: l(&self.udp_up),
            udp_down: l(&self.udp_down),
            udp_up_bytes: l(&self.udp_up_bytes),
            udp_down_bytes: l(&self.udp_down_bytes),
            udp_dropped: l(&self.udp_dropped),
        }
    }
}

// MARK: TCP flows, the client's side

/// A TCP flow: the stream is open and the client may write at once (its first bytes travel with the request, the
/// server connects meanwhile); the server's answer comes first on the way back.
#[derive(Debug)]
pub struct Flow {
    pub writer: FlowWriter,
    pub reader: FlowReader,
}

#[derive(Debug)]
pub struct FlowWriter {
    send: Option<SendHalf>,
    counters: Arc<ExitCounters>,
}

#[derive(Debug)]
pub struct FlowReader {
    recv: Option<RecvHalf>,
    status: Option<FlowStatus>,
    counters: Arc<ExitCounters>,
}

pub(crate) async fn open(s: &Arc<Inner>, dest: &FlowDest) -> Result<Flow> {
    let mut head = BytesMut::with_capacity(24);
    head.put_u8(FLOW_STREAM);
    head.put_u8(KIND_TCP);
    dest.encode(&mut head)?;
    let (mut send, recv) = s.conn.open_bi().await?;
    send.write_all(&head).await?;
    let counters = s.exit_counters.clone();
    counters.tcp_opened.fetch_add(1, Ordering::Relaxed);
    Ok(Flow {
        writer: FlowWriter { send: Some(send), counters: counters.clone() },
        reader: FlowReader { recv: Some(recv), status: None, counters },
    })
}

impl FlowWriter {
    pub async fn write_all(&mut self, data: &[u8]) -> Result<()> {
        let s = self.send.as_mut().ok_or_else(|| LinkError::Closed("flow finished".into()))?;
        s.write_all(data).await?;
        self.counters.tcp_up.fetch_add(data.len() as u64, Ordering::Relaxed);
        Ok(())
    }

    /// The client's FIN: the server shuts its socket's sending side.
    pub async fn finish(&mut self) -> Result<()> {
        match self.send.take() {
            Some(mut s) => s.finish().await,
            None => Ok(()),
        }
    }

    /// Abandons the flow (the server resets its connection).
    pub fn reset(&mut self) {
        if let Some(mut s) = self.send.take() {
            s.reset();
        }
    }

    /// Resolves when the server stopped reading (its connection is gone) or the session ended.
    pub fn stopped(&self) -> impl std::future::Future<Output = ()> + Send + 'static {
        let f = self.send.as_ref().map(|s| s.stopped());
        async move {
            if let Some(f) = f {
                f.await;
            }
        }
    }
}

impl Drop for FlowWriter {
    fn drop(&mut self) {
        self.reset();
    }
}

impl FlowReader {
    /// How the server's connection attempt ended (waits for it; `Connected` before any data).
    pub async fn status(&mut self) -> Result<FlowStatus> {
        if let Some(s) = self.status {
            return Ok(s);
        }
        let r = self.recv.as_mut().ok_or_else(|| LinkError::Closed("flow closed".into()))?;
        let mut b = [0u8; 1];
        let st = match r.read(&mut b).await {
            Ok(Some(1)) => FlowStatus::from_code(b[0]),
            Ok(_) => return Err(LinkError::Closed("flow ended before its status".into())),
            Err(e) => return Err(e),
        };
        self.status = Some(st);
        if st != FlowStatus::Connected {
            self.counters.tcp_failed.fetch_add(1, Ordering::Relaxed);
            self.recv = None;
        }
        Ok(st)
    }

    /// The next bytes from the far end; `None` at its FIN. An attempt that failed reads as `Closed(<status>)`.
    pub async fn read_chunk(&mut self, max: usize) -> Result<Option<Bytes>> {
        match self.status().await? {
            FlowStatus::Connected => {}
            st => return Err(LinkError::Closed(format!("flow {st}"))),
        }
        let Some(r) = self.recv.as_mut() else { return Ok(None) };
        match r.read_chunk(max).await {
            Ok(Some(b)) => {
                self.counters.tcp_down.fetch_add(b.len() as u64, Ordering::Relaxed);
                Ok(Some(b))
            }
            Ok(None) => {
                self.recv = None;
                Ok(None)
            }
            Err(e) => {
                self.recv = None;
                Err(e)
            }
        }
    }

    /// The far end's next bytes into `buf`: everything that has arrived, up to `buf.len()` (`read_chunk` gives one
    /// packet's worth at a time; a reader that moves the bytes on in its own pieces reads this way); `None` at the
    /// far end's FIN.
    pub async fn read(&mut self, buf: &mut [u8]) -> Result<Option<usize>> {
        match self.status().await? {
            FlowStatus::Connected => {}
            st => return Err(LinkError::Closed(format!("flow {st}"))),
        }
        let Some(r) = self.recv.as_mut() else { return Ok(None) };
        match r.read(buf).await {
            Ok(Some(n)) => {
                self.counters.tcp_down.fetch_add(n as u64, Ordering::Relaxed);
                Ok(Some(n))
            }
            Ok(None) => {
                self.recv = None;
                Ok(None)
            }
            Err(e) => {
                self.recv = None;
                Err(e)
            }
        }
    }

    /// Stops reading (the server's connection is closed).
    pub fn cancel(&mut self) {
        if let Some(mut r) = self.recv.take() {
            r.cancel();
        }
    }
}

// MARK: UDP flows, the wire

/// The far end of a UDP datagram: an address, or the server's own DNS resolver.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum UdpPeer {
    Addr(SocketAddr),
    Resolver,
}

/// One UDP datagram of a flow. `flow` is the client's name for one of its sockets (its source port, say): the
/// server keeps one socket per flow, so what comes back to it from anyone the flow wrote to reaches the client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UdpDatagram {
    pub flow: u16,
    /// Client → server: where it goes. Server → client: where it came from.
    pub peer: UdpPeer,
    pub payload: Bytes,
}

fn udp_head(flow: u16, peer: UdpPeer, fragment: Option<(u8, u8)>, room: usize) -> BytesMut {
    let mut b = BytesMut::with_capacity(room);
    b.put_u8(datagram::header(FLOW_CHANNEL));
    let flag = if fragment.is_some() { FLAG_FRAGMENT } else { 0 };
    match peer {
        UdpPeer::Resolver => {
            b.put_u8(ATYP_RESOLVER | flag);
            b.put_u16(flow);
        }
        UdpPeer::Addr(a) => {
            let v6 = matches!(a.ip().to_canonical(), IpAddr::V6(_));
            b.put_u8(if v6 { ATYP_V6 } else { ATYP_V4 } | flag);
            b.put_u16(flow);
            match a.ip().to_canonical() {
                IpAddr::V4(ip) => b.put_slice(&ip.octets()),
                IpAddr::V6(ip) => b.put_slice(&ip.octets()),
            }
            b.put_u16(a.port());
        }
    }
    if let Some((id, part)) = fragment {
        b.put_u8(id);
        b.put_u8(part);
    }
    b
}

fn udp_head_len(peer: UdpPeer) -> usize {
    match peer {
        UdpPeer::Resolver => 4,
        UdpPeer::Addr(a) if a.ip().to_canonical().is_ipv4() => 10,
        UdpPeer::Addr(_) => 22,
    }
}

/// Encodes one UDP datagram for a link whose datagrams hold `max` bytes: whole, or in two pieces when it doesn't
/// fit (`None`: not even then). `frag_id` is the sender's counter for pieces.
pub fn encode_udp(d: &UdpDatagram, max: usize, frag_id: &mut u8) -> Option<(Bytes, Option<Bytes>)> {
    let head = udp_head_len(d.peer);
    if head + d.payload.len() <= max {
        let mut b = udp_head(d.flow, d.peer, None, head + d.payload.len());
        b.put_slice(&d.payload);
        return Some((b.freeze(), None));
    }
    let room = max.checked_sub(head + 2)?;
    if room == 0 || d.payload.len() > 2 * room {
        return None;
    }
    *frag_id = frag_id.wrapping_add(1);
    let cut = d.payload.len().div_ceil(2);
    let mut a = udp_head(d.flow, d.peer, Some((*frag_id, 0)), head + 2 + cut);
    a.put_slice(&d.payload[..cut]);
    let mut b = udp_head(d.flow, d.peer, Some((*frag_id, 1)), head + 2 + d.payload.len() - cut);
    b.put_slice(&d.payload[cut..]);
    Some((a.freeze(), Some(b.freeze())))
}

struct Piece {
    flow: u16,
    peer: UdpPeer,
    fragment: Option<(u8, u8)>,
    payload: Bytes,
}

fn decode_udp(d: &Bytes) -> Option<Piece> {
    let b = &d[..];
    if b.len() < 4 {
        return None;
    }
    let (atyp, fragmented) = (b[1] & 0x0f, b[1] & FLAG_FRAGMENT != 0);
    let flow = u16::from_be_bytes([b[2], b[3]]);
    let mut at = 4;
    let peer = match atyp {
        ATYP_RESOLVER => UdpPeer::Resolver,
        ATYP_V4 if b.len() >= at + 6 => {
            let ip = Ipv4Addr::new(b[4], b[5], b[6], b[7]);
            at += 6;
            UdpPeer::Addr(SocketAddr::new(ip.into(), u16::from_be_bytes([b[8], b[9]])))
        }
        ATYP_V6 if b.len() >= at + 18 => {
            let mut o = [0u8; 16];
            o.copy_from_slice(&b[4..20]);
            at += 18;
            UdpPeer::Addr(SocketAddr::new(Ipv6Addr::from(o).into(), u16::from_be_bytes([b[20], b[21]])))
        }
        _ => return None,
    };
    let fragment = if fragmented {
        if b.len() < at + 2 || b[at + 1] > 1 {
            return None;
        }
        at += 2;
        Some((b[at - 2], b[at - 1]))
    } else {
        None
    };
    Some(Piece { flow, peer, fragment, payload: d.slice(at..) })
}

/// Puts two-piece datagrams back together (a few at a time; a piece whose other half never comes is forgotten).
#[derive(Default)]
pub struct Reassembly {
    waiting: Vec<(Instant, u16, u8, u8, Bytes)>,
}

impl Reassembly {
    /// One datagram of channel 6 (whole, byte 0 its header) → the UDP datagram it completes, if any.
    pub fn push(&mut self, datagram: &Bytes) -> Option<UdpDatagram> {
        let p = decode_udp(datagram)?;
        let Some((id, part)) = p.fragment else {
            return Some(UdpDatagram { flow: p.flow, peer: p.peer, payload: p.payload });
        };
        let now = Instant::now();
        self.waiting.retain(|w| now.duration_since(w.0) < REASSEMBLY);
        if let Some(i) = self.waiting.iter().position(|w| w.1 == p.flow && w.2 == id && w.3 != part) {
            let other = self.waiting.swap_remove(i).4;
            let (first, second) = if part == 1 { (other, p.payload) } else { (p.payload, other) };
            let mut whole = BytesMut::with_capacity(first.len() + second.len());
            whole.put_slice(&first);
            whole.put_slice(&second);
            return Some(UdpDatagram { flow: p.flow, peer: p.peer, payload: whole.freeze() });
        }
        if self.waiting.len() >= 16 {
            self.waiting.remove(0);
        }
        self.waiting.push((now, p.flow, id, part, p.payload));
        None
    }
}

// MARK: the server

/// A session's exit on the server: its policy, its limits, its UDP flows.
pub(crate) struct ExitServer {
    config: Arc<ExitConfig>,
    tcp: Arc<Semaphore>,
}

impl ExitServer {
    pub(crate) fn new(config: Arc<ExitConfig>) -> Self {
        let tcp = Arc::new(Semaphore::new(config.max_tcp_flows as usize));
        ExitServer { config, tcp }
    }

    pub(crate) fn max_tcp_flows(&self) -> u32 {
        self.config.max_tcp_flows
    }
}

async fn read_dest(recv: &mut RecvHalf) -> Result<FlowDest> {
    let mut b = [0u8; 2];
    recv.read_exact(&mut b).await?;
    if b[0] != KIND_TCP {
        return Err(LinkError::protocol("unknown flow kind"));
    }
    match b[1] {
        ATYP_V4 => {
            let mut a = [0u8; 6];
            recv.read_exact(&mut a).await?;
            let ip = Ipv4Addr::new(a[0], a[1], a[2], a[3]);
            Ok(FlowDest::Addr(SocketAddr::new(ip.into(), u16::from_be_bytes([a[4], a[5]]))))
        }
        ATYP_V6 => {
            let mut a = [0u8; 18];
            recv.read_exact(&mut a).await?;
            let mut o = [0u8; 16];
            o.copy_from_slice(&a[..16]);
            Ok(FlowDest::Addr(SocketAddr::new(Ipv6Addr::from(o).into(), u16::from_be_bytes([a[16], a[17]]))))
        }
        ATYP_NAME => {
            let mut n = [0u8; 1];
            recv.read_exact(&mut n).await?;
            let mut rest = vec![0u8; n[0] as usize + 2];
            recv.read_exact(&mut rest).await?;
            let port = u16::from_be_bytes([rest[n[0] as usize], rest[n[0] as usize + 1]]);
            rest.truncate(n[0] as usize);
            let name = String::from_utf8(rest).map_err(|_| LinkError::protocol("flow name is not UTF-8"))?;
            Ok(FlowDest::Name(name, port))
        }
        _ => Err(LinkError::protocol("unknown flow address type")),
    }
}

/// Connects to the first of `addrs` that answers, each attempt starting 250 ms after the one before (a dead
/// address family must not hold a live one up).
async fn connect_any(addrs: Vec<SocketAddr>, timeout: Duration) -> std::result::Result<TcpStream, FlowStatus> {
    let mut set = tokio::task::JoinSet::new();
    let mut addrs = addrs.into_iter();
    let mut last = FlowStatus::Unreachable;
    let deadline = tokio::time::sleep(timeout);
    tokio::pin!(deadline);
    let mut more = true;
    loop {
        if more {
            match addrs.next() {
                Some(a) => {
                    set.spawn(TcpStream::connect(a));
                }
                None => more = false,
            }
        }
        if set.is_empty() {
            return Err(last);
        }
        tokio::select! {
            r = set.join_next() => match r {
                Some(Ok(Ok(s))) => return Ok(s),
                Some(Ok(Err(e))) => last = FlowStatus::of(&e),
                _ => {}
            },
            _ = tokio::time::sleep(Duration::from_millis(250)), if more => {}
            _ = &mut deadline => return Err(FlowStatus::TimedOut),
        }
    }
}

async fn dial(config: &ExitConfig, dest: &FlowDest) -> std::result::Result<TcpStream, FlowStatus> {
    let addrs: Vec<SocketAddr> = match dest {
        FlowDest::Addr(a) => vec![*a],
        FlowDest::Name(n, port) => {
            // (a name that is an address is an address)
            match tokio::time::timeout(config.connect_timeout, tokio::net::lookup_host((n.as_str(), *port))).await {
                Ok(Ok(a)) => a.collect(),
                Ok(Err(_)) => return Err(FlowStatus::NoSuchHost),
                Err(_) => return Err(FlowStatus::TimedOut),
            }
        }
    };
    if addrs.is_empty() {
        return Err(FlowStatus::NoSuchHost);
    }
    let allowed: Vec<SocketAddr> = addrs.into_iter().filter(|a| config.allows(a.ip())).collect();
    if allowed.is_empty() {
        return Err(FlowStatus::NotAllowed);
    }
    connect_any(allowed, config.connect_timeout).await
}

/// One flow stream on the server, after its first byte: the destination, the connection, its status, then bytes
/// both ways until both directions ended.
pub(crate) async fn serve_tcp(s: Arc<Inner>, exit: Arc<ExitServer>, mut send: SendHalf, mut recv: RecvHalf) {
    let counters = s.exit_counters.clone();
    counters.tcp_opened.fetch_add(1, Ordering::Relaxed);
    let refuse = |mut send: SendHalf, mut recv: RecvHalf, st: FlowStatus| async move {
        recv.stop();
        if send.write_all(&[st.code()]).await.is_ok() {
            let _ = send.finish().await;
        }
    };
    let Ok(_permit) = exit.tcp.clone().try_acquire_owned() else {
        counters.tcp_failed.fetch_add(1, Ordering::Relaxed);
        return refuse(send, recv, FlowStatus::Busy).await;
    };
    let dest = match tokio::time::timeout(Duration::from_secs(5), read_dest(&mut recv)).await {
        Ok(Ok(d)) => d,
        _ => {
            send.reset();
            recv.stop();
            return;
        }
    };
    let tcp = tokio::select! {
        r = dial(&exit.config, &dest) => r,
        // the client gave up meanwhile
        _ = send.stopped() => return,
    };
    let tcp = match tcp {
        Ok(t) => t,
        Err(st) => {
            debug!("link exit: {dest} {st}");
            counters.tcp_failed.fetch_add(1, Ordering::Relaxed);
            return refuse(send, recv, st).await;
        }
    };
    let _ = tcp.set_nodelay(true);
    // counted when the connection is closed again, however the flow ends
    struct Closed(Arc<ExitCounters>);
    impl Drop for Closed {
        fn drop(&mut self) {
            self.0.tcp_closed.fetch_add(1, Ordering::Relaxed);
        }
    }
    let _closed = Closed(counters.clone());
    if send.write_all(&[FlowStatus::Connected.code()]).await.is_err() {
        return;
    }
    let (mut tcp_r, mut tcp_w) = tcp.into_split();
    // taken before `down` holds the stream: the client stopped reading, or the session ended
    let gone = send.stopped();
    // when bytes last moved, either way (ms since `began`)
    let began = tokio::time::Instant::now();
    let moved = AtomicU64::new(0);
    let touch = || moved.store(began.elapsed().as_millis() as u64, Ordering::Relaxed);
    // client → internet
    let up = async {
        loop {
            match recv.read_chunk(64 * 1024).await {
                Ok(Some(b)) => {
                    if tcp_w.write_all(&b).await.is_err() {
                        recv.stop();
                        return false;
                    }
                    counters.tcp_up.fetch_add(b.len() as u64, Ordering::Relaxed);
                    touch();
                }
                Ok(None) => {
                    let _ = tcp_w.shutdown().await;
                    return true;
                }
                Err(_) => return false,
            }
        }
    };
    // internet → client
    let down = async {
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            match tcp_r.read(&mut buf).await {
                Ok(0) => {
                    let _ = send.finish().await;
                    return true;
                }
                Ok(n) => {
                    if send.write_all(&buf[..n]).await.is_err() {
                        return false;
                    }
                    counters.tcp_down.fetch_add(n as u64, Ordering::Relaxed);
                    touch();
                }
                Err(_) => {
                    send.reset();
                    return false;
                }
            }
        }
    };
    // nothing moved for `tcp_half_idle`
    let half_idle = exit.config.tcp_half_idle;
    let quiet = async {
        loop {
            let due = began + Duration::from_millis(moved.load(Ordering::Relaxed)) + half_idle;
            if tokio::time::Instant::now() >= due {
                return;
            }
            tokio::time::sleep_until(due).await;
        }
    };
    // an error on either side ends both (dropping the halves resets what is still open); a clean end of one
    // direction leaves the other running — while its side is there and bytes still come: a far server that never
    // closes a connection the client is done with would hold it (and its task) for good, past the session's end
    let cut = {
        tokio::pin!(up, down);
        tokio::select! {
            ok = &mut up => {
                if ok {
                    touch();
                    tokio::select! {
                        _ = &mut down => false,
                        // only reading the socket now: the stream's end would go unseen until the next byte
                        _ = gone => true,
                        _ = quiet => true,
                    }
                } else {
                    false
                }
            }
            ok = &mut down => {
                if ok {
                    touch();
                    // (the session's end is an error of `up`'s read)
                    tokio::select! {
                        _ = &mut up => false,
                        _ = quiet => true,
                    }
                } else {
                    false
                }
            }
        }
    };
    if cut {
        // not the far side's end: the client reads an error, not a clean close
        send.reset();
        recv.stop();
    }
}

/// The resolvers this computer itself uses for the internet, best first. macOS: what `scutil --dns` lists for the
/// default route (`/etc/resolv.conf` there is only the first resolver of the list, which may be a VPN's, answering
/// for its own names alone); elsewhere `/etc/resolv.conf`.
fn system_resolvers() -> Vec<SocketAddr> {
    let mut out: Vec<SocketAddr> = Vec::new();
    let mut add = |ip: Option<IpAddr>| {
        // (a scoped link-local resolver, `fe80::1%en0`, does not parse: no scope to send it with here)
        if let Some(ip) = ip {
            let a = SocketAddr::new(ip, 53);
            if !out.contains(&a) {
                out.push(a);
            }
        }
    };
    #[cfg(target_os = "macos")]
    if let Ok(o) = std::process::Command::new("/usr/sbin/scutil").arg("--dns").output() {
        for ip in scutil_resolvers(&String::from_utf8_lossy(&o.stdout)) {
            add(Some(ip));
        }
    }
    #[cfg(unix)]
    if let Ok(text) = std::fs::read_to_string("/etc/resolv.conf") {
        for line in text.lines() {
            let mut w = line.split_whitespace();
            if w.next() == Some("nameserver") {
                add(w.next().and_then(|a| a.parse().ok()));
            }
        }
    }
    out
}

/// The name servers of `scutil --dns`'s resolvers for every name (no `domain`, not `Supplemental`: those answer for
/// some names only), in its order.
#[cfg(any(target_os = "macos", test))]
fn scutil_resolvers(text: &str) -> Vec<IpAddr> {
    let mut out = Vec::new();
    let mut block: Vec<IpAddr> = Vec::new();
    let mut general = true;
    let mut flush = |block: &mut Vec<IpAddr>, general: bool| {
        if general {
            for ip in block.iter() {
                if !out.contains(ip) {
                    out.push(*ip);
                }
            }
        }
        block.clear();
    };
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with("resolver #") || line.starts_with("DNS configuration") {
            flush(&mut block, general);
            general = true;
        } else if line.starts_with("domain") || (line.starts_with("flags") && line.contains("Supplemental")) {
            general = false;
        } else if line.starts_with("nameserver[")
            && let Some(ip) = line.split_once(": ").and_then(|(_, a)| a.trim().parse().ok())
        {
            block.push(ip);
        }
    }
    flush(&mut block, general);
    out
}

/// Where resolver datagrams go: the configured servers, else the system's, else a public one; the next one after a
/// few questions in a row without any answer.
struct Resolvers {
    configured: Vec<SocketAddr>,
    list: Vec<SocketAddr>,
    read: Option<Instant>,
    at: usize,
    unanswered: Arc<AtomicU64>,
}

impl Resolvers {
    fn new(configured: Vec<SocketAddr>) -> Self {
        Resolvers { configured, list: Vec::new(), read: None, at: 0, unanswered: Arc::new(AtomicU64::new(0)) }
    }

    async fn next(&mut self) -> SocketAddr {
        if self.read.is_none_or(|t| t.elapsed() > Duration::from_secs(60)) {
            let mut list = self.configured.clone();
            if list.is_empty() {
                list = tokio::task::spawn_blocking(system_resolvers).await.unwrap_or_default();
                list.push(SocketAddr::from(([1, 1, 1, 1], 53)));
            }
            if list != self.list {
                self.list = list;
                self.at = 0;
            }
            self.read = Some(Instant::now());
        }
        if self.unanswered.fetch_add(1, Ordering::Relaxed) >= 4 {
            self.unanswered.store(0, Ordering::Relaxed);
            self.at = (self.at + 1) % self.list.len();
            debug!("link exit: the resolver does not answer, on to the next");
        }
        self.list[self.at]
    }
}

struct UdpFlow {
    socket: Arc<UdpSocket>,
    /// The addresses the flow wrote to: only they are heard back (what any home router does).
    wrote_to: Mutex<HashSet<IpAddr>>,
    last_used: AtomicU64,
    reader: tokio::task::AbortHandle,
}

impl Drop for UdpFlow {
    fn drop(&mut self) {
        self.reader.abort();
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Family {
    V4,
    V6,
    Resolver,
}

/// The server's UDP flows of one session: channel 6 in, one socket per flow and address family, what the sockets
/// hear back out. Runs until the session ends.
pub(crate) async fn serve_udp(s: Arc<Inner>, exit: Arc<ExitServer>) {
    let config = exit.config.clone();
    let started = Instant::now();
    let now_ms = move || started.elapsed().as_millis() as u64;
    let mut flows: HashMap<(u16, Family), Arc<UdpFlow>> = HashMap::new();
    let mut reassembly = Reassembly::default();
    let mut resolvers = Resolvers::new(config.dns.clone());
    let mut sweep = tokio::time::interval(Duration::from_secs(10));
    let counters = s.exit_counters.clone();
    loop {
        let d = tokio::select! {
            d = s.mux_recv(FLOW_CHANNEL) => match d {
                Some(d) => d,
                None => break,
            },
            _ = sweep.tick() => {
                let idle = config.udp_idle.as_millis() as u64;
                let now = now_ms();
                flows.retain(|_, f| now.saturating_sub(f.last_used.load(Ordering::Relaxed)) < idle);
                continue;
            }
        };
        let Some(dg) = reassembly.push(&d) else { continue };
        let (family, to) = match dg.peer {
            UdpPeer::Resolver => (Family::Resolver, resolvers.next().await),
            UdpPeer::Addr(a) => {
                if !config.allows(a.ip()) || a.port() == 0 {
                    counters.udp_dropped.fetch_add(1, Ordering::Relaxed);
                    continue;
                }
                (if a.is_ipv4() { Family::V4 } else { Family::V6 }, a)
            }
        };
        let key = (dg.flow, family);
        let flow = match flows.get(&key) {
            Some(f) => f.clone(),
            None => {
                if flows.len() >= config.max_udp_flows {
                    // the idlest gives way
                    if let Some(k) =
                        flows.iter().min_by_key(|(_, f)| f.last_used.load(Ordering::Relaxed)).map(|(k, _)| *k)
                    {
                        flows.remove(&k);
                    }
                }
                let bind: SocketAddr = if to.is_ipv4() { ([0, 0, 0, 0], 0).into() } else { ([0u16; 8], 0).into() };
                let Ok(socket) = UdpSocket::bind(bind).await else {
                    counters.udp_dropped.fetch_add(1, Ordering::Relaxed);
                    continue;
                };
                let socket = Arc::new(socket);
                let f = Arc::new_cyclic(|weak: &std::sync::Weak<UdpFlow>| {
                    let reader = tokio::spawn(udp_reader(
                        s.clone(),
                        weak.clone(),
                        socket.clone(),
                        dg.flow,
                        (family == Family::Resolver).then(|| resolvers.unanswered.clone()),
                        started,
                    ));
                    UdpFlow {
                        socket,
                        wrote_to: Mutex::new(HashSet::new()),
                        last_used: AtomicU64::new(now_ms()),
                        reader: reader.abort_handle(),
                    }
                });
                flows.insert(key, f.clone());
                f
            }
        };
        flow.last_used.store(now_ms(), Ordering::Relaxed);
        {
            let mut w = flow.wrote_to.lock().unwrap();
            if w.len() < 256 {
                w.insert(to.ip());
            }
        }
        match flow.socket.send_to(&dg.payload, to).await {
            Ok(_) => {
                counters.udp_up.fetch_add(1, Ordering::Relaxed);
                counters.udp_up_bytes.fetch_add(dg.payload.len() as u64, Ordering::Relaxed);
            }
            Err(_) => {
                counters.udp_dropped.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
}

async fn udp_reader(
    s: Arc<Inner>,
    flow: std::sync::Weak<UdpFlow>,
    socket: Arc<UdpSocket>,
    id: u16,
    // a resolver flow: the count of questions since its resolver last answered
    resolver: Option<Arc<AtomicU64>>,
    started: Instant,
) {
    let mut buf = vec![0u8; 65536];
    let mut frag_id = 0u8;
    let counters = s.exit_counters.clone();
    loop {
        let Ok((n, from)) = socket.recv_from(&mut buf).await else { break };
        let Some(f) = flow.upgrade() else { break };
        if !f.wrote_to.lock().unwrap().contains(&from.ip()) {
            continue;
        }
        f.last_used.store(started.elapsed().as_millis() as u64, Ordering::Relaxed);
        drop(f);
        let peer = match &resolver {
            Some(unanswered) => {
                unanswered.store(0, Ordering::Relaxed);
                UdpPeer::Resolver
            }
            None => UdpPeer::Addr(from),
        };
        let dg = UdpDatagram { flow: id, peer, payload: Bytes::copy_from_slice(&buf[..n]) };
        if s.send_udp_flow(&dg, &mut frag_id).is_ok() {
            counters.udp_down.fetch_add(1, Ordering::Relaxed);
            counters.udp_down_bytes.fetch_add(n as u64, Ordering::Relaxed);
        } else {
            counters.udp_dropped.fetch_add(1, Ordering::Relaxed);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_session_may_reach() {
        let internet = ExitConfig::default();
        let home = ExitConfig { lan: true, ..ExitConfig::default() };
        let all = ExitConfig { lan: true, local: true, ..ExitConfig::default() };
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        for a in ["1.1.1.1", "2606:4700::1111", "172.32.0.1", "100.128.0.1"] {
            assert!(internet.allows(ip(a)), "{a}");
        }
        for a in ["192.168.1.10", "10.0.0.1", "172.16.5.5", "169.254.1.1", "100.64.0.1", "fd00::1", "fe80::1"] {
            assert!(!internet.allows(ip(a)), "{a}");
            assert!(home.allows(ip(a)), "{a}");
        }
        for a in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            assert!(!home.allows(ip(a)), "{a}");
            assert!(all.allows(ip(a)), "{a}");
        }
        for a in ["0.0.0.0", "::", "224.0.0.1", "255.255.255.255", "ff02::1", "240.0.0.1", "0.1.2.3"] {
            assert!(!all.allows(ip(a)), "{a}");
        }
        // a mapped address is the address it maps
        assert!(!internet.allows(ip("::ffff:192.168.1.1")));
        assert!(internet.allows(ip("::ffff:8.8.8.8")));
    }

    #[test]
    fn udp_datagrams_whole_and_in_two_pieces() {
        let mut id = 0u8;
        let mut re = Reassembly::default();
        for peer in [
            UdpPeer::Addr("8.8.4.4:443".parse().unwrap()),
            UdpPeer::Addr("[2001:4860:4860::8844]:443".parse().unwrap()),
            UdpPeer::Resolver,
        ] {
            let d = UdpDatagram { flow: 0xbeef, peer, payload: Bytes::from(vec![7u8; 1000]) };
            let (one, none) = encode_udp(&d, 1200, &mut id).unwrap();
            assert!(none.is_none());
            assert_eq!(datagram::parse_header(&one), Some(FLOW_CHANNEL));
            assert_eq!(re.push(&one).unwrap(), d);

            // too large for one: two pieces, in either order
            let big: Vec<u8> = (0..1400u32).map(|i| i as u8).collect();
            let d = UdpDatagram { flow: 3, peer, payload: big.into() };
            let (a, b) = encode_udp(&d, 1200, &mut id).unwrap();
            let b = b.unwrap();
            assert!(a.len() <= 1200 && b.len() <= 1200);
            assert!(re.push(&a).is_none());
            assert_eq!(re.push(&b).unwrap(), d);
            let (a, b) = encode_udp(&d, 1200, &mut id).unwrap();
            assert!(re.push(&b.unwrap()).is_none());
            assert_eq!(re.push(&a).unwrap(), d);
        }
        // more than two pieces' worth: not carried
        let d = UdpDatagram { flow: 1, peer: UdpPeer::Resolver, payload: Bytes::from(vec![0u8; 3000]) };
        assert!(encode_udp(&d, 1200, &mut id).is_none());
        // a lone piece completes nothing, nor does the same piece twice
        let d = UdpDatagram { flow: 9, peer: UdpPeer::Resolver, payload: Bytes::from(vec![1u8; 2000]) };
        let (a, _) = encode_udp(&d, 1200, &mut id).unwrap();
        assert!(re.push(&a).is_none());
        assert!(re.push(&a).is_none());
        // junk
        assert!(re.push(&Bytes::from_static(&[0x61, 9, 0, 1])).is_none());
        assert!(re.push(&Bytes::from_static(&[0x61, ATYP_V4, 0, 1, 1, 2])).is_none());
    }

    #[test]
    fn the_resolvers_for_every_name() {
        let text = "DNS configuration\n\nresolver #1\n  search domain[0] : tail.example.net\n  nameserver[0] : 100.100.100.100\n  nameserver[1] : fd7a:115c:a1e0::53\n  if_index : 29 (utun4)\n  flags    : Supplemental, Request A records, Request AAAA records\n\nresolver #2\n  nameserver[0] : 192.168.1.1\n  nameserver[1] : 203.0.113.155\n  if_index : 14 (en0)\n  flags    : Request A records\n\nresolver #3\n  domain   : home.\n  nameserver[0] : 100.100.100.100\n  flags    : Supplemental, Request A records\n\nresolver #4\n  domain   : local\n  options  : mdns\n\nDNS configuration (for scoped queries)\n\nresolver #1\n  nameserver[0] : 192.168.1.1\n  nameserver[1] : 2001:db8::53\n  if_index : 14 (en0)\n  flags    : Scoped, Request A records\n";
        let ips: Vec<String> = scutil_resolvers(text).iter().map(|i| i.to_string()).collect();
        assert_eq!(ips, ["192.168.1.1", "203.0.113.155", "2001:db8::53"]);
    }

    #[test]
    fn statuses_cross_the_wire() {
        for st in [
            FlowStatus::Connected,
            FlowStatus::Refused,
            FlowStatus::Unreachable,
            FlowStatus::TimedOut,
            FlowStatus::NotAllowed,
            FlowStatus::NoSuchHost,
            FlowStatus::Busy,
            FlowStatus::Failed,
        ] {
            assert_eq!(FlowStatus::from_code(st.code()), st);
        }
        assert_eq!(FlowStatus::from_code(200), FlowStatus::Failed);
    }
}
