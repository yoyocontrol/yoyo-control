//! The tunnel's one task: the device's packets in, its TCP ended by smoltcp sockets, every connection's bytes moved
//! between its socket and its flow's task; UDP unwrapped and wrapped without a socket.
//!
//! One task owns the interface and the sockets. A connection has a task of its own for the flow (the stream's
//! reads and writes wait on the link, the sockets never do), joined to the engine by two short channels: what
//! the device uploaded goes up when the channel has room (otherwise it stays in the socket, whose window closes),
//! what the exit sent comes down a piece at a time and waits there while the socket is full (the stream's window
//! closes). The flow's task wakes the engine when either changed.

use std::{
    collections::{HashMap, HashSet, VecDeque},
    net::{IpAddr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use bytes::{Buf, Bytes, BytesMut};
use smoltcp::{
    iface::{Config, Interface, SocketHandle, SocketSet},
    phy::{Checksum, ChecksumCapabilities, Device, DeviceCapabilities, Medium, RxToken, TxToken},
    socket::tcp,
    time::Instant as SmolInstant,
    wire::{HardwareAddress, IpAddress, IpCidr, IpListenEndpoint, Ipv4Address, Ipv6Address},
};
use tokio::sync::{Notify, mpsc, oneshot};
use uu_link::{Flow, FlowDest, Session, UdpDatagram, UdpPeer};

use crate::{
    TunnelConfig,
    packet::{Kind, classify, udp_packet},
};

/// Packets from the device waiting for the engine.
pub(crate) const IN_QUEUE: usize = 1024;
/// Packets for the device waiting to be taken: past it the sockets hold what they have.
const OUT_HIGH: usize = 1024;
/// One piece of an upload on its way to the flow's task (no more than the connection's receive buffer), and how
/// many may wait there.
const UP_PIECE: usize = 32 * 1024;
const UP_PIECES: usize = 4;
/// One read of a flow's download (no more than half the connection's send buffer), and how many pieces may wait
/// for the socket.
const DOWN_PIECE: usize = 32 * 1024;
const DOWN_PIECES: usize = 2;
/// A connection idle this long gives its place to a new one when the tunnel is full.
const EVICT_IDLE: Duration = Duration::from_secs(30);
/// A connection whose handshake with the device is not done after this long is dropped.
const HANDSHAKE: Duration = Duration::from_secs(10);
/// A connection whose device stays silent this long while bytes wait for it is dropped (the socket's timeout).
const SILENT: Duration = Duration::from_secs(120);
const HOUSEKEEPING: Duration = Duration::from_millis(if cfg!(test) { 200 } else { 5000 });
/// A download the device has taken nothing of for this long is stalled (`TunnelConfig::max_stalled`).
const STALLED: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 10 });

#[derive(Default)]
pub(crate) struct Counters {
    pub packets_in: AtomicU64,
    pub bytes_in: AtomicU64,
    pub packets_out: AtomicU64,
    pub bytes_out: AtomicU64,
    pub tcp_flows: AtomicU64,
    pub tcp_open: AtomicU64,
    pub tcp_refused: AtomicU64,
    pub tcp_shed: AtomicU64,
    pub udp_flows: AtomicU64,
    pub not_carried: AtomicU64,
}

/// What the tunnel's handle, the engine and the flows' tasks share.
#[derive(Default)]
pub(crate) struct Shared {
    out: Mutex<VecDeque<Bytes>>,
    /// The handle's reader waits here.
    readable: Notify,
    /// The engine waits here while `out` is full.
    writable: Notify,
    /// The flows' tasks wake the engine here.
    wake: Notify,
    pub stop: Notify,
    pub stopped: AtomicBool,
    pub counters: Counters,
}

impl Shared {
    fn push(&self, p: Bytes) {
        self.counters.packets_out.fetch_add(1, Ordering::Relaxed);
        self.counters.bytes_out.fetch_add(p.len() as u64, Ordering::Relaxed);
        self.out.lock().unwrap().push_back(p);
        self.readable.notify_one();
    }

