import Foundation
import YoyoCore

/// What came of probing one candidate.
public enum ConnectProbe<Link: Sendable>: Sendable {
    /// It answered: what requests on it go through (a session, a base URL, a forwarder…). `as`: the candidate that
    /// answered, when the one probed stood for several (all of a computer's local addresses, say); default the one probed.
    case reached(Link, as: ConnectCandidate? = nil)
    /// It answered 401: the credential isn't (or no longer) known there.
    case unauthorized
    /// Nothing answered (in time, with the trusted certificate).
    case unreachable
}

/// Why a `YoyoConnector` asks its source for candidates.
public enum ConnectRefresh: Sendable, Equatable {
    /// A new race: what the source holds will do.
    case held
    /// What it held failed (nothing reached, a 401) or is about to expire, or none of it is usable here: ask anew.
    case stale
    /// A 401 on the way in use: a fresh credential.
    case unauthorized
    /// The way in use's credential expires soon (`ConnectSupply.expires`): renew it.
    case renew
}

/// The candidates a source gives.
public struct ConnectSupply: Sendable {
    /// The shortcuts (`lan` / `direct`); fallbacks are the `ConnectWays`'.
    public var candidates: [ConnectCandidate]
    /// Just asked for, not held from before: a race failing with them isn't asked again at once.
    public var fresh: Bool
    /// When their credential expires: renewed `ConnectPolicy.renewBefore` it while one of them is in use, and asked
    /// anew instead of raced when held that close to it.
    public var expires: Date?

    public init(candidates: [ConnectCandidate], fresh: Bool, expires: Date? = nil) {
        self.candidates = candidates
        self.fresh = fresh
        self.expires = expires
    }
}

/// A way a source has ready (`ConnectSource.ready`): the candidate, its link, and the supply it is of.
public struct ConnectReady<Link: Sendable>: Sendable {
    public var candidate: ConnectCandidate
    public var link: Link
    public var supply: ConnectSupply

    public init(candidate: ConnectCandidate, link: Link, supply: ConnectSupply) {
        self.candidate = candidate
        self.link = link
        self.supply = supply
    }
}

/// What a `YoyoConnector` does on the network, from its host.
public struct ConnectSource<Link: Sendable>: Sendable {
    /// The candidates now. nil: the computer has no other way (no more races this visit); a throw: couldn't ask now
    /// (tried again after `retryInterval`).
    public var candidates: @Sendable (_ why: ConnectRefresh) async throws -> ConnectSupply?
    /// Probes one candidate (a fallback too). Cancelled when another wins.
    public var probe: @Sendable (_ candidate: ConnectCandidate) async -> ConnectProbe<Link>
    /// A link no longer in use (a probe that won too late, a way left behind, the page closed).
    public var release: @Sendable (_ link: Link) -> Void
    /// Returns true when a link in use stopped working by itself (a connection's session ended: a uu Link one); the
    /// connector then leaves its way and races again. false at once: this link doesn't end by itself (requests on it
    /// fail instead). nil: none do.
    public var ended: (@Sendable (_ link: Link) async -> Bool)?
    /// A way that is there to take this moment, without asking or waiting (a session already up for what the source
    /// holds), or nil. Asked first whenever a race would start: taken, there is no race, and a stream opening in the
    /// same call goes on it — a race's steps each wait their turn on the main thread, which a page that is just being
    /// shown keeps busy. nil (the default): no such ways.
    public var ready: (@Sendable () -> ConnectReady<Link>?)?

    public init(candidates: @escaping @Sendable (_ why: ConnectRefresh) async throws -> ConnectSupply?,
                probe: @escaping @Sendable (_ candidate: ConnectCandidate) async -> ConnectProbe<Link>,
                release: @escaping @Sendable (_ link: Link) -> Void = { _ in },
                ended: (@Sendable (_ link: Link) async -> Bool)? = nil,
                ready: (@Sendable () -> ConnectReady<Link>?)? = nil) {
        self.candidates = candidates
        self.probe = probe
        self.release = release
        self.ended = ended
        self.ready = ready
    }
}

