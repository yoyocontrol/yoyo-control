import Foundation
import Network
import OSLog
import Security
import UIKit
import YoyoConnect
import YoyoCore
import YoyoLink

/// The phone's side of uu Link (docs/LINK.md「端点、地址、路径」): one client endpoint per process, its key in the
/// keychain (one per install), the network path told to it at every change, its log lines as `link[phone]:` lines, and
/// dialing a computer from its published binding (checked against the pinned fingerprint first) to a
/// `YoyoLinkConnection`. Any backend can use it: the binding and the credential (`hello.credential`) are its own.
public final class YoyoLinkClient: Sendable {
    public enum Failure: LocalizedError, Equatable {
        /// The binding isn't the pinned computer's (`SHA-256(key) ≠ fp`, or a bad signature): never dialed.
        case binding(String)
        /// The computer refused the credential (`denied`: unauthorized; or this install's key isn't the one the device
        /// token is bound to).
        case unauthorized(String)
        /// It said busy / rate-limited.
        case refused(String)
        /// It didn't answer (in time), or the session failed.
        case unreachable(String)

        /// The computer's own answer: any road to it would hear the same.
        var isRefusal: Bool {
            switch self {
            case .unauthorized, .refused: true
            case .binding, .unreachable: false
            }
        }

        public var errorDescription: String? {
            switch self {
            case .binding(let m): "link binding: \(m)"
            case .unauthorized(let m): "link unauthorized: \(m)"
            case .refused(let m): "link refused: \(m)"
            case .unreachable(let m): "link unreachable: \(m)"
            }
        }
    }

    /// The one of this process.
    public static let shared = YoyoLinkClient()

