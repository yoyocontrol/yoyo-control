//! The probe's tunnel mode (docs/LINK.md「隧道」), Linux only:
//!
//!     uu-link-probe tun <id> <ip:port>[,…] [--dev uutun0] [--mtu 1500] [--dns <ip>] [--compact] [--token <t>] [--relay <url>]
//!
//! Makes the TUN device `--dev` (needs CAP_NET_ADMIN and /dev/net/tun) and carries what the kernel routes into it
//! through the server's exit (`--compact`: with the windows and buffers of a process with little memory,
//! `DialOptions::compact` and `TunnelConfig::compact()`). The device is the caller's to set up once it is there (the line `tun <dev> …` says
//! so): an address, up, the routes — and never the route to the server itself.
//!
//!     ip addr add 10.111.0.2/24 dev uutun0 && ip link set uutun0 mtu 1500 up && ip route add 198.18.0.0/15 dev uutun0

#[cfg(not(target_os = "linux"))]
pub async fn tun(_: &[String]) {
    eprintln!("probe: tun is for Linux (a TUN device)");
    std::process::exit(2)
}

#[cfg(target_os = "linux")]
pub use linux::tun;

#[cfg(target_os = "linux")]
mod linux {
    use std::{
        io,
        net::IpAddr,
        os::fd::{AsRawFd, FromRawFd, OwnedFd},
        process::exit,
        sync::Arc,
        time::Duration,
    };

    use bytes::Bytes;
    use tokio::io::unix::AsyncFd;
    use uu_link_tunnel::{Tunnel, TunnelConfig};

    use crate::{exit::dial_exit, flag, usage};

    const TUNSETIFF: libc::c_ulong = 0x4004_54ca;
    const IFF_TUN: libc::c_short = 0x0001;
    const IFF_NO_PI: libc::c_short = 0x1000;

    /// The TUN device `name`, non-blocking, whole IP packets (no packet information header).
    fn open(name: &str) -> io::Result<OwnedFd> {
        if name.is_empty() || name.len() > 15 {
            return Err(io::Error::other("a device name is 1…15 bytes"));
        }
        let fd = unsafe { libc::open(c"/dev/net/tun".as_ptr(), libc::O_RDWR | libc::O_NONBLOCK | libc::O_CLOEXEC) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        // struct ifreq: the name (16 bytes), then the flags (a short) in its union
        let mut req = [0u8; 40];
        req[..name.len()].copy_from_slice(name.as_bytes());
        req[16..18].copy_from_slice(&(IFF_TUN | IFF_NO_PI).to_ne_bytes());
        if unsafe { libc::ioctl(fd.as_raw_fd(), TUNSETIFF as _, req.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(fd)
    }

    pub async fn tun(args: &[String]) {
        let (_ep, s) = dial_exit(args).await;
        let dev = flag(args, "--dev").unwrap_or_else(|| "uutun0".into());
        let mtu: usize = flag(args, "--mtu").map(|m| m.parse().unwrap_or_else(|_| usage())).unwrap_or(1500);
        let dns: Vec<IpAddr> = flag(args, "--dns").map(|d| d.parse().unwrap_or_else(|_| usage())).into_iter().collect();
        let fd = open(&dev).unwrap_or_else(|e| {
            eprintln!("probe: tun {dev}: {e}");
            exit(1)
        });
        // SAFETY: the device is ours alone, and is open for as long as the `AsyncFd` that owns it
        let fd = Arc::new(unsafe { AsyncFd::register(fd) }.unwrap_or_else(|e| {
            eprintln!("probe: tun {dev}: {}", io::Error::from(e));
            exit(1)
        }));
        let base =
            if args.iter().any(|a| a == "--compact") { TunnelConfig::compact() } else { TunnelConfig::default() };
        let tunnel = Arc::new(Tunnel::start(s.clone(), TunnelConfig { mtu, dns, ..base }).unwrap_or_else(|e| {
            eprintln!("probe: {e}");
            exit(1)
        }));
        println!("tun {dev} mtu {mtu}");

        // the kernel's packets → the tunnel
        let (r, t) = (fd.clone(), tunnel.clone());
        tokio::spawn(async move {
            let mut buf = vec![0u8; 65536];
            loop {
                let Ok(mut ready) = r.readable().await else { break };
                loop {
                    let n = unsafe { libc::read(r.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
                    if n > 0 {
                        if !t.send(Bytes::copy_from_slice(&buf[..n as usize])).await {
                            return;
                        }
                    } else {
                        if n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::WouldBlock {
                            return;
                        }
                        ready.clear_ready();
                        break;
                    }
                }
            }
        });
        // the tunnel's packets → the kernel
        let (w, t) = (fd.clone(), tunnel.clone());
        tokio::spawn(async move {
            while let Some(packets) = t.recv(64).await {
                for p in packets {
                    loop {
                        let n = unsafe { libc::write(w.as_raw_fd(), p.as_ptr().cast(), p.len()) };
                        if n >= 0 || io::Error::last_os_error().kind() != io::ErrorKind::WouldBlock {
                            // (anything else: the kernel did not want this packet)
                            break;
                        }
                        match w.writable().await {
                            Ok(mut ready) => ready.clear_ready(),
                            Err(_) => return,
                        }
                    }
                }
            }
        });

        let mut last = tunnel.stats();
        loop {
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_secs(10)) => {
                    let now = tunnel.stats();
                    if now != last {
                        eprintln!(
                            "tunnel: tcp {} flows ({} open, {} refused, {} shed), udp {} flows, in {:.1} MB, out {:.1} MB, not carried {}",
                            now.tcp_flows, now.tcp_open, now.tcp_refused, now.tcp_shed, now.udp_flows,
                            now.bytes_in as f64 / 1e6, now.bytes_out as f64 / 1e6, now.not_carried
                        );
                        last = now;
                    }
                }
                info = s.closed() => {
                    eprintln!("probe: session closed: {}", info.describe());
                    exit(1)
                }
            }
        }
    }
}
