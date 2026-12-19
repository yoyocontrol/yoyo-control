import Foundation
import Network
import YoyoCore
import YoyoLink

// The phone's two roads to a computer (docs/LINK.md「另一条路」). A phone keeps a weak Wi-Fi as its default route for
// seconds after it stopped carrying anything, and a session's paths are picked when they open, not when they turn bad:
// a session on such a Wi-Fi waits until the system gives the Wi-Fi up. So while Wi-Fi is the default route and the
// cellular network is there too, the client keeps a second, standby session to the same computer from an endpoint bound
// to the cellular interface's addresses, asks both whether they still answer (`ping` → `pong`), and uses the one that
// does.

/// Which of the phone's networks a session's packets leave on.
public enum LinkRoad: String, Sendable {
    /// The system's default route (Wi-Fi when there is one, else cellular).
    case main
    /// The cellular interface, while Wi-Fi is the default route.
    case cellular
}

/// How a session's road answers (`YoyoLinkConnection.health`): what its pings say now.
public struct LinkHealth: Sendable, Equatable {
    /// The computer answers pings (`welcome.features` has `ping`).
    public var answers: Bool
    /// The last answer's round trip (ms; nil: none yet).
    public var rttMs: Double?
    /// Since the last answer, or since the session came up before the first (ms).
    public var quietMs: Double
    /// How long the oldest ping without an answer has waited (ms; nil: none waits).
    public var waitingMs: Double?
    /// Answers in a row no slower than `LinkRoadPolicy.steadyMs`.
    public var streak: Int

    public init(answers: Bool, rttMs: Double? = nil, quietMs: Double = 0, waitingMs: Double? = nil, streak: Int = 0) {
        self.answers = answers
        self.rttMs = rttMs
        self.quietMs = quietMs
        self.waitingMs = waitingMs
        self.streak = streak
    }
}

/// When a road counts as bad, and how long the choice between two waits (all ms unless said).
public struct LinkRoadPolicy: Sendable {
    /// A ping this long without its answer: the road is bad.
    public var lateMs: Double = 250
    /// An answer that took longer than this: bad.
    public var slowMs: Double = 400
    /// No answer for this long (and no ping waiting): nothing is known, as with a computer that doesn't answer pings.
    public var staleMs: Double = 3000
    /// A session being taken waits for a main road still dialing until the other road has been up this long.
    public var mainGraceMs: Double = 150
    /// …and this long for the other road still dialing when the main one is up but bad.
    public var otherPatienceMs: Double = 1200
    /// In use, the main road is left for the other when a ping waited this long (a picture stalled as long shows).
    public var stallMs: Double = 500
    /// In use, a ping this late on the main road dials the other road, to have it when the stall is real.
    public var suspectMs: Double = 250
    /// An answer no slower than this counts towards going back to the main road…
    public var steadyMs: Double = 250
    /// …after this many in a row.
    public var steadyStreak = 5
    /// Seconds between pings on a session that waits, and on the one in use.
    public var standbyPulse: TimeInterval = 1
    public var usePulse: TimeInterval = 0.2
    /// The road not taken is kept at least this long after a session was taken (seconds): the first seconds are when
    /// a Wi-Fi being walked away from gives out.
    public var spareSeconds: TimeInterval = 10
    /// On the cellular road with Wi-Fi still the default route, the main road is dialed again this often (seconds).
    public var mainRetry: TimeInterval = 5

    public init() {}

    public enum Verdict: Sendable, Equatable { case good, unknown, bad }

    /// What `h` says about its road. `late`: how long a waiting ping makes it bad (`lateMs`, or `stallMs` in use).
    public func verdict(_ h: LinkHealth, late: Double? = nil) -> Verdict {
        guard h.answers else { return .unknown }
        if let w = h.waitingMs, w >= late ?? lateMs { return .bad }
        if let r = h.rttMs, r > slowMs { return .bad }
        if h.quietMs > staleMs { return .unknown }
        return .good
    }

    /// A road of a session being taken.
    public enum State: Sendable, Equatable {
        /// Not dialed.
        case none
        case dialing
        case up(LinkHealth)
        case failed
    }

    public enum Choice: Sendable, Equatable { case main, other, wait, fail }