    fn out_len(&self) -> usize {
        self.out.lock().unwrap().len()
    }

    pub async fn recv(&self, max: usize) -> Option<Vec<Bytes>> {
        loop {
            {
                let mut q = self.out.lock().unwrap();
                if !q.is_empty() {
                    let was_full = q.len() >= OUT_HIGH;
                    let n = q.len().min(max);
                    let v: Vec<Bytes> = q.drain(..n).collect();
                    if was_full && q.len() < OUT_HIGH {
                        self.writable.notify_one();
                    }
                    return Some(v);
                }
            }
            if self.stopped.load(Ordering::Relaxed) {
                return None;
            }
            self.readable.notified().await;
        }
    }
}

// MARK: the device smoltcp sees

struct Dev {
    rx: VecDeque<Bytes>,
    shared: Arc<Shared>,
    mtu: usize,
}

struct Rx(Bytes);
struct Tx<'a>(&'a Shared);

impl RxToken for Rx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}

impl TxToken for Tx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut b = BytesMut::zeroed(len);
        let r = f(&mut b);
        self.0.push(b.freeze());
        r
    }
}

impl Device for Dev {
    type RxToken<'a> = Rx;
    type TxToken<'a> = Tx<'a>;

    fn receive(&mut self, _: SmolInstant) -> Option<(Rx, Tx<'_>)> {
        // (answers to what came in — an ACK, a reset — are small and go out even past the mark)
        let p = self.rx.pop_front()?;
        Some((Rx(p), Tx(&self.shared)))
    }

    fn transmit(&mut self, _: SmolInstant) -> Option<Tx<'_>> {
        (self.shared.out_len() < OUT_HIGH).then_some(Tx(&self.shared))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut c = DeviceCapabilities::default();
        c.medium = Medium::Ip;
        c.max_transmission_unit = self.mtu;
        // the device's own stack made these packets a moment ago, in this machine's memory: nothing to verify
        let mut sums = ChecksumCapabilities::default();
        sums.ipv4 = Checksum::Tx;
        sums.tcp = Checksum::Tx;
        sums.udp = Checksum::Tx;
        sums.icmpv4 = Checksum::Tx;
        sums.icmpv6 = Checksum::Tx;
        c.checksum = sums;
        c
    }
}

// MARK: TCP

enum Up {
    Data(Bytes),
    /// The device closed its side.
    Fin,
}

enum Down {
    Data(Bytes),
    /// The far end closed its side.
    Fin,
    /// The flow failed: could not be opened, was refused, broke.
    Reset,
}

struct TcpFlow {
    handle: SocketHandle,
    tuple: (SocketAddr, SocketAddr),
    up: mpsc::Sender<Up>,
    down: mpsc::Receiver<Down>,
    /// A word on it stops the flow's task at once (a reset); dropped without a word, the task finishes its work.
    abort: Option<oneshot::Sender<()>>,
    /// A piece of the download the socket had no room for yet, and since when it has had none.
    pending: Option<Bytes>,
    held: Option<Instant>,
    born: Instant,
    last: Instant,
    established: bool,
    /// The device closed its side (seen in the socket's state) / that was passed on to the flow.
    device_fin: bool,
    up_fin: bool,
    /// The flow's download is over (its FIN or a failure) / it was a failure.
    down_done: bool,
    reset: bool,
}