/// What a failed request on a shortcut means for the route.
public enum ConnectFailure: Sendable, Equatable {
    /// The computer's own answer (bad request, not the controller, no such display…): the other way would give it too,
    /// so the request isn't sent again and the way is kept.
    case answer
    /// 401 on the way: its credential isn't known (any more).
    case unauthorized
    /// The link or the server in front of it (no connection, a timeout, TLS, a 5xx…): back to the fallback.
    case link

    /// The default: another phone holding control, a `YoyoError` that isn't an HTTP status, and 400 / 403 / 404 / 409 /
    /// 413 are answers; `YoyoError.http(401, _)` is `.unauthorized` (`YoyoError.unauthorized` is the host's credential,
    /// passed on); anything else (other statuses, the transport's errors) is the link.
    public static func classify(_ error: Error) -> ConnectFailure {
        if error is ScreenControlledElsewhere { return .answer }
        guard let e = error as? YoyoError else { return .link }
        guard case .http(let code, _) = e else { return .answer }
        switch code {
        case 401: return .unauthorized
        case 400, 403, 404, 409, 413: return .answer
        default: return .link
        }
    }
}

/// How a `YoyoConnector` races and moves.
public struct ConnectPolicy: Sendable {
    /// Happy eyeballs: when each kind's probes start after a race begins, relative to the best kind present (so with
    /// no `lan` candidate the `direct` ones start at once). A `link` candidate starts 250 ms ahead of the others (they
    /// start only when it isn't reached by then; `linkGrace`).
    /// In seconds (`offsets` is the same as `Duration`s).
    public var offsetSeconds: [ConnectCandidate.Kind: TimeInterval] = [
        .link: -0.25, .lan: 0, .direct: 0.15, .relay: 0.3, .tunnel: 0.3,
    ]
    /// A `link` candidate reached within this long of its race's start still becomes the way when another one won
    /// meanwhile (the stream moves to it); later, it is let go and tried again after `retryInterval`. While it may
    /// still win, a stream about to open waits for it (`decisionWait`).
    /// In seconds (`linkGrace` is the same as a `Duration`).
    public var linkGraceSeconds: TimeInterval = 1.5
    /// A stream about to open while a race may give a better way waits this long for it (`YoyoRouting.decisionWait`).
    /// In seconds (`decisionWait` is the same as a `Duration`).
    public var decisionWaitSeconds: TimeInterval = 0.6
    /// A stream on a shortcut whose response hasn't come by then counts as failed there.
    /// In seconds (`openTimeout` is the same as a `Duration`).
    public var openTimeoutSeconds: TimeInterval = 3
    /// After a race that left a better way untried or unreached, or a failure on a shortcut, the next race waits this
    /// long; while on a worse way than the network allows, races run this often.
    /// In seconds (`retryInterval` is the same as a `Duration`).
    public var retryIntervalSeconds: TimeInterval = 30
    /// After a race that reached nothing (the source couldn't answer, or no candidate answered), the next one comes this
    /// long later, twice as long after each such race in a row, up to `retryInterval`: a page that missed its first try
    /// (a request that timed out on a busy network) tries again within a second instead of showing the fallback, or
    /// nothing, for `retryInterval`. A race that reaches a way starts it over.
    /// In seconds (`missRetry` is the same as a `Duration`).
    public var missRetrySeconds: TimeInterval = 1

    /// How long after `misses` races in a row that reached nothing the next one comes (`missRetry` doubling, up to
    /// `retryInterval`).
    public func retryDelay(afterMisses misses: Int) -> TimeInterval {
        guard misses > 0 else { return retryIntervalSeconds }
        let doubled = missRetrySeconds * pow(2, Double(min(misses - 1, 30)))
        return min(doubled, retryIntervalSeconds)
    }
    /// Acks lost in a row on a shortcut that make it fail.
    public var ackFailuresToLeave = 3
    /// A credential is renewed this long before it expires.
    /// In seconds (`renewBefore` is the same as a `Duration`).
    public var renewBeforeSeconds: TimeInterval = 10 * 60
    /// After a change of network path, the race waits this long for it to settle.
    /// In seconds (`pathSettle` is the same as a `Duration`).
    public var pathSettleSeconds: TimeInterval = 0.3
    /// A shortcut left behind keeps its link this long (a request may still be on it, e.g. a release of control).
    /// In seconds (`keepRetired` is the same as a `Duration`).
    public var keepRetiredSeconds: TimeInterval = 5
    /// What a failed request on a shortcut means.
    public var classify: @Sendable (Error) -> ConnectFailure = ConnectFailure.classify