    /// Which road a session being taken goes on, `waitedMs` after the taking began; `otherUpMs`: how long the other road
    /// has been up. The main road whenever nothing speaks against it: it is the one the system (and the user's data
    /// plan) prefers.
    public func choose(main: State, other: State, waitedMs: Double, otherUpMs: Double = .infinity) -> Choice {
        switch main {
        case .up(let h):
            guard verdict(h) == .bad else { return .main }
            switch other {
            case .up(let o): return verdict(o) == .bad ? .main : .other
            case .dialing: return waitedMs < otherPatienceMs ? .wait : .main
            case .none, .failed: return .main
            }
        case .dialing:
            switch other {
            case .up(let o):
                if verdict(o) == .bad { return .wait }
                // both dialed at once: a main road a little behind the other is still the one to take
                return otherUpMs < mainGraceMs ? .wait : .other
            case .dialing, .none, .failed: return .wait
            }
        case .none, .failed:
            switch other {
            case .up: return .other
            case .dialing: return .wait
            case .none, .failed: return .fail
            }
        }
    }
}

/// Wakes whoever waits for something to change (a dial that finished, an answer that came).
final class LinkSignal: @unchecked Sendable {
    private struct State {
        var generation = 0
        var next = 0
        var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var expired: Set<Int> = []
    }
    private let state = Locked(State())

    /// Read before looking at what may change; `wait(after:)` returns at once when it changed since.
    var generation: Int { state.withLock { $0.generation } }

    func fire() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.generation += 1
            defer { s.waiters = [:] }
            return Array(s.waiters.values)
        }
        for w in waiters { w.resume() }
    }

    /// Returns when fired after `generation` was read, or after `seconds`.
    func wait(after generation: Int, seconds: TimeInterval) async {
        let id = state.withLock { s -> Int in s.next += 1; return s.next }
        let timer = Task { [weak self] in
            try? await Task.sleep(seconds: seconds)
            self?.state.withLock { s -> CheckedContinuation<Void, Never>? in
                if let w = s.waiters.removeValue(forKey: id) { return w }
                s.expired.insert(id)
                return nil
            }?.resume()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s -> Bool in
                if s.generation != generation || s.expired.remove(id) != nil { return true }
                s.waiters[id] = c
                return false
            }
            if now { c.resume() }
        }
        timer.cancel()
        state.withLock { _ = $0.expired.remove(id) }
    }
}

/// The cellular interface while it could carry a session beside the Wi-Fi: its addresses, and an endpoint bound to
/// them (packets from a socket bound to an interface's address leave on that interface, whatever the default route).
/// No relays on it (a relay's connection would be a second client with the same key): it reaches a computer only at
/// its public addresses.
final class LinkCellularRoad: @unchecked Sendable {
    private struct State {
        var monitor: NWPathMonitor?
        var addresses: [String] = []
        var endpoint: (addresses: [String], task: Task<LinkEndpoint, Error>)?
    }
    private let state = Locked(State())
    /// The road came or went.
    var onChange: (@Sendable () -> Void)?

    /// `YOYO_LINK_OTHER_BIND` (tests): these local addresses stand for the cellular interface's (e.g. `127.0.0.1` when the
    /// main endpoint is bound to `::1` behind an impairment proxy), and the main road counts as Wi-Fi.
    static let testAddresses: [String] = (ProcessInfo.processInfo.environment["YOYO_LINK_OTHER_BIND"] ?? "")
        .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

    /// The cellular network is up with an address a socket can be bound to (and not in Low Data Mode).
    var addresses: [String] { Self.testAddresses.isEmpty ? state.withLock { $0.addresses } : Self.testAddresses }

