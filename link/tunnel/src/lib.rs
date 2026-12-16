//! uu Link tunnel (docs/LINK.md「出口」「隧道」): a device's IP packets as the flows of an exit session.
//!
//! An operating system's VPN interface hands over IP packets; an exit carries flows (a TCP connection is one stream,
//! UDP rides datagrams). This is the layer between: every TCP connection the device opens is ended here, by a TCP of
//! this side's own (smoltcp), and its bytes go on as a flow; UDP packets are unwrapped into the flow's datagrams and
//! wrapped again on the way back; UDP port 53 to one of the tunnel's resolver addresses is the exit's own resolver.
//! Nothing here touches a network interface: packets in ([`Tunnel::send`]), packets out ([`Tunnel::recv`]).
//!
//! ```ignore
//! let session = endpoint.dial(&target, hello, DialOptions { exit: true, ..Default::default() }).await?;
//! let tunnel = Tunnel::start(session, TunnelConfig { dns: vec!["10.111.0.1".parse()?], ..Default::default() })?;
//! // the interface's reader:  while let Some(p) = interface.read().await { tunnel.send(p).await; }
//! // the interface's writer:  while let Some(ps) = tunnel.recv(64).await { interface.write(ps).await; }
//! ```

mod engine;
mod packet;
#[cfg(test)]
mod tests;

use std::{
    net::IpAddr,
    sync::{Arc, atomic::Ordering},
    time::Duration,
};

use bytes::Bytes;
use tokio::sync::mpsc;
use uu_link::{LinkError, Result, Session};

use engine::Shared;

/// How a tunnel is set up.
#[derive(Debug, Clone)]
pub struct TunnelConfig {
    /// The interface's MTU, 1280…1500: no packet handed back is longer. TCP is carried as bytes, so for it this has
    /// nothing to do with the path to the server; a UDP datagram is carried whole and leaves the exit as it came,
    /// so more than the Internet's 1500 would only invite datagrams that do not arrive.
    pub mtu: usize,
    /// The resolver addresses the device was told (addresses of the tunnel's own, routed into it): UDP port 53 to
    /// one of them goes to the exit's resolver. Empty: name questions go wherever the device sends them.
    pub dns: Vec<IpAddr>,
    /// TCP connections at once. A new one past it takes the place of the one idle longest when that has been idle
    /// for 30 s; otherwise it is refused (reset).
    pub max_tcp_flows: usize,
    /// What one connection's upload may wait in here, bytes (its receive window towards the device).
    pub tcp_receive_buffer: usize,
    /// What one connection's download may wait in here, bytes.
    pub tcp_send_buffer: usize,
    /// Downloads the device has stopped reading (nothing taken for 10 s) that may wait at once. Each holds one
    /// stream's window of the window all the session's flows share, so past this the one stalled longest is reset
    /// rather than let them stop every other connection.
    pub max_stalled: usize,
    /// UDP sockets of the device at once (past it the idlest gives way), and how long an unused one is remembered.
    pub max_udp_flows: usize,
    pub udp_idle: Duration,
}

impl Default for TunnelConfig {
    fn default() -> Self {
        TunnelConfig {
            mtu: 1500,
            dns: Vec::new(),
            max_tcp_flows: 512,
            tcp_receive_buffer: 64 * 1024,
            tcp_send_buffer: 128 * 1024,
            max_stalled: 4,
            max_udp_flows: 512,
            udp_idle: Duration::from_secs(120),
        }
    }
}

impl TunnelConfig {
    /// For a process with little memory (an iOS Packet Tunnel extension gets 50 MB; dial with
    /// `DialOptions::compact` too): 384 connections of 16 + 32 KiB, 18 MB if every one of them were full, and 3
    /// stalled downloads (half of that session's 6 MB).
    pub fn compact() -> Self {
        TunnelConfig {
            max_tcp_flows: 384,
            tcp_receive_buffer: 16 * 1024,
            tcp_send_buffer: 32 * 1024,
            max_stalled: 3,
            max_udp_flows: 256,
            ..TunnelConfig::default()
        }
    }
}

/// What a tunnel has carried.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TunnelStats {
    /// From the device / to the device.
    pub packets_in: u64,
    pub bytes_in: u64,
    pub packets_out: u64,
    pub bytes_out: u64,
    /// TCP connections taken, open now, refused (the limit), and reset as stalled (`max_stalled`).
    pub tcp_flows: u64,
    pub tcp_open: u64,
    pub tcp_refused: u64,
    pub tcp_shed: u64,
    /// UDP sockets of the device seen.
    pub udp_flows: u64,
    /// Packets not carried: another protocol, a fragment, a datagram with no room.
    pub not_carried: u64,
}

/// A running tunnel over one exit session. Dropping it stops it (the device's connections are reset).
pub struct Tunnel {
    shared: Arc<Shared>,
    inbound: mpsc::Sender<Bytes>,
}

impl Tunnel {
    /// Starts carrying. Needs a tokio runtime (it spawns its tasks) and a client session the server granted an exit
    /// to (`Session::exit_available`). The tunnel ends with the session.
    pub fn start(session: Session, config: TunnelConfig) -> Result<Tunnel> {
        if !session.exit_available() {
            return Err(LinkError::InvalidArgument("the server is no exit".into()));
        }
        if config.mtu < 1280 || config.mtu > 1500 {
            return Err(LinkError::InvalidArgument("a tunnel's mtu is 1280…1500".into()));
        }
        let shared = Arc::new(Shared::default());
        let (inbound, rx) = mpsc::channel(engine::IN_QUEUE);
        engine::spawn(session, config, shared.clone(), rx);
        Ok(Tunnel { shared, inbound })
    }

    /// One IP packet from the device. Waits when the tunnel is behind (the device's own queue then holds what
    /// follows); `false` once the tunnel has stopped.
    pub async fn send(&self, packet: Bytes) -> bool {
        self.inbound.send(packet).await.is_ok()
    }

    /// The next IP packets for the device, at most `max`, as soon as there is one; `None` once the tunnel has
    /// stopped. One reader.
    pub async fn recv(&self, max: usize) -> Option<Vec<Bytes>> {
        self.shared.recv(max.max(1)).await
    }

    pub fn stats(&self) -> TunnelStats {
        let c = &self.shared.counters;
        TunnelStats {
            packets_in: c.packets_in.load(Ordering::Relaxed),
            bytes_in: c.bytes_in.load(Ordering::Relaxed),
            packets_out: c.packets_out.load(Ordering::Relaxed),
            bytes_out: c.bytes_out.load(Ordering::Relaxed),
            tcp_flows: c.tcp_flows.load(Ordering::Relaxed),
            tcp_open: c.tcp_open.load(Ordering::Relaxed),
            tcp_refused: c.tcp_refused.load(Ordering::Relaxed),
            tcp_shed: c.tcp_shed.load(Ordering::Relaxed),
            udp_flows: c.udp_flows.load(Ordering::Relaxed),
            not_carried: c.not_carried.load(Ordering::Relaxed),
        }
    }

    /// Whether it has stopped (asked to, or its session ended).
    pub fn is_stopped(&self) -> bool {
        self.shared.stopped.load(Ordering::Relaxed)
    }

    /// Stops it: `recv` returns what is left, then `None`.
    pub fn stop(&self) {
        self.shared.stop.notify_one();
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.stop();
    }
}