    public init() {}
}

/// The policy's lengths of time as `Duration`s, as they were first given (iOS 16 and later; the stored values are the
/// `…Seconds` ones).
@available(iOS 16.0, macOS 13.0, *)
extension ConnectPolicy {
    public var offsets: [ConnectCandidate.Kind: Duration] {
        get { offsetSeconds.mapValues { .rounded(seconds: $0) } }
        set { offsetSeconds = newValue.mapValues(\.inSeconds) }
    }
    public var linkGrace: Duration {
        get { .rounded(seconds: linkGraceSeconds) }
        set { linkGraceSeconds = newValue.inSeconds }
    }
    public var decisionWait: Duration {
        get { .rounded(seconds: decisionWaitSeconds) }
        set { decisionWaitSeconds = newValue.inSeconds }
    }
    public var openTimeout: Duration {
        get { .rounded(seconds: openTimeoutSeconds) }
        set { openTimeoutSeconds = newValue.inSeconds }
    }
    public var missRetry: Duration {
        get { .rounded(seconds: missRetrySeconds) }
        set { missRetrySeconds = newValue.inSeconds }
    }
    public var retryInterval: Duration {
        get { .rounded(seconds: retryIntervalSeconds) }
        set { retryIntervalSeconds = newValue.inSeconds }
    }
    public var renewBefore: Duration {
        get { .rounded(seconds: renewBeforeSeconds) }
        set { renewBeforeSeconds = newValue.inSeconds }
    }
    public var pathSettle: Duration {
        get { .rounded(seconds: pathSettleSeconds) }
        set { pathSettleSeconds = newValue.inSeconds }
    }
    public var keepRetired: Duration {
        get { .rounded(seconds: keepRetiredSeconds) }
        set { keepRetiredSeconds = newValue.inSeconds }
    }
}

/// Racing candidates happy-eyeballs style: each kind starts at its offset, the first to be reached wins, the rest are
/// cancelled (and a link reached too late is released).
public enum ConnectRace {
    public enum Outcome<Link: Sendable>: Sendable {
        case reached(Link, ConnectCandidate)
        /// None reached, one answered 401.
        case unauthorized
        case unreachable
    }

    /// When each candidate starts: ordered by its kind's offset (then as given), relative to the earliest.
    public static func plan(_ candidates: [ConnectCandidate], offsetSeconds offsets: [ConnectCandidate.Kind: TimeInterval])
        -> [(candidate: ConnectCandidate, delay: TimeInterval)] {
        let start = candidates.map { offsets[$0.kind] ?? 0 }.min() ?? 0
        return candidates.enumerated()
            .sorted { (offsets[$0.element.kind] ?? 0, $0.offset) < (offsets[$1.element.kind] ?? 0, $1.offset) }
            .map { ($0.element, max((offsets[$0.element.kind] ?? 0) - start, 0)) }
    }

    /// `plan(_:offsetSeconds:)` with `Duration`s.
    @available(iOS 16.0, macOS 13.0, *)
    public static func plan(_ candidates: [ConnectCandidate], offsets: [ConnectCandidate.Kind: Duration])
        -> [(candidate: ConnectCandidate, delay: Duration)] {
        plan(candidates, offsetSeconds: offsets.mapValues(\.inSeconds)).map { ($0.candidate, .rounded(seconds: $0.delay)) }
    }

    /// The first of `candidates` to be reached. `sequential`: one after another in the plan's order (the next only
    /// when the one before failed) instead of the offsets. Returns as soon as one is reached (the others are cancelled,
    /// not waited for); cancelling the caller cancels them all.
    @available(iOS 16.0, macOS 13.0, *)
    public static func first<Link: Sendable>(_ candidates: [ConnectCandidate], offsets: [ConnectCandidate.Kind: Duration],
                                             sequential: Bool = false,
                                             probe: @escaping @Sendable (ConnectCandidate) async -> ConnectProbe<Link>,
                                             release: @escaping @Sendable (Link) -> Void) async -> Outcome<Link> {
        await first(candidates, offsetSeconds: offsets.mapValues(\.inSeconds), sequential: sequential, probe: probe, release: release)
    }