    func start() {
        guard Self.testAddresses.isEmpty else { return }
        let monitor = state.withLock { s -> NWPathMonitor? in
            guard s.monitor == nil else { return nil }
            let m = NWPathMonitor(requiredInterfaceType: .cellular)
            s.monitor = m
            return m
        }
        guard let monitor else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            var found: [String] = []
            if path.status == .satisfied, !path.isConstrained {
                let names = path.availableInterfaces.filter { $0.type == .cellular }.map(\.name)
                found = Self.bindable(Self.interfaceAddresses(named: Set(names)))
            }
            let (changed, stale) = self.state.withLock { s -> (Bool, Task<LinkEndpoint, Error>?) in
                guard s.addresses != found else { return (false, nil) }
                s.addresses = found
                // an endpoint bound to addresses that are gone is of no use (sessions on it end by themselves)
                let old = s.endpoint.flatMap { $0.addresses == found ? nil : $0.task }
                if old != nil { s.endpoint = nil }
                return (true, old)
            }
            if let stale { Task { if let e = try? await stale.value { await e.close() } } }
            if changed {
                YoyoLinkClient.emit("link[phone]: cellular road \(found.isEmpty ? "gone" : "there (\(found.count) addresses)")", level: .debug)
                self.onChange?()
            }
        }
        monitor.start(queue: DispatchQueue(label: "ca.sarria.yoyocontrol.link-cellular", qos: .utility))
    }

    /// The endpoint bound to the cellular addresses (bound on first use, again when they changed). Throws without any.
    func endpoint(key: @escaping @Sendable () -> Data) async throws -> LinkEndpoint {
        let addresses = addresses
        guard !addresses.isEmpty else { throw LinkError.Bind(message: "no cellular address") }
        let task = state.withLock { s -> Task<LinkEndpoint, Error> in
            if let e = s.endpoint, e.addresses == addresses { return e.task }
            let t = Task { () throws -> LinkEndpoint in
                let endpoint = try await bindEndpoint(config: EndpointConfig(role: .client, secretKey: key(), port: 0, relays: [],
                                                                             portmapper: false, guard: nil, bindIps: addresses))
                await endpoint.networkChanged(iface: .cellular)
                return endpoint
            }
            s.endpoint = (addresses, t)
            return t
        }
        do {
            return try await task.value
        } catch {
            state.withLock { if $0.endpoint?.task == task { $0.endpoint = nil } }
            throw error
        }
    }

    /// One IPv4 and one IPv6 address to bind (the endpoint takes one socket per family): the first of each.
    static func bindable(_ addresses: [String]) -> [String] {
        var out: [String] = []
        if let v4 = addresses.first(where: { !$0.contains(":") }) { out.append(v4) }
        if let v6 = addresses.first(where: { $0.contains(":") }) { out.append(v6) }
        return out
    }

    /// The addresses of the interfaces `names` that reach beyond the link (no link-local, no loopback; a private one
    /// counts: a carrier often gives the phone one and translates it).
    static func interfaceAddresses(named names: Set<String>) -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard !names.isEmpty, getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [String] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, names.contains(String(cString: a.ifa_name)),
                  a.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            // a scoped address (`fe80::1%pdp_ip0`) is link-local
            guard !text.contains("%"), !isLinkOnly(text), !out.contains(text) else { continue }
            out.append(text)
        }
        return out
    }

    /// `ip` (no port) is link-local or loopback (or not an address): nothing beyond its own link is reached from it.
    static func isLinkOnly(_ ip: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            return n >> 24 == 127 || n >> 16 == 0xA9FE
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return true }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true }
        return b.dropLast().allSatisfy { $0 == 0 } && b[15] <= 1
    }

    /// `ip` (no port) is private, shared (100.64/10: a carrier's or an overlay network's), link-local, loopback or
    /// unique-local: a home network's or a private network's, not reached from the cellular one.
    static func isLocal(_ ip: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            return n >> 24 == 10 || n >> 24 == 127 || n >> 20 == 0xAC1 || n >> 16 == 0xC0A8 || n >> 16 == 0xA9FE
                || n >> 22 == 0x191
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return true }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        if b[0] & 0xFE == 0xFC || (b[0] == 0xFE && b[1] & 0xC0 == 0x80) { return true }
        return b.dropLast().allSatisfy { $0 == 0 } && b[15] <= 1
    }

    /// The `ip:port` (`[v6]:port`) addresses of `direct` the cellular road can reach: the public ones.
    static func reachable(_ direct: [String]) -> [String] {
        direct.filter { a in
            let host: Substring
            if a.hasPrefix("["), let end = a.firstIndex(of: "]") {
                host = a[a.index(after: a.startIndex)..<end]
            } else if let colon = a.lastIndex(of: ":") {
                host = a[..<colon]
            } else {
                return false
            }
            return !isLocal(String(host))
        }
    }
}