/// One connection's flow: opens it, then moves both directions until both are over, or `abort` says stop.
async fn carry(
    session: Session,
    dest: SocketAddr,
    mut up: mpsc::Receiver<Up>,
    down: mpsc::Sender<Down>,
    abort: oneshot::Receiver<()>,
    shared: Arc<Shared>,
    down_piece: usize,
) {
    let work = async {
        let Flow { mut writer, mut reader } = match session.open_flow(&FlowDest::Addr(dest)).await {
            Ok(f) => f,
            Err(_) => {
                let _ = down.send(Down::Reset).await;
                shared.wake.notify_one();
                return;
            }
        };
        let to_exit = async {
            let mut finished = false;
            while let Some(m) = up.recv().await {
                match m {
                    Up::Data(b) => {
                        if writer.write_all(&b).await.is_err() {
                            break;
                        }
                        // there is room for the next piece
                        shared.wake.notify_one();
                    }
                    Up::Fin => {
                        finished = writer.finish().await.is_ok();
                        break;
                    }
                }
            }
            if !finished {
                writer.reset();
            }
            // (what the device still uploads is taken and dropped by the engine: the channel is closed)
            up.close();
        };
        let to_device = async {
            let mut buf = vec![0u8; down_piece];
            loop {
                let r = tokio::select! {
                    r = reader.read(&mut buf) => r,
                    _ = down.closed() => break,
                };
                let m = match r {
                    Ok(Some(n)) => Down::Data(Bytes::copy_from_slice(&buf[..n])),
                    Ok(None) => Down::Fin,
                    Err(_) => Down::Reset,
                };
                let last = !matches!(m, Down::Data(_));
                if down.send(m).await.is_err() {
                    break;
                }
                shared.wake.notify_one();
                if last {
                    break;
                }
            }
            reader.cancel();
        };
        tokio::join!(to_exit, to_device);
    };
    tokio::pin!(work);
    tokio::select! {
        biased;
        said = abort => {
            // dropped without a word: the connection ended in order, what is on its way still goes
            if said.is_err() {
                work.await;
            }
        }
        _ = &mut work => {}
    }
}

// MARK: UDP

struct UdpSlot {
    src: SocketAddr,
    /// The resolver address this socket asked (its answers come back from it).
    dns: Option<IpAddr>,
    last: Instant,
}

#[derive(Default)]
struct UdpFlows {
    by_src: HashMap<SocketAddr, u16>,
    slots: HashMap<u16, UdpSlot>,
    next: u16,
}

impl UdpFlows {
    /// The flow of the device's socket `src` (new: the idlest gives way past `max`); whether it is new.
    fn flow(&mut self, src: SocketAddr, max: usize, now: Instant) -> (u16, bool) {
        if let Some(f) = self.by_src.get(&src) {
            return (*f, false);
        }
        if self.slots.len() >= max.clamp(1, u16::MAX as usize)
            && let Some((&idlest, _)) = self.slots.iter().min_by_key(|(_, s)| s.last)
        {
            self.remove(idlest);
        }
        while self.slots.contains_key(&self.next) {
            self.next = self.next.wrapping_add(1);
        }
        let f = self.next;
        self.next = self.next.wrapping_add(1);
        self.slots.insert(f, UdpSlot { src, dns: None, last: now });
        self.by_src.insert(src, f);
        (f, true)
    }

    fn remove(&mut self, flow: u16) {
        if let Some(s) = self.slots.remove(&flow) {
            self.by_src.remove(&s.src);
        }
    }

    fn sweep(&mut self, idle: Duration, now: Instant) {
        let gone: Vec<u16> =
            self.slots.iter().filter(|(_, s)| now.duration_since(s.last) >= idle).map(|(f, _)| *f).collect();
        for f in gone {
            self.remove(f);
        }
    }
}

// MARK: the engine

struct Engine {
    session: Session,
    cfg: TunnelConfig,
    shared: Arc<Shared>,
    iface: Interface,
    sockets: SocketSet<'static>,
    dev: Dev,
    t0: Instant,
    flows: HashMap<u32, TcpFlow>,
    by_tuple: HashMap<(SocketAddr, SocketAddr), u32>,
    next_id: u32,
    udp: UdpFlows,
    dns: HashSet<IpAddr>,
}

