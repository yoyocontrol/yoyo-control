//! What the engine reads off an IP packet, and the UDP packets it builds for the device.

use std::{
    net::{IpAddr, SocketAddr},
    ops::Range,
};

use bytes::{Bytes, BytesMut};
use smoltcp::{
    phy::ChecksumCapabilities,
    wire::{IpAddress, IpProtocol, Ipv4Packet, Ipv4Repr, Ipv6Packet, Ipv6Repr, TcpPacket, UdpPacket, UdpRepr},
};

/// One packet from the device.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    /// `syn`: a connection's first packet (SYN without ACK).
    Tcp { src: SocketAddr, dst: SocketAddr, syn: bool },
    /// `payload`: where the datagram's bytes are in the packet.
    Udp { src: SocketAddr, dst: SocketAddr, payload: Range<usize> },
    /// Not carried: another protocol, a fragment, an IPv6 extension header, something malformed.
    Other,
}

pub(crate) fn classify(p: &[u8]) -> Kind {
    match p.first().map(|b| b >> 4) {
        Some(4) => {
            let Ok(ip) = Ipv4Packet::new_checked(p) else { return Kind::Other };
            let (head, total) = (ip.header_len() as usize, ip.total_len() as usize);
            if ip.more_frags() || ip.frag_offset() != 0 || total < head || total > p.len() {
                return Kind::Other;
            }
            transport(ip.next_header(), p, head..total, IpAddr::V4(ip.src_addr()), IpAddr::V4(ip.dst_addr()))
        }
        Some(6) => {
            let Ok(ip) = Ipv6Packet::new_checked(p) else { return Kind::Other };
            let end = 40 + ip.payload_len() as usize;
            if end > p.len() {
                return Kind::Other;
            }
            transport(ip.next_header(), p, 40..end, IpAddr::V6(ip.src_addr()), IpAddr::V6(ip.dst_addr()))
        }
        _ => Kind::Other,
    }
}

fn transport(proto: IpProtocol, p: &[u8], l4: Range<usize>, src: IpAddr, dst: IpAddr) -> Kind {
    match proto {
        IpProtocol::Tcp => {
            let Ok(t) = TcpPacket::new_checked(&p[l4]) else { return Kind::Other };
            Kind::Tcp {
                src: SocketAddr::new(src, t.src_port()),
                dst: SocketAddr::new(dst, t.dst_port()),
                syn: t.syn() && !t.ack(),
            }
        }
        IpProtocol::Udp => {
            let Ok(u) = UdpPacket::new_checked(&p[l4.clone()]) else { return Kind::Other };
            let len = u.len() as usize;
            if len < 8 || len > l4.len() {
                return Kind::Other;
            }
            Kind::Udp {
                src: SocketAddr::new(src, u.src_port()),
                dst: SocketAddr::new(dst, u.dst_port()),
                payload: l4.start + 8..l4.start + len,
            }
        }
        _ => Kind::Other,
    }
}

/// A UDP packet `from` → `to` (one family) carrying `payload`; `None` when the families differ or it would be longer
/// than `mtu`.
pub(crate) fn udp_packet(from: SocketAddr, to: SocketAddr, payload: &[u8], mtu: usize) -> Option<Bytes> {
    let caps = ChecksumCapabilities::default();
    let udp = UdpRepr { src_port: from.port(), dst_port: to.port() };
    let head = match (from.ip(), to.ip()) {
        (IpAddr::V4(_), IpAddr::V4(_)) => 20,
        (IpAddr::V6(_), IpAddr::V6(_)) => 40,
        _ => return None,
    };
    let len = head + 8 + payload.len();
    if len > mtu || 8 + payload.len() > u16::MAX as usize {
        return None;
    }
    let mut b = BytesMut::zeroed(len);
    match (from.ip(), to.ip()) {
        (IpAddr::V4(s), IpAddr::V4(d)) => {
            let ip = Ipv4Repr {
                src_addr: s,
                dst_addr: d,
                next_header: IpProtocol::Udp,
                payload_len: 8 + payload.len(),
                hop_limit: 64,
            };
            ip.emit(&mut Ipv4Packet::new_unchecked(&mut b[..]), &caps);
            udp.emit(
                &mut UdpPacket::new_unchecked(&mut b[head..]),
                &IpAddress::Ipv4(s),
                &IpAddress::Ipv4(d),
                payload.len(),
                |buf| buf.copy_from_slice(payload),
                &caps,
            );
        }
        (IpAddr::V6(s), IpAddr::V6(d)) => {
            let ip = Ipv6Repr {
                src_addr: s,
                dst_addr: d,
                next_header: IpProtocol::Udp,
                payload_len: 8 + payload.len(),
                hop_limit: 64,
            };
            ip.emit(&mut Ipv6Packet::new_unchecked(&mut b[..]));
            udp.emit(
                &mut UdpPacket::new_unchecked(&mut b[head..]),
                &IpAddress::Ipv6(s),
                &IpAddress::Ipv6(d),
                payload.len(),
                |buf| buf.copy_from_slice(payload),
                &caps,
            );
        }
        _ => return None,
    }
    Some(b.freeze())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_built_udp_packet_reads_back() {
        for (from, to) in [("192.0.2.7:53", "10.111.0.2:40000"), ("[2001:db8::7]:443", "[fd00::2]:40000")] {
            let (from, to): (SocketAddr, SocketAddr) = (from.parse().unwrap(), to.parse().unwrap());
            let p = udp_packet(from, to, b"hello", 1500).unwrap();
            match classify(&p) {
                Kind::Udp { src, dst, payload } => {
                    assert_eq!((src, dst), (from, to));
                    assert_eq!(&p[payload], b"hello");
                }
                k => panic!("{k:?}"),
            }
        }
    }

    #[test]
    fn what_is_not_carried() {
        let (from, to): (SocketAddr, SocketAddr) = ("192.0.2.7:53".parse().unwrap(), "10.111.0.2:4".parse().unwrap());
        // longer than the device takes; two families
        assert!(udp_packet(from, to, &[0; 1473], 1500).is_none());
        assert!(udp_packet(from, to, &[0; 1472], 1500).is_some());
        assert!(udp_packet(from, "[fd00::2]:4".parse().unwrap(), b"x", 1500).is_none());
        // a fragment, ICMP, a cut packet, nothing
        let mut p = udp_packet(from, to, b"hello", 1500).unwrap().to_vec();
        p[6] |= 0x20; // more fragments
        assert_eq!(classify(&p), Kind::Other);
        let mut p = udp_packet(from, to, b"hello", 1500).unwrap().to_vec();
        p[9] = 1; // ICMP
        assert_eq!(classify(&p), Kind::Other);
        let p = udp_packet(from, to, b"hello", 1500).unwrap();
        assert_eq!(classify(&p[..p.len() - 1]), Kind::Other);
        assert_eq!(classify(&[]), Kind::Other);
    }
}