    /// The kit's setting: try uu Link before the other ways (`<namespace>Link`, default on; `-<namespace>Link NO` at
    /// launch turns it off). A host may show it as a switch.
    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: YoyoHost.key("Link")) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: YoyoHost.key("Link")) }
    }

    /// Every log line of the link (`link[phone]: …` stats every 10 s, sessions, paths), besides the system log.
    public static var logHandler: (@Sendable (String) -> Void)? {
        get { logs.withLock { $0 } }
        set { logs.withLock { $0 = newValue } }
    }
    private static let logs = Locked<(@Sendable (String) -> Void)?>(nil)
    static let log = Logger(subsystem: "ca.sarria.yoyocontrol", category: "link")

    private struct State {
        var endpoint: Task<LinkEndpoint, Error>?
        var monitor: NWPathMonitor?
        var iface: Iface?
        /// What the log last said about the phone's network (`networkLine`).
        var networkLine: String?
        /// The sessions dialed ahead (`dialAhead`) or kept beside the one in use (the road not taken), until a `dial`
        /// takes one or their time runs out.
        var ahead: Ahead?
        var aheadCount = 0
        /// The session the last `dial` handed out, while it lives: watched for its road giving out.
        var inUse: InUse?
        /// Why the session in use was left for the other road (`watch`), for the dial that follows: the computer and
        /// credential, the words, and when (`KitClock`).
        var left: (key: String, why: String, at: TimeInterval)?
        var watching = false
    }
    /// What a dial needs (kept: the same computer may be dialed on the other road later).
    private struct DialSpec: Sendable {
        let binding: ConnectLinkBinding
        let id: String
        let hints: [String]
        let credential: String
        let device: ScreenControlDevice?
        /// The computer and credential.
        var key: String { id + " " + credential }
    }
    /// One road of a dial: the session on its way, up, or failed.
    private final class RoadDial: @unchecked Sendable {
        let road: LinkRoad
        /// Dialed in standby: not the screen opened until it visits.
        let standby: Bool
        let started = KitClock.now
        private let result = Locked<Result<YoyoLinkConnection, Error>?>(nil)
        private let finished = Locked<TimeInterval?>(nil)
        private var task: Task<Void, Never>?

        init(road: LinkRoad, standby: Bool, signal: LinkSignal, dial: @escaping @Sendable () async throws -> YoyoLinkConnection) {
            self.road = road
            self.standby = standby
            let (result, finished) = (result, finished)
            task = Task {
                let r: Result<YoyoLinkConnection, Error>
                do { r = .success(try await dial()) } catch { r = .failure(error) }
                finished.withLock { $0 = KitClock.now }
                result.withLock { $0 = r }
                signal.fire()
            }
        }

        /// How long ago the dial came through (ms; nil: it hasn't).
        var upMs: Double? { finished.withLock { $0 }.map { (KitClock.now - $0) * 1000 } }

        /// The session, while it is up.
        var connection: YoyoLinkConnection? {
            if case .success(let c)? = result.withLock({ $0 }), !c.isClosed { return c }
            return nil
        }

        var failure: Error? {
            if case .failure(let e)? = result.withLock({ $0 }) { return e }
            return nil
        }

        var state: LinkRoadPolicy.State {
            switch result.withLock({ $0 }) {
            case nil: .dialing
            case .success(let c)?: c.isClosed ? .failed : .up(c.health)
            case .failure?: .failed
            }
        }

        var isDead: Bool { state == .failed }

        /// Ends the session, now or once its dial is through.
        func close() {
            let (task, result) = (task, result)
            Task {
                await task?.value
                if case .success(let c)? = result.withLock({ $0 }) { c.close() }
            }
        }
    }
    private struct Ahead {
        let spec: DialSpec
        var number: Int
        /// `KitClock`: unused past this, the sessions are closed.
        var expires: TimeInterval
        var main: RoadDial?
        var other: RoadDial?
        var roads: [RoadDial] { [main, other].compactMap { $0 } }
    }
    private struct InUse {
        let connection: YoyoLinkConnection
        let spec: DialSpec
        /// On the cellular road: when the main road was last dialed again (`KitClock`).
        var mainDialed: TimeInterval = 0
    }
    private let state = Locked(State())
    private let signal = LinkSignal()
    private let cellular = LinkCellularRoad()
    /// When a road counts as bad and how the choice between two goes (docs/LINK.md「另一条路」).
    public let roadPolicy = LinkRoadPolicy()

    init() {}

    /// The iroh relays this endpoint uses (docs/LINK.md「中继」): the road to a computer when no direct path works, and what
    /// hole punching goes through; a computer's own relays (its binding) are dialed too, but only when this endpoint uses
    /// relays at all. None by default (no relay is built in); a host sets its own before the first `endpoint()`;
    /// `YOYO_LINK_RELAYS` (comma list, `off` = none) overrides for tests. A `?token=` on one is that relay's access token,
    /// not part of its address.
    public static var relays: [String] {
        get { relayList.withLock { $0 } }
        set { relayList.withLock { $0 = newValue } }
    }
    private static let relayList = Locked<[String]>([])

    /// The endpoint, bound on first use (UDP on any port; no router mapping; `relays` as its relays).
    public func endpoint() async throws -> LinkEndpoint {
        let task = state.withLock { s -> Task<LinkEndpoint, Error> in
            if let t = s.endpoint { return t }
            let t = Task { () throws -> LinkEndpoint in
                Self.installLog()
                let key = LinkClientKey.load()
                // `YOYO_LINK_BIND=::1` (tests): only these local addresses, e.g. behind netem on one Mac (docs/LINK.md「测试工具」)
                let env = ProcessInfo.processInfo.environment
                let bind = (env["YOYO_LINK_BIND"] ?? "").split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let relays = env["YOYO_LINK_RELAYS"].map { r in
                    r == "off" ? [] : r.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                } ?? Self.relays
                return try await bindEndpoint(config: EndpointConfig(role: .client, secretKey: key, port: 0, relays: relays,
                                                                     portmapper: false, guard: nil, bindIps: bind))
            }
            s.endpoint = t
            return t
        }
        do {
            let endpoint = try await task.value
            watchPath(endpoint)
            watchCellular()
            return endpoint
        } catch {
            // a later call tries again
            state.withLock { if $0.endpoint == task { $0.endpoint = nil } }
            throw error
        }
    }

    /// This install's uu Link id: hex of its client key's public key, which a computer binds this phone's token to
    /// (docs/LINK.md「身份与信任」). nil only if the key can't be read.
    public static var linkId: String? { try? linkPublicKey(secretKey: LinkClientKey.load()) }

    /// The interface the phone's traffic goes out on now (nil: not known yet).
    public var iface: Iface? { state.withLock { $0.iface } }

    /// Dials the computer of `binding`, which must be the one pinned as `fingerprint` (`Failure.binding` otherwise, and
    /// nothing is sent). `hints`: more of its addresses (`ip:port`: the pairing link's, Bonjour's) next to the binding's
    /// own; `credential`: what `hello` carries (opaque: `Bearer <token>` for a paired phone, `Pair <code>` to pair);
    /// `device`: who `hello` says this phone is (nil: `ScreenControlDevice.current`). Returns once `welcome` came.
    @available(iOS 16.0, macOS 13.0, *)
    public func dial(_ binding: ConnectLinkBinding, fingerprint: String, hints: [String] = [], credential: String,
                     device: ScreenControlDevice? = nil, timeout: Duration) async throws -> YoyoLinkConnection {
        try await dial(binding, fingerprint: fingerprint, hints: hints, credential: credential, device: device,
                       timeoutSeconds: timeout.inSeconds)
    }

    /// `timeoutSeconds`: how long the dial may take (the same as `timeout`, a `Duration`). A session dialed ahead for the
    /// same computer and credential (`dialAhead`) is taken instead, once it is up (it hears `visit`). With two roads
    /// (docs/LINK.md「另一条路」) the session is the one on the main road unless that road doesn't answer and the
    /// cellular one does; the other waits on beside it.
    public func dial(_ binding: ConnectLinkBinding, fingerprint: String, hints: [String] = [], credential: String,
                     device: ScreenControlDevice? = nil, timeoutSeconds: TimeInterval = 6) async throws -> YoyoLinkConnection {
        let id: String
        do {
            id = try binding.verified(fingerprint: fingerprint)
        } catch {
            let message = Self.describe(error)
            Self.emit("link[phone]: binding refused for \(fingerprint.prefix(15))…: \(message)", level: .error)
            throw Failure.binding(message)
        }
        let spec = DialSpec(binding: binding, id: id, hints: hints, credential: credential, device: device)
        let began = KitClock.now
        let policy = roadPolicy
        var (main, other, expires, ahead) = takeRoads(spec, timeoutSeconds: timeoutSeconds)
        while true {
            let generation = signal.generation
            // the main road can't be taken at once (dialing, dead, not answering) and the other was never dialed: now
            if other == nil, !(main?.state).isUsable(policy), otherRoadWanted(spec), Self.takesStandby(spec.id) {
                other = roadDial(spec, road: .cellular, standby: true, timeoutSeconds: 6)
            }
            let (m, o) = (main?.state ?? .none, other?.state ?? .none)
            switch policy.choose(main: m, other: o, waitedMs: (KitClock.now - began) * 1000, otherUpMs: other?.upMs ?? 0) {
            case .main:
                // (a road that ended this very moment: looked at again)
                if let main, let c = use(main, beside: other, spec: spec, expires: expires, ahead: ahead, why: left(spec)) { return c }
            case .other:
                if let other, let c = use(other, beside: main, spec: spec, expires: expires, ahead: ahead,
                                          why: left(spec) ?? Self.why(main: m, since: began)) { return c }
            case .fail:
                let failure = main?.failure ?? other?.failure
                // what was dialed ahead didn't hold: dialed now, once
                if ahead {
                    (main, other, expires, ahead) = freshRoads(spec, timeoutSeconds: timeoutSeconds)
                    continue
                }
                throw failure as? Failure ?? Failure.unreachable(failure.map(Self.describe) ?? "no road")
            case .wait:
                // a refusal is the computer's own answer: the other road would hear the same
                if let f = main?.failure as? Failure, f.isRefusal {
                    other?.close()
                    throw f
                }
                await signal.wait(after: generation, seconds: 0.02)
            }
        }
    }

    /// The session dialed ahead for this computer and credential (`dialAhead`), when a road of it can be taken this
    /// moment: what `dial` would hand out without waiting. nil otherwise — nothing is dialed and what waits stays as it
    /// is (`dial` then). For a caller that can't wait a turn of its executor: a page that opens on a busy main thread
    /// takes the session in the call that shows it (docs/LINK.md「提前拨号」).
    public func takeReady(_ binding: ConnectLinkBinding, fingerprint: String, hints: [String] = [], credential: String,
                          device: ScreenControlDevice? = nil) -> YoyoLinkConnection? {
        guard let id = try? binding.verified(fingerprint: fingerprint) else { return nil }
        let spec = DialSpec(binding: binding, id: id, hints: hints, credential: credential, device: device)
        let policy = roadPolicy
        let taken = state.withLock { s -> (Ahead, LinkRoadPolicy.State, Bool)? in
            guard let a = s.ahead, a.spec.key == spec.key else { return nil }
            let (m, o) = (a.main?.state ?? .none, a.other?.state ?? .none)
            // (`choose` gives a road only when that road is up)
            switch policy.choose(main: m, other: o, waitedMs: 0, otherUpMs: a.other?.upMs ?? 0) {
            case .main: s.ahead = nil; return (a, m, true)
            case .other: s.ahead = nil; return (a, m, false)
            case .wait, .fail: return nil
            }
        }
        guard let (a, m, onMain) = taken else { return nil }
        let (chosen, beside) = onMain ? (a.main, a.other) : (a.other, a.main)
        let why = left(spec) ?? (onMain ? nil : Self.why(main: m, since: KitClock.now))
        if let chosen, let c = use(chosen, beside: beside, spec: spec, expires: a.expires, ahead: true, why: why) { return c }
        // it ended this very moment: what is left of it waits on for `dial`
        let live = a.roads.filter { !$0.isDead }
        if !live.isEmpty {
            state.withLock { s in
                guard s.ahead == nil else { return }
                s.ahead = Ahead(spec: a.spec, number: a.number, expires: a.expires,
                                main: live.first { $0.road == .main }, other: live.first { $0.road == .cellular })
            }
        }
        return nil
    }

    /// The road of the session the last `dial` handed out, while it lives (logs, tests).
    public var roadInUse: LinkRoad? {
        state.withLock { s in s.inUse.flatMap { $0.connection.isClosed ? nil : $0.connection.road } }
    }

    // MARK: Two roads

    /// The cellular road could carry a session to this computer now: Wi-Fi is the default route, the cellular network
    /// is up beside it, and the computer has a public address.
    private func otherRoadWanted(_ spec: DialSpec) -> Bool {
        guard !cellular.addresses.isEmpty else { return false }
        if !LinkCellularRoad.testAddresses.isEmpty { return true }
        guard state.withLock({ $0.iface }) == .wifi else { return false }
        return !LinkCellularRoad.reachable(spec.binding.direct + spec.hints).isEmpty
    }

    private func roadDial(_ spec: DialSpec, road: LinkRoad, standby: Bool, timeoutSeconds: TimeInterval) -> RoadDial {
        RoadDial(road: road, standby: standby, signal: signal) { [self] in
            try await connect(spec, road: road, standby: standby, timeoutSeconds: timeoutSeconds)
        }
    }

    /// The roads of a dial: the ones dialed ahead for this computer and credential while any of them lives, else dialed
    /// now.
    private func takeRoads(_ spec: DialSpec, timeoutSeconds: TimeInterval) -> (RoadDial?, RoadDial?, TimeInterval, Bool) {
        let taken = state.withLock { s -> Ahead? in
            guard let a = s.ahead, a.spec.key == spec.key else { return nil }
            s.ahead = nil
            return a
        }
        if let taken {
            let live = taken.roads.filter { !$0.isDead }
            if !live.isEmpty {
                return (live.first { $0.road == .main }, live.first { $0.road == .cellular }, taken.expires, true)
            }
        }
        return freshRoads(spec, timeoutSeconds: timeoutSeconds)
    }

    /// Dialed now: the main road as the session it is, the cellular one (when there is one) in standby beside it.
    private func freshRoads(_ spec: DialSpec, timeoutSeconds: TimeInterval) -> (RoadDial?, RoadDial?, TimeInterval, Bool) {
        let both = otherRoadWanted(spec) && Self.takesStandby(spec.id)
        return (roadDial(spec, road: .main, standby: false, timeoutSeconds: timeoutSeconds),
                both ? roadDial(spec, road: .cellular, standby: true, timeoutSeconds: 6) : nil,
                KitClock.now + roadPolicy.spareSeconds, false)
    }

    /// `chosen` is the session of this dial; the road beside it waits on (a standby one) for when this one gives out.
    private func use(_ chosen: RoadDial, beside: RoadDial?, spec: DialSpec, expires: TimeInterval, ahead: Bool,
                     why: String?) -> YoyoLinkConnection? {
        guard let connection = chosen.connection else { return nil }
        if connection.dialedStandby { connection.visit() }
        if ahead {
            Self.emit("link[phone]: took the session dialed ahead \(Self.ms(since: chosen.started)) ms before (\(connection.pathLabel)"
                      + (connection.road == .cellular ? ", cellular road" : "") + ")")
        }
        if let why {
            Self.emit("link[phone]: on the \(connection.road.rawValue) road: \(why)")
            connection.say(road: why)
        }
        var spare = beside.flatMap { $0.isDead ? nil : $0 }
        // a main road dialed as a session of its own (not standby) and not used would count as someone watching
        if let s = spare, !s.standby {
            s.close()
            spare = nil
        }
        let replaced = state.withLock { s -> Ahead? in
            s.inUse = InUse(connection: connection, spec: spec)
            guard let spare else { return nil }
            let old = s.ahead
            s.aheadCount += 1
            s.ahead = Ahead(spec: spec, number: s.aheadCount, expires: max(expires, KitClock.now + roadPolicy.spareSeconds),
                            main: spare.road == .main ? spare : nil, other: spare.road == .cellular ? spare : nil)
            return old
        }
        if let replaced { Self.close(replaced, why: "replaced") }
        ensureWatch()
        return connection
    }

    /// Why the session before this dial was left for the other road, when that was a moment ago (once).
    private func left(_ spec: DialSpec) -> String? {
        state.withLock { s -> String? in
            guard let l = s.left, l.key == spec.key else { return nil }
            s.left = nil
            return KitClock.now - l.at < 5 ? l.why : nil
        }
    }

    /// Why the main road was passed over, in the log's words.
    private static func why(main: LinkRoadPolicy.State, since began: TimeInterval) -> String {
        switch main {
        case .up(let h):
            if let w = h.waitingMs { return String(format: "the main road doesn't answer (a ping waits %.0f ms)", w) }
            return String(format: "the main road is slow (a ping took %.0f ms)", h.rttMs ?? 0)
        case .dialing: return "the main road was still dialing after \(ms(since: began)) ms"
        case .none, .failed: return "the main road is gone"
        }
    }

    private func ensureWatch() {
        guard state.withLock({ s -> Bool in
            if s.watching { return false }
            s.watching = true
            return true
        }) else { return }
        // (not a background priority: a stall is noticed by this loop)
        Task.detached(priority: .userInitiated) { [self] in
            while tick() { try? await Task.sleep(seconds: 0.05) }
        }
    }

    /// Every 50 ms while a session waits or is in use: what waited too long is closed, the roads are pinged, and the
    /// session in use is moved off a road that gave out. false: nothing is left to watch.
    private func tick() -> Bool {
        let now = KitClock.now
        let policy = roadPolicy
        let (ahead, inUse, expired, watching) = state.withLock { s -> (Ahead?, InUse?, Ahead?, Bool) in
            if let u = s.inUse, u.connection.isClosed { s.inUse = nil }
            var expired: Ahead?
            // on the cellular road the main one that waits is where the session goes back to: kept while it is in use
            if let a = s.ahead, now >= a.expires, !(s.inUse?.connection.road == .cellular && s.inUse?.spec.key == a.spec.key) {
                expired = a
                s.ahead = nil
            }
            if s.ahead == nil, s.inUse == nil { s.watching = false }
            return (s.ahead, s.inUse, expired, s.watching)
        }
        if let expired { Self.close(expired, why: "not used") }
        guard watching else { return false }
        let both = !cellular.addresses.isEmpty && (iface == .wifi || !LinkCellularRoad.testAddresses.isEmpty)
        func pulse(_ c: YoyoLinkConnection?, every interval: TimeInterval) {
            guard let c, both || c.road == .cellular, now - (c.lastPing ?? 0) >= interval else { return }
            c.ping()
        }
        for road in ahead?.roads ?? [] { pulse(road.connection, every: policy.standbyPulse) }
        pulse(inUse?.connection, every: policy.usePulse)
        if let inUse, both { watch(inUse, beside: ahead.flatMap { $0.spec.key == inUse.spec.key ? $0 : nil }, now: now) }
        return true
    }

    /// The session in use and the road beside it: off the main road when it stalls and the cellular one answers, back
    /// to it once it answers steadily again. Leaving is closing the session: whoever holds it dials again (a connector
    /// does at once) and gets the road that waits.
    private func watch(_ inUse: InUse, beside ahead: Ahead?, now: TimeInterval) {
        let policy = roadPolicy
        let health = inUse.connection.health
        switch inUse.connection.road {
        case .main:
            guard health.answers, let waiting = health.waitingMs, otherRoadWanted(inUse.spec) else { return }
            guard let spare = ahead?.other, !spare.isDead else {
                // the first sign: the other road is dialed, to be there if the stall is real
                if waiting >= policy.suspectMs { addRoad(.cellular, for: inUse.spec) }
                return
            }
            guard waiting >= policy.stallMs, case .up(let o) = spare.state, policy.verdict(o) == .good else { return }
            leave(inUse, why: String(format: "the main road stalled (a ping waits %.0f ms; cellular rtt %.0f ms)", waiting, o.rttMs ?? 0))
        case .cellular:
            guard let spare = ahead?.main, !spare.isDead else {
                guard now - inUse.mainDialed >= policy.mainRetry else { return }
                state.withLock { s in if s.inUse?.connection === inUse.connection { s.inUse?.mainDialed = now } }
                addRoad(.main, for: inUse.spec)
                return
            }
            guard case .up(let m) = spare.state, m.streak >= policy.steadyStreak, policy.verdict(m) == .good else { return }
            leave(inUse, why: String(format: "the main road answers again (%d in a row, last %.0f ms)", m.streak, m.rttMs ?? 0))
        }
    }

    /// Leaves the session in use for the road that waits: closed, so that whoever holds it dials again.
    private func leave(_ inUse: InUse, why: String) {
        Self.emit("link[phone]: leaving the \(inUse.connection.road.rawValue) road: \(why)")
        state.withLock { s in
            s.left = (inUse.spec.key, why, KitClock.now)
            if s.inUse?.connection === inUse.connection { s.inUse = nil }
        }
        inUse.connection.close()
    }

    /// Dials `road` in standby beside the session in use (kept with what waits for `spec`).
    private func addRoad(_ road: LinkRoad, for spec: DialSpec) {
        guard Self.takesStandby(spec.id) else { return }
        let replaced = state.withLock { s -> Ahead? in
            var old: Ahead?
            var a: Ahead
            if let have = s.ahead, have.spec.key == spec.key {
                a = have
            } else {
                old = s.ahead
                s.aheadCount += 1
                a = Ahead(spec: spec, number: s.aheadCount, expires: KitClock.now + roadPolicy.spareSeconds)
            }
            switch road {
            case .main: if a.main.map(\.isDead) ?? true { a.main = roadDial(spec, road: .main, standby: true, timeoutSeconds: 6) }
            case .cellular: if a.other.map(\.isDead) ?? true { a.other = roadDial(spec, road: .cellular, standby: true, timeoutSeconds: 6) }
            }
            a.expires = max(a.expires, KitClock.now + roadPolicy.spareSeconds)
            s.ahead = a
            return old
        }
        if let replaced { Self.close(replaced, why: "replaced") }
    }

    /// The phone's networks changed: what waits gets the cellular road when it is there now, and a road that died is
    /// dialed again.
    private func roadsChanged() {
        state.withLock { s in
            guard var a = s.ahead, KitClock.now < a.expires else { return }
            // the main road is missing on purpose beside a session that is on it
            let mainInUse = s.inUse.map { $0.spec.key == a.spec.key && $0.connection.road == .main && !$0.connection.isClosed } ?? false
            if !mainInUse, a.main.map(\.isDead) ?? true { a.main = roadDial(a.spec, road: .main, standby: true, timeoutSeconds: 6) }
            let cellularInUse = s.inUse.map { $0.spec.key == a.spec.key && $0.connection.road == .cellular && !$0.connection.isClosed } ?? false
            if !cellularInUse, a.other.map(\.isDead) ?? true, otherRoadWantedLocked(a.spec, iface: s.iface) {
                a.other = roadDial(a.spec, road: .cellular, standby: true, timeoutSeconds: 6)
            }
            s.ahead = a
        }
    }

    /// `otherRoadWanted` for a caller that holds the state's lock.
    private func otherRoadWantedLocked(_ spec: DialSpec, iface: Iface?) -> Bool {
        guard !cellular.addresses.isEmpty else { return false }
        if !LinkCellularRoad.testAddresses.isEmpty { return true }
        return iface == .wifi && !LinkCellularRoad.reachable(spec.binding.direct + spec.hints).isEmpty
    }

    // MARK: Dialing ahead

    /// Dials ahead of time (docs/LINK.md「提前拨号」), for when a page that will `dial` this computer is likely soon (the
    /// app came to the front): the session opens now in standby — the computer starts nothing for it and doesn't count it
    /// as its screen being watched — and the next `dial` of the same computer with the same credential within
    /// `keepSeconds` takes it (it hears `visit` then): the dial's handshakes (a round trip or more, a cellular radio
    /// waking up) are behind it by then. Only to a computer whose last welcome said it takes such sessions
    /// (`takesStandby`); otherwise, or with a binding that isn't the pinned one, nothing happens. One dialed ahead before
    /// for the same computer and credential is kept (its time starts again; a road of it that died is dialed again);
    /// another one is closed. Unused, it closes after `keepSeconds`; `cancelAhead()` closes it sooner (the app went to
    /// the background). On Wi-Fi with the cellular network beside it, a second session is dialed over the cellular
    /// road (docs/LINK.md「另一条路」).
    public func dialAhead(_ binding: ConnectLinkBinding, fingerprint: String, hints: [String] = [], credential: String,
                          device: ScreenControlDevice? = nil, keepSeconds: TimeInterval = 60) {
        guard let id = try? binding.verified(fingerprint: fingerprint), Self.takesStandby(id) else { return }
        let spec = DialSpec(binding: binding, id: id, hints: hints, credential: credential, device: device)
        let replaced = state.withLock { s -> Ahead? in
            s.aheadCount += 1
            let expires = KitClock.now + max(keepSeconds, 0)
            let both = otherRoadWantedLocked(spec, iface: s.iface)
            var old: Ahead?
            var a: Ahead
            if let have = s.ahead, have.spec.key == spec.key {
                a = have
                a.number = s.aheadCount
                a.expires = expires
            } else {
                old = s.ahead
                a = Ahead(spec: spec, number: s.aheadCount, expires: expires)
            }
            if a.main.map(\.isDead) ?? true { a.main = roadDial(spec, road: .main, standby: true, timeoutSeconds: 6) }
            if both, a.other.map(\.isDead) ?? true { a.other = roadDial(spec, road: .cellular, standby: true, timeoutSeconds: 6) }
            s.ahead = a
            return old
        }
        if let replaced { Self.close(replaced, why: "replaced") }
        ensureWatch()
    }

    /// Closes the sessions dialed ahead, if any.
    public func cancelAhead() {
        if let a = state.withLock({ s -> Ahead? in defer { s.ahead = nil }; return s.ahead }) { Self.close(a, why: "not used") }
    }

    /// Whether a session is dialed ahead now (up or on its way; tests, logs).
    public var hasAhead: Bool { state.withLock { $0.ahead != nil } }

    /// The computers (endpoint ids) whose last welcome listed `standby` (kept across launches, the newest 16): only
    /// these are dialed ahead; every dial notes its answer.
    public static func takesStandby(_ id: String) -> Bool { standbyIds().contains(id) }

    static func noteStandby(_ id: String, _ takes: Bool) {
        var ids = standbyIds().filter { $0 != id }
        if takes { ids.append(id) }
        UserDefaults.standard.set(Array(ids.suffix(16)), forKey: YoyoHost.key("LinkStandby"))
    }

    private static func standbyIds() -> [String] {
        UserDefaults.standard.stringArray(forKey: YoyoHost.key("LinkStandby")) ?? []
    }

    private static func close(_ a: Ahead, why: String) {
        for road in a.roads {
            if let c = road.connection {
                emit("link[phone]: closing the session dialed ahead \(ms(since: road.started)) ms before"
                     + (c.road == .cellular ? " on the cellular road" : "") + " (\(why))")
            }
            road.close()
        }
    }

    /// Dials the computer of `spec` (verified) on `road`. `standby`: dialed ahead (`hello.features` says so).
    private func connect(_ spec: DialSpec, road: LinkRoad, standby: Bool, timeoutSeconds: TimeInterval) async throws -> YoyoLinkConnection {
        var direct: [String] = []
        for a in spec.binding.direct + spec.hints where !direct.contains(a) { direct.append(a) }
        var relays = spec.binding.relays
        let endpoint: LinkEndpoint
        do {
            switch road {
            case .main:
                endpoint = try await self.endpoint()
            case .cellular:
                // only what the cellular network reaches, and no relay (LinkCellularRoad)
                if LinkCellularRoad.testAddresses.isEmpty { direct = LinkCellularRoad.reachable(direct) }
                relays = []
                guard !direct.isEmpty else { throw Failure.unreachable("no public address for the cellular road") }
                endpoint = try await cellular.endpoint(key: { LinkClientKey.load() })
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.unreachable(Self.describe(error))
        }
        let device = spec.device ?? ScreenControlDevice.current
        let info = Bundle.main.infoDictionary
        let hello = Hello(credential: spec.credential,
                          device: DeviceInfo(id: device.id, name: device.name ?? Self.deviceName),
                          app: AppInfo(name: info?["CFBundleName"] as? String ?? "app",
                                       version: info?["CFBundleShortVersionString"] as? String ?? "0"),
                          features: YoyoLinkConnection.features + (standby ? [YoyoLinkConnection.standbyFeature] : []))
        let target = DialTarget(id: spec.id, relays: relays, direct: direct)
        let started = KitClock.now
        let on = road == .cellular ? " on the cellular road" : ""
        do {
            let session = try await endpoint.dial(target: target, hello: hello,
                                                  connectTimeoutMs: UInt64(max(timeoutSeconds.rounded(.down) * 1000, 500)))
            let connection = YoyoLinkConnection(session: session, road: road, standby: standby)
            connection.steadyMs = roadPolicy.steadyMs
            connection.onPong = { [signal] in signal.fire() }
            Self.noteStandby(spec.id, connection.serverHas(YoyoLinkConnection.standbyFeature))
            Self.emit("link[phone]: \(standby ? "dialed ahead" : "connected")\(on) in \(Self.ms(since: started)) ms, \(connection.pathLabel) "
                      + "\(session.path().remote ?? "?") (\(direct.count) hints)")
            return connection
        } catch let LinkError.Denied(code, message) {
            Self.emit("link[phone]: denied\(on) \(code): \(message)", level: .error)
            throw code == .unauthorized ? Failure.unauthorized(message) : Failure.refused(message)
        } catch {
            let message = Self.describe(error)
            Self.emit("link[phone]: dial\(on) failed after \(Self.ms(since: started)) ms: \(message)")
            throw Failure.unreachable(message)
        }
    }

    // MARK: The network path

    private func watchPath(_ endpoint: LinkEndpoint) {
        let monitor = state.withLock { s -> NWPathMonitor? in
            guard s.monitor == nil else { return nil }
            let m = NWPathMonitor()
            s.monitor = m
            return m
        }
        guard let monitor else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let iface = Self.iface(of: path)
            let line = Self.networkLine(satisfied: path.status == .satisfied, iface: iface,
                                        interfaces: path.availableInterfaces.map(\.name), ipv4: path.supportsIPv4,
                                        ipv6: path.supportsIPv6, expensive: path.isExpensive, constrained: path.isConstrained)
            let new = self?.state.withLock { s -> Bool in
                s.iface = iface
                defer { s.networkLine = line }
                return s.networkLine != line
            }
            if new == true { Self.emit(line) }
            Task { await endpoint.networkChanged(iface: iface) }
            self?.roadsChanged()
        }
        monitor.start(queue: DispatchQueue(label: "ca.sarria.yoyocontrol.link-path", qos: .utility))
    }

    /// The cellular interface beside the Wi-Fi (LinkCellularRoad): watched from the first endpoint on.
    private func watchCellular() {
        cellular.onChange = { [weak self] in self?.roadsChanged() }
        cellular.start()
    }

    /// The phone's network as iOS sees it, for the log: beside the core's `link path: …` lines it says whether a break
    /// came with a change of network (docs/LINK.md「直连不通时换路」). Interface names, no addresses.
    static func networkLine(satisfied: Bool, iface: Iface?, interfaces: [String], ipv4: Bool, ipv6: Bool,
                            expensive: Bool, constrained: Bool) -> String {
        guard satisfied else { return "link[phone]: network: none" }
        let name = switch iface {
        case .wifi: "wifi"
        case .cellular: "cellular"
        case .wired: "wired"
        case .other, nil: "other"
        }
        var words = [name, interfaces.joined(separator: "+")]
        if ipv4 { words.append("ipv4") }
        if ipv6 { words.append("ipv6") }
        if expensive { words.append("expensive") }
        if constrained { words.append("low data mode") }
        return "link[phone]: network: " + words.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func iface(of path: NWPath) -> Iface? {
        guard path.status == .satisfied else { return nil }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .other
    }

    // MARK: Logs

    private static let logInstalled = Locked(false)

    /// The core's lines (`link: …` are this phone's stats: `link[phone]: …`, as the server logs the ones it gets).
    static func installLog() {
        guard logInstalled.withLock({ s -> Bool in defer { s = true }; return !s }) else { return }
        LinkLog.setHandler { level, message in
            let line = message.hasPrefix("link: ") ? "link[phone]: " + message.dropFirst("link: ".count) : message
            emit(line, level: level)
        }
    }

    static func emit(_ line: String, level: LogLevel = .info) {
        switch level {
        case .error: log.error("\(line, privacy: .public)")
        case .warn: log.warning("\(line, privacy: .public)")
        case .debug: log.debug("\(line, privacy: .public)")
        case .info: log.info("\(line, privacy: .public)")
        }
        logHandler?(line)
    }

    static func ms(since start: TimeInterval) -> Int { KitClock.ms(since: start) }

    /// A link error in a few words (the core's own message).
    public static func describe(_ error: Error) -> String {
        guard let e = error as? LinkError else { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
        switch e {
        case .InvalidArgument(let m), .Bind(let m), .Connect(let m), .Timeout(let m), .Protocol(let m), .Closed(let m),
             .Binding(let m), .Datagram(let m), .Io(let m), .Media(let m), .Internal(let m):
            return m
        case let .Denied(code, m):
            return "\(code): \(m)"
        }
    }

    private static var deviceName: String {
        MainActor.assumeIsolatedIfMain { UIDevice.current.name } ?? "iPhone"
    }
}

extension ConnectLinkBinding {
    /// The endpoint id it vouches for, when its identity key is the pinned one (`SHA-256(key) == fingerprint`) and the
    /// signature over the link key holds; throws otherwise (a hard failure: don't dial).
    public func verified(fingerprint: String) throws -> String {
        try verifyBinding(binding: Binding(id: id, key: key, sig: sig), fingerprint: fingerprint)
    }
}

extension MainActor {
    /// `body` when on the main thread, else nil.
    static func assumeIsolatedIfMain<T: Sendable>(_ body: @MainActor () -> T) -> T? {
        Thread.isMainThread ? MainActor.assumeIsolated(body) : nil
    }
}

/// This install's link key: 32 random bytes in the keychain (this device only, not synced), made on first use. When the
/// keychain can't be used (a test runner without one), a key for this process.
enum LinkClientKey {
    static var account: String { YoyoHost.key("LinkClientKey") }
    static let service = "YoyoLink"
    private static let fallback = Locked<Data?>(nil)

    static func load() -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data, data.count == 32 {
            return data
        }
        if let key = fallback.withLock({ $0 }) { return key }
        let key = generateLinkKey()
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess {
            YoyoLinkClient.emit("link[phone]: keychain unavailable (\(status)): a key for this process only", level: .warn)
            fallback.withLock { $0 = key }
        }
        return key
    }
}

private extension Optional where Wrapped == LinkRoadPolicy.State {
    /// A road a session can go on this moment: up, and nothing known against it.
    func isUsable(_ policy: LinkRoadPolicy) -> Bool {
        if case .up(let h)? = self { return policy.verdict(h) != .bad }
        return false
    }
}