pub(crate) fn spawn(session: Session, cfg: TunnelConfig, shared: Arc<Shared>, inbound: mpsc::Receiver<Bytes>) {
    let mut dev = Dev { rx: VecDeque::new(), shared: shared.clone(), mtu: cfg.mtu };
    let mut config = Config::new(HardwareAddress::Ip);
    config.random_seed = {
        use std::hash::{BuildHasher, Hasher};
        std::collections::hash_map::RandomState::new().build_hasher().finish()
    };
    let mut iface = Interface::new(config, &mut dev, SmolInstant::from_micros(0));
    // Every address is this interface's: a socket listens on whatever address the device's connection goes to.
    // Its own addresses are never on a packet; the routes only say "everything leaves through here".
    let (v4, v6) = (Ipv4Address::new(192, 0, 0, 1), Ipv6Address::new(0xfd75, 0x756c, 0x696e, 0x6b00, 0, 0, 0, 1));
    iface.set_any_ip(true);
    iface.update_ip_addrs(|a| {
        let _ = a.push(IpCidr::new(IpAddress::Ipv4(v4), 32));
        let _ = a.push(IpCidr::new(IpAddress::Ipv6(v6), 128));
    });
    let _ = iface.routes_mut().add_default_ipv4_route(v4);
    let _ = iface.routes_mut().add_default_ipv6_route(v6);

    // the session's UDP datagrams, as they come (the engine takes them in its own turn)
    let (udp_tx, udp_rx) = mpsc::channel::<UdpDatagram>(256);
    let s = session.clone();
    tokio::spawn(async move {
        loop {
            let d = tokio::select! {
                d = s.recv_udp_flow() => d,
                _ = udp_tx.closed() => break,
            };
            match d {
                Some(d) => {
                    // (no room: dropped, as a full socket buffer drops)
                    let _ = udp_tx.try_send(d);
                }
                None => break,
            }
        }
    });

    let dns = cfg.dns.iter().copied().collect();
    let engine = Engine {
        session,
        cfg,
        shared,
        iface,
        sockets: SocketSet::new(Vec::new()),
        dev,
        t0: Instant::now(),
        flows: HashMap::new(),
        by_tuple: HashMap::new(),
        next_id: 0,
        udp: UdpFlows::default(),
        dns,
    };
    tokio::spawn(engine.run(inbound, udp_rx));
}

impl Engine {
    fn now(&self) -> SmolInstant {
        SmolInstant::from_micros(self.t0.elapsed().as_micros() as i64)
    }

    fn poll(&mut self) {
        let now = self.now();
        self.iface.poll(now, &mut self.dev, &mut self.sockets);
    }