    /// `first(_:offsets:…)` with the offsets in seconds.
    public static func first<Link: Sendable>(_ candidates: [ConnectCandidate], offsetSeconds offsets: [ConnectCandidate.Kind: TimeInterval],
                                             sequential: Bool = false,
                                             probe: @escaping @Sendable (ConnectCandidate) async -> ConnectProbe<Link>,
                                             release: @escaping @Sendable (Link) -> Void) async -> Outcome<Link> {
        let plan = plan(candidates, offsetSeconds: offsets)
        guard !plan.isEmpty else { return .unreachable }
        if sequential {
            var unauthorized = false
            for (c, _) in plan {
                if Task.isCancelled { break }
                switch await probe(c) {
                case .reached(let link, let reached):
                    if Task.isCancelled {
                        release(link)
                        return .unreachable
                    }
                    return .reached(link, reached ?? c)
                case .unauthorized: unauthorized = true
                case .unreachable: break
                }
            }
            return unauthorized ? .unauthorized : .unreachable
        }
        let race = Race<Link>(count: plan.count, release: release)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Outcome<Link>, Never>) in
                race.wait(cont)
                for (c, delay) in plan {
                    race.add(Task {
                        if delay > 0 { try? await Task.sleep(seconds: delay) }
                        if Task.isCancelled {
                            race.finish(c, .unreachable)
                            return
                        }
                        race.finish(c, await probe(c))
                    })
                }
            }
        } onCancel: {
            race.cancel()
        }
    }

    /// One race's state, from any thread.
    private final class Race<Link: Sendable>: Sendable {
        private struct State {
            var cont: CheckedContinuation<Outcome<Link>, Never>?
            var tasks: [Task<Void, Never>] = []
            var pending: Int
            var unauthorized = false
            var done = false
            var outcome: Outcome<Link>?
        }

        private let state: Locked<State>
        private let release: @Sendable (Link) -> Void

        init(count: Int, release: @escaping @Sendable (Link) -> Void) {
            state = Locked(State(pending: count))
            self.release = release
        }

        func wait(_ cont: CheckedContinuation<Outcome<Link>, Never>) {
            let ready: Outcome<Link>? = state.withLock { s in
                if let o = s.outcome { return o }
                s.cont = cont
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }

        func add(_ task: Task<Void, Never>) {
            let done = state.withLock { s in
                if !s.done { s.tasks.append(task) }
                return s.done
            }
            if done { task.cancel() }
        }

        func finish(_ candidate: ConnectCandidate, _ probe: ConnectProbe<Link>) {
            let (cont, outcome, cancel, late): (CheckedContinuation<Outcome<Link>, Never>?, Outcome<Link>?, [Task<Void, Never>], Link?) =
                state.withLock { s in
                    s.pending -= 1
                    if s.done {
                        if case .reached(let link, _) = probe { return (nil, nil, [], link) }
                        return (nil, nil, [], nil)
                    }
                    var outcome: Outcome<Link>?
                    switch probe {
                    case .reached(let link, let reached): outcome = .reached(link, reached ?? candidate)
                    case .unauthorized: s.unauthorized = true
                    case .unreachable: break
                    }
                    if outcome == nil, s.pending == 0 { outcome = s.unauthorized ? .unauthorized : .unreachable }
                    guard let outcome else { return (nil, nil, [], nil) }
                    s.done = true
                    s.outcome = outcome
                    let tasks = s.tasks
                    s.tasks = []
                    let c = s.cont
                    s.cont = nil
                    return (c, outcome, tasks, nil)
                }
            if let late { release(late) }
            for t in cancel { t.cancel() }
            if let cont, let outcome { cont.resume(returning: outcome) }
        }

        func cancel() {
            let (cont, tasks): (CheckedContinuation<Outcome<Link>, Never>?, [Task<Void, Never>]) = state.withLock { s in
                guard !s.done else { return (nil, []) }
                s.done = true
                s.outcome = .unreachable
                let t = s.tasks
                s.tasks = []
                let c = s.cont
                s.cont = nil
                return (c, t)
            }
            for t in tasks { t.cancel() }
            cont?.resume(returning: .unreachable)
        }
    }
}
