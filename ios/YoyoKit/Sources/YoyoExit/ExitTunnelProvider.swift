import Foundation
import NetworkExtension
import OSLog
import YoyoCore
import YoyoLink
import YoyoLinkClient

/// A Packet Tunnel provider whose device leaves for the internet through a computer's uu Link exit (docs/LINK.md
/// 「出口」「隧道」). An app's extension subclasses it and says whom to dial (`exitDial`); the rest is here: the exit
/// session (dialed again whenever it is lost, the interface staying up meanwhile), the interface's addresses, routes
/// and resolver, and the packets both ways.
///
/// The interface: 198.18.0.2 and a ULA address of its own, every IPv4 and IPv6 route, MTU 1500, and one resolver —
/// the tunnel's own addresses, which the exit answers with its resolver (so names are asked from the computer's
/// network, not the device's). The provider's own sockets — the Link session — do not go into its tunnel; the
/// computer's public addresses (the dial's `direct` ones and the one the session runs to) are routed around it, so
/// the app's own Link sessions with that computer go straight to it instead of through the exit and back. Its
/// addresses on private networks are not: away from home they are reached through the exit, like the rest of its
/// network.
///
/// Memory: an iOS provider gets 50 MB. The session and the tunnel are the compact ones (`dialExit(compact:)`,
/// `PacketTunnelSettings.compact`).
open class YoyoExitTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    /// Whom to dial and as whom: `hello.credential` is what the computer's authenticator is shown.
    public struct Dial: Sendable {
        public var target: DialTarget
        public var hello: Hello

        public init(target: DialTarget, hello: Hello) {
            self.target = target
            self.hello = hello
        }
    }

    public enum Failure: LocalizedError, Equatable {
        /// `exitDial` has nobody (signed out, no computer chosen): the tunnel ends.
        case nobody(String)
        /// The computer refused this device (`denied`): the tunnel ends.
        case refused(String)
        /// The computer is no exit (its `welcome` has no `exit`): the tunnel ends.
        case notAnExit
        /// It could not be reached in time (the first dial only: later ones are tried again).
        case unreachable(String)

        public var errorDescription: String? {
            switch self {
            case .nobody(let m): "exit: \(m)"
            case .refused(let m): "exit refused: \(m)"
            case .notAnExit: "the computer is not an exit"
            case .unreachable(let m): "exit unreachable: \(m)"
            }
        }
    }

    /// The interface's addresses: the tunnel's end (also the resolver the device is given) and the device's.
    public static let gateway4 = "198.18.0.1"
    public static let device4 = "198.18.0.2"
    public static let gateway6 = "fd75:756c:696e:6b01::1"
    public static let device6 = "fd75:756c:696e:6b01::2"
    public static let mtu = 1500

    private static let log = Logger(subsystem: "ca.sarria.yoyocontrol", category: "exit")

    private struct Link {
        let session: LinkSession
        let tunnel: LinkPacketTunnel
        /// The computer's public addresses (no ports), in order.
        let around: [String]
    }

    private struct State {
        var link: Link?
        var run: Task<Void, Never>?
        var stopped = false
        var since: Date?
        var redials = 0
    }

    private let state = Locked(State())

    /// Whom to dial. Asked before every dial — the first, and each one after the session was lost — so what it reads
    /// (a keychain, the provider's configuration) may change meanwhile. Throwing `Failure.nobody` ends the tunnel;
    /// anything else thrown is tried again like a dial that failed.
    open func exitDial() async throws -> Dial {
        throw Failure.nobody("no exitDial")
    }

    // MARK: The provider

    override open func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let done = Once(completionHandler)
        let run = Task { [weak self] in
            guard let self else { return }
            do {
                let link = try await self.connect(first: true)
                try await self.setTunnelNetworkSettings(Self.settings(around: link.around))
                done.call(nil)
                self.read()
                await self.serve(link)
            } catch {
                Self.log.error("start: \(String(describing: error), privacy: .public)")
                // (as an NSError with its words in it: what the app reads back in another process)
                done.call(((error as? Failure) ?? .unreachable(error.localizedDescription)).nsError)
            }
        }
        state.withLock { $0.run = run }
    }

    override open func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        let (link, run) = state.withLock { s -> (Link?, Task<Void, Never>?) in
            s.stopped = true
            defer { s.link = nil }
            return (s.link, s.run)
        }
        run?.cancel()
        link?.tunnel.stop()
        let done = Once<Void> { completionHandler() }
        let session = link?.session
        Task {
            await session?.close(code: 0, reason: "stopped")
            done.call(())
        }
    }

    /// Any message from the app is answered with the tunnel's status (`YoyoExitStatus`'s JSON).
    override open func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        completionHandler?(status().json)
    }

    /// The tunnel as it is now.
    public func status() -> YoyoExitStatus {
        let (link, since, redials) = state.withLock { ($0.link, $0.since, $0.redials) }
        guard let link else { return YoyoExitStatus(up: false, redials: redials) }
        let t = link.tunnel.stats()
        let path = link.session.path()
        return YoyoExitStatus(up: true, path: "\(path.kind)", since: since?.timeIntervalSince1970, redials: redials,
                              bytesIn: t.bytesIn, bytesOut: t.bytesOut, connections: t.tcpOpen)
    }

    // MARK: The session

    private var stopped: Bool { state.withLock { $0.stopped } }

    /// One exit session and its tunnel. `first`: failures are final (the caller is told why it did not start).
    private func connect(first: Bool) async throws -> Link {
        let dial = try await exitDial()
        let session: LinkSession
        do {
            let endpoint = try await YoyoLinkClient.shared.endpoint()
            session = try await endpoint.dialExit(target: dial.target, hello: dial.hello, connectTimeoutMs: 10_000, compact: true)
        } catch let LinkError.Denied(code, message) {
            throw Failure.refused("\(code): \(message)")
        } catch {
            throw Failure.unreachable(YoyoLinkClient.describe(error))
        }
        guard session.exitAvailable() else {
            await session.close(code: 0, reason: "no exit")
            throw Failure.notAnExit
        }
        let tunnel = try session.startTunnel(settings: PacketTunnelSettings(mtu: UInt16(Self.mtu),
                                                                              dns: [Self.gateway4, Self.gateway6], compact: true))
        Self.log.notice("exit up: \(String(describing: session.path().kind), privacy: .public)\(first ? "" : " (again)", privacy: .public)")
        var around: [String] = []
        for a in dial.target.direct + [session.path().remote].compactMap({ $0 }) {
            if let host = Self.host(of: a), Self.isPublic(host), !around.contains(host) { around.append(host) }
        }
        return Link(session: session, tunnel: tunnel, around: around.sorted())
    }

    /// Carries `link` until its session is lost, then dials again (0.5 s, doubling to 15 s) with the interface still
    /// up — the device's connections of before are gone, new ones wait for the session — until the tunnel is stopped
    /// or the computer says no.
    private func serve(_ first: Link) async {
        var link = first
        while true {
            let live = state.withLock { s -> Bool in
                guard !s.stopped else { return false }
                s.link = link
                s.since = Date()
                return true
            }
            guard live else {
                link.tunnel.stop()
                await link.session.close(code: 0, reason: "stopped")
                return
            }
            reasserting = false
            while let packets = await link.tunnel.recv(max: 64) {
                packetFlow.writePackets(packets, withProtocols: packets.map(Self.family))
            }
            // the tunnel ended: its session did, or we were stopped
            state.withLock { if $0.link?.tunnel === link.tunnel { $0.link = nil } }
            await link.session.close(code: 0, reason: "tunnel ended")
            if stopped { return }
            Self.log.notice("exit lost: dialing again")
            reasserting = true
            var wait = 0.5
            while true {
                if stopped || Task.isCancelled { return }
                do {
                    let next = try await connect(first: false)
                    // (the computer moved: its new addresses go around the tunnel too)
                    if next.around != link.around { try? await setTunnelNetworkSettings(Self.settings(around: next.around)) }
                    link = next
                    state.withLock { $0.redials += 1 }
                    break
                } catch let failure as Failure where !failure.isTransient {
                    Self.log.error("exit over: \(failure.localizedDescription, privacy: .public)")
                    cancelTunnelWithError(failure.nsError)
                    return
                } catch {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    wait = min(wait * 2, 15)
                }
            }
        }
    }

    /// The device's packets, a batch at a time, in order. Without a session they are dropped (the device sends again).
    private func read() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, !self.stopped else { return }
            guard let tunnel = self.state.withLock({ $0.link?.tunnel }) else {
                self.read()
                return
            }
            Task {
                _ = await tunnel.send(packets: packets)
                self.read()
            }
        }
    }

    // MARK: The interface

    /// `around`: addresses that stay outside the tunnel (the computer's own).
    static func settings(around: [String] = []) -> NEPacketTunnelNetworkSettings {
        // (the "remote address" is only a label in Settings: the tunnel's far end is the gateway address)
        let s = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: gateway4)
        let v4 = NEIPv4Settings(addresses: [device4], subnetMasks: ["255.255.255.252"])
        v4.includedRoutes = [NEIPv4Route.default()]
        v4.excludedRoutes = around.filter { !$0.contains(":") }.map { NEIPv4Route(destinationAddress: $0, subnetMask: "255.255.255.255") }
        s.ipv4Settings = v4
        let v6 = NEIPv6Settings(addresses: [device6], networkPrefixLengths: [126])
        v6.includedRoutes = [NEIPv6Route.default()]
        v6.excludedRoutes = around.filter { $0.contains(":") }.map { NEIPv6Route(destinationAddress: $0, networkPrefixLength: 128) }
        s.ipv6Settings = v6
        let dns = NEDNSSettings(servers: [gateway4, gateway6])
        // every name: the device's other resolvers are not asked while the tunnel is up
        dns.matchDomains = [""]
        s.dnsSettings = dns
        s.mtu = NSNumber(value: mtu)
        return s
    }

    /// An address of the internet: not one of a private network (RFC 1918, CGNAT, link-local, a ULA).
    static func isPublic(_ host: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let a = UInt32(bigEndian: v4.s_addr)
            let (o0, o1) = (a >> 24, (a >> 16) & 0xff)
            return !(o0 == 10 || (o0 == 172 && (16...31).contains(o1)) || (o0 == 192 && o1 == 168)
                || (o0 == 100 && (64...127).contains(o1)) || (o0 == 169 && o1 == 254) || o0 == 127 || o0 == 0 || o0 >= 224)
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            // 2000::/3 is the internet's
            return withUnsafeBytes(of: &v6) { $0[0] } & 0xe0 == 0x20
        }
        return false
    }

    /// The address of `ip:port` / `[ipv6]:port` (nil: not one, or loopback / unspecified).
    static func host(of address: String) -> String? {
        var host = address
        if host.hasPrefix("[") {
            guard let end = host.firstIndex(of: "]") else { return nil }
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if let colon = host.lastIndex(of: ":"), host.filter({ $0 == ":" }).count == 1 {
            host = String(host[..<colon])
        }
        // (a zone like fe80::1%en0 is no route)
        guard !host.contains("%") else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return host.hasPrefix("127.") || host == "0.0.0.0" ? nil : host
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return host == "::1" || host == "::" ? nil : host
        }
        return nil
    }

    /// AF_INET / AF_INET6 of an IP packet, as `writePackets` wants it.
    static func family(_ packet: Data) -> NSNumber {
        NSNumber(value: (packet.first ?? 0x40) >> 4 == 6 ? AF_INET6 : AF_INET)
    }
}