    async fn run(mut self, mut inbound: mpsc::Receiver<Bytes>, mut udp_rx: mpsc::Receiver<UdpDatagram>) {
        let mut batch = Vec::with_capacity(128);
        let mut tick = tokio::time::interval(HOUSEKEEPING);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            // what the sockets want next (a retransmission, a window probe); nothing while the device's queue is
            // full: they wait for room there
            let now = self.now();
            let timer = match self.iface.poll_delay(now, &self.sockets) {
                Some(d) if self.shared.out_len() < OUT_HIGH => {
                    Duration::from_micros(d.total_micros()).max(Duration::from_millis(1))
                }
                _ => HOUSEKEEPING,
            };
            tokio::select! {
                biased;
                _ = self.shared.stop.notified() => break,
                n = inbound.recv_many(&mut batch, 128) => {
                    if n == 0 {
                        break;
                    }
                    for p in batch.drain(..) {
                        self.ingress(p);
                    }
                }
                d = udp_rx.recv() => match d {
                    Some(d) => {
                        self.udp_down(d);
                        while let Ok(d) = udp_rx.try_recv() {
                            self.udp_down(d);
                        }
                    }
                    // the session ended
                    None => break,
                },
                _ = self.shared.wake.notified() => {}
                _ = self.shared.writable.notified() => {}
                _ = tick.tick() => self.housekeeping(),
                _ = tokio::time::sleep(timer) => {}
            }
            self.turn();
        }
        // the end: every connection is reset on the flow's side; the device hears nothing more
        for (_, mut f) in self.flows.drain() {
            if let Some(a) = f.abort.take() {
                let _ = a.send(());
            }
        }
        self.shared.counters.tcp_open.store(0, Ordering::Relaxed);
        self.shared.stopped.store(true, Ordering::Relaxed);
        self.shared.readable.notify_one();
    }

    /// The sockets' turn: packets in and out, then every connection's bytes, until nothing moves.
    fn turn(&mut self) {
        for _ in 0..8 {
            self.poll();
            if !self.service() {
                return;
            }
        }
        // still moving: back through the loop, so packets and the stop are looked at
        self.poll();
        self.shared.wake.notify_one();
    }

    // MARK: packets in

    fn ingress(&mut self, p: Bytes) {
        let c = &self.shared.counters;
        c.packets_in.fetch_add(1, Ordering::Relaxed);
        c.bytes_in.fetch_add(p.len() as u64, Ordering::Relaxed);
        match classify(&p) {
            Kind::Tcp { src, dst, syn } => {
                if syn && !self.by_tuple.contains_key(&(src, dst)) {
                    self.accept(src, dst, p);
                } else {
                    // (of no connection here: smoltcp answers with a reset)
                    self.dev.rx.push_back(p);
                }
            }
            Kind::Udp { src, dst, payload } => self.udp_up(src, dst, p.slice(payload)),
            Kind::Other => {
                c.not_carried.fetch_add(1, Ordering::Relaxed);
            }
        }
    }

    /// A new connection's SYN: a socket listening on exactly where it goes, the SYN given to it, and its flow.
    fn accept(&mut self, src: SocketAddr, dst: SocketAddr, syn: Bytes) {
        // one listening socket at a time: what came before the SYN is done first, the SYN right after
        self.poll();
        let refuse = dst.port() == 0 || (self.flows.len() >= self.cfg.max_tcp_flows && !self.evict());
        if refuse {
            // no socket: smoltcp answers the SYN with a reset
            self.shared.counters.tcp_refused.fetch_add(1, Ordering::Relaxed);
            self.dev.rx.push_back(syn);
            return;
        }
        let mut s = tcp::Socket::new(
            tcp::SocketBuffer::new(vec![0; self.cfg.tcp_receive_buffer.max(4096)]),
            tcp::SocketBuffer::new(vec![0; self.cfg.tcp_send_buffer.max(4096)]),
        );
        s.set_nagle_enabled(false);
        s.set_ack_delay(None);
        s.set_timeout(Some(smoltcp::time::Duration::from_micros(SILENT.as_micros() as u64)));
        if s.listen(IpListenEndpoint { addr: Some(dst.ip().into()), port: dst.port() }).is_err() {
            self.dev.rx.push_back(syn);
            return;
        }
        let handle = self.sockets.add(s);
        self.dev.rx.push_back(syn);
        self.poll();
        if self.sockets.get::<tcp::Socket>(handle).state() == tcp::State::Listen {
            // not a SYN it takes
            self.sockets.remove(handle);
            return;
        }
        let (up_tx, up_rx) = mpsc::channel(UP_PIECES);
        let (down_tx, down_rx) = mpsc::channel(DOWN_PIECES);
        let (abort_tx, abort_rx) = oneshot::channel();
        let down_piece = (self.cfg.tcp_send_buffer / 2).clamp(1024, DOWN_PIECE);
        tokio::spawn(carry(self.session.clone(), dst, up_rx, down_tx, abort_rx, self.shared.clone(), down_piece));
        let now = Instant::now();
        let id = self.next_id;
        self.next_id = self.next_id.wrapping_add(1);
        self.by_tuple.insert((src, dst), id);
        self.flows.insert(
            id,
            TcpFlow {
                handle,
                tuple: (src, dst),
                up: up_tx,
                down: down_rx,
                abort: Some(abort_tx),
                pending: None,
                held: None,
                born: now,
                last: now,
                established: false,
                device_fin: false,
                up_fin: false,
                down_done: false,
                reset: false,
            },
        );
        let c = &self.shared.counters;
        c.tcp_flows.fetch_add(1, Ordering::Relaxed);
        c.tcp_open.store(self.flows.len() as u64, Ordering::Relaxed);
    }

    /// Makes room for a new connection: the one idle longest goes, if it has been idle long enough.
    fn evict(&mut self) -> bool {
        let now = Instant::now();
        let Some((&id, f)) = self.flows.iter().min_by_key(|(_, f)| f.last) else { return false };
        if now.duration_since(f.last) < EVICT_IDLE {
            return false;
        }
        self.kill(&[id]);
        true
    }

    /// Resets these connections, both sides.
    fn kill(&mut self, ids: &[u32]) {
        for id in ids {
            if let Some(f) = self.flows.get_mut(id) {
                f.reset = true;
                self.sockets.get_mut::<tcp::Socket>(f.handle).abort();
            }
        }
        // (the resets leave here)
        self.poll();
        for id in ids {
            self.forget(*id);
        }
    }

    fn forget(&mut self, id: u32) {
        let Some(mut f) = self.flows.remove(&id) else { return };
        self.by_tuple.remove(&f.tuple);
        self.sockets.remove(f.handle);
        let clean = f.up_fin && f.down_done && !f.reset;
        if !clean && let Some(a) = f.abort.take() {
            let _ = a.send(());
        }
        self.shared.counters.tcp_open.store(self.flows.len() as u64, Ordering::Relaxed);
    }

    /// Every connection: its upload to the flow, its download into the socket, its ends. True when bytes moved (the
    /// sockets then have something to say: another poll).
    fn service(&mut self) -> bool {
        use tcp::State::*;
        let now = Instant::now();
        let mut moved = false;
        let mut gone: Vec<u32> = Vec::new();
        for (id, f) in self.flows.iter_mut() {
            let sock = self.sockets.get_mut::<tcp::Socket>(f.handle);
            let st = sock.state();
            f.established |= !matches!(st, Listen | SynReceived | SynSent);
            f.device_fin |= matches!(st, CloseWait | LastAck | Closing | TimeWait);

            // the device → the exit
            while sock.can_recv() && (f.up.capacity() > 0 || f.up.is_closed()) {
                let Ok(b) = sock.recv(|buf| {
                    let n = buf.len().min(UP_PIECE);
                    (n, Bytes::copy_from_slice(&buf[..n]))
                }) else {
                    break;
                };
                if b.is_empty() {
                    break;
                }
                // (closed: the far end reads no more; taken and dropped, the reset comes down the other way)
                let _ = f.up.try_send(Up::Data(b));
                moved = true;
                f.last = now;
            }
            if f.device_fin && !f.up_fin && !sock.can_recv() && (f.up.try_send(Up::Fin).is_ok() || f.up.is_closed()) {
                f.up_fin = true;
            }

            // the exit → the device
            loop {
                if f.pending.is_none() && !f.down_done {
                    match f.down.try_recv() {
                        Ok(Down::Data(b)) => f.pending = Some(b),
                        Ok(Down::Fin) => {
                            f.down_done = true;
                            sock.close();
                            moved = true;
                        }
                        Ok(Down::Reset) | Err(mpsc::error::TryRecvError::Disconnected) => {
                            f.down_done = true;
                            f.reset = true;
                            sock.abort();
                            moved = true;
                        }
                        Err(mpsc::error::TryRecvError::Empty) => {}
                    }
                }
                let Some(b) = f.pending.as_mut() else { break };
                if !sock.may_send() {
                    if matches!(sock.state(), Listen | SynReceived) {
                        // the handshake with the device is not done: in a moment
                        break;
                    }
                    // the device took its side down: nobody to give it to
                    f.pending = None;
                    f.held = None;
                    continue;
                }
                let n = sock.send_slice(b).unwrap_or(0);
                if n == 0 {
                    f.held.get_or_insert(now);
                    break;
                }
                f.held = None;
                b.advance(n);
                moved = true;
                f.last = now;
                if !b.is_empty() {
                    break;
                }
                f.pending = None;
            }

            // over: closed both ways (or reset), nothing left to pass on
            if sock.state() == Closed && !sock.can_recv() && (!f.device_fin || f.up_fin || f.reset) {
                gone.push(*id);
            }
        }
        if !gone.is_empty() {
            // (an aborted socket's reset leaves in this poll)
            self.poll();
            for id in gone {
                self.forget(id);
            }
        }
        moved
    }

    fn housekeeping(&mut self) {
        let now = Instant::now();
        self.udp.sweep(self.cfg.udp_idle, now);
        let stuck: Vec<u32> = self
            .flows
            .iter()
            .filter(|(_, f)| !f.established && now.duration_since(f.born) >= HANDSHAKE)
            .map(|(id, _)| *id)
            .collect();
        if !stuck.is_empty() {
            self.kill(&stuck);
        }
        // Downloads the device stopped reading each hold a stream's window, out of the one window all of the
        // session's flows share: enough of them and nothing else moves. Past the limit the longest stalled go.
        let mut stalled: Vec<(Instant, u32)> = self
            .flows
            .iter()
            .filter_map(|(id, f)| f.held.filter(|t| now.duration_since(*t) >= STALLED).map(|t| (t, *id)))
            .collect();
        if stalled.len() > self.cfg.max_stalled {
            stalled.sort();
            let shed: Vec<u32> = stalled[..stalled.len() - self.cfg.max_stalled].iter().map(|(_, id)| *id).collect();
            self.shared.counters.tcp_shed.fetch_add(shed.len() as u64, Ordering::Relaxed);
            self.kill(&shed);
        }
    }

    // MARK: UDP

    fn udp_up(&mut self, src: SocketAddr, dst: SocketAddr, payload: Bytes) {
        let now = Instant::now();
        let (flow, new) = self.udp.flow(src, self.cfg.max_udp_flows, now);
        let c = &self.shared.counters;
        if new {
            c.udp_flows.fetch_add(1, Ordering::Relaxed);
        }
        let Some(slot) = self.udp.slots.get_mut(&flow) else { return };
        slot.last = now;
        let peer = if dst.port() == 53 && self.dns.contains(&dst.ip()) {
            slot.dns = Some(dst.ip());
            UdpPeer::Resolver
        } else {
            UdpPeer::Addr(dst)
        };
        if self.session.send_udp_flow(&UdpDatagram { flow, peer, payload }).is_err() {
            c.not_carried.fetch_add(1, Ordering::Relaxed);
        }
    }

    fn udp_down(&mut self, d: UdpDatagram) {
        let Some(slot) = self.udp.slots.get_mut(&d.flow) else { return };
        slot.last = Instant::now();
        let from = match d.peer {
            UdpPeer::Addr(a) => SocketAddr::new(a.ip().to_canonical(), a.port()),
            UdpPeer::Resolver => match slot.dns {
                Some(ip) => SocketAddr::new(ip, 53),
                None => return,
            },
        };
        // (a device that is not taking its packets: dropped past twice the mark)
        let packet =
            (self.shared.out_len() < 2 * OUT_HIGH).then(|| udp_packet(from, slot.src, &d.payload, self.cfg.mtu));
        match packet.flatten() {
            Some(p) => self.shared.push(p),
            None => {
                self.shared.counters.not_carried.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
}