extension YoyoExitTunnelProvider.Failure {
    /// Worth dialing again.
    var isTransient: Bool {
        if case .unreachable = self { return true }
        return false
    }

    /// The domain of a failure as the system keeps it for the app (`YoyoExitControl.lastFailure`).
    static let errorDomain = "YoyoExit"

    /// The failure as it crosses to the app: the case in the code, its words in the description.
    var nsError: NSError {
        let (code, words): (Int, String) = switch self {
        case .nobody(let m): (1, m)
        case .refused(let m): (2, m)
        case .notAnExit: (3, "")
        case .unreachable(let m): (4, m)
        }
        return NSError(domain: Self.errorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: words])
    }

    /// The failure an `nsError` was (nil: not one of ours — the system's own reason, a stop).
    init?(nsError: NSError) {
        guard nsError.domain == Self.errorDomain else { return nil }
        let words = nsError.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
        switch nsError.code {
        case 1: self = .nobody(words)
        case 2: self = .refused(words)
        case 3: self = .notAnExit
        case 4: self = .unreachable(words)
        default: return nil
        }
    }
}

/// A completion handler that is called once.
private final class Once<T>: @unchecked Sendable {
    private let state: Locked<((T) -> Void)?>

    init(_ body: @escaping (T) -> Void) { state = Locked(body) }

    func call(_ value: T) {
        let body = state.withLock { b -> ((T) -> Void)? in
            defer { b = nil }
            return b
        }
        body?(value)
    }
}

/// What a tunnel says about itself (the provider's answer to any app message).
public struct YoyoExitStatus: Codable, Equatable, Sendable {
    /// A session is up (false: dialing again).
    public var up: Bool
    /// `lan` / `direct` / `relay` / …: the session's path.
    public var path: String?
    /// Since when this session (unix seconds).
    public var since: Double?
    /// How many times the session was dialed again.
    public var redials: Int
    public var bytesIn: UInt64
    public var bytesOut: UInt64
    /// TCP connections open now.
    public var connections: UInt64

    public init(up: Bool, path: String? = nil, since: Double? = nil, redials: Int = 0, bytesIn: UInt64 = 0, bytesOut: UInt64 = 0,
                connections: UInt64 = 0) {
        self.up = up
        self.path = path
        self.since = since
        self.redials = redials
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.connections = connections
    }

    var json: Data? { try? JSONEncoder().encode(self) }

    public init?(json: Data?) {
        guard let json, let s = try? JSONDecoder().decode(YoyoExitStatus.self, from: json) else { return nil }
        self = s
    }
}
