import Foundation

/// Whether the link under the picture still answers (docs/PROTOCOL.md「连接状态」「链路停住」), from how long the computer
/// has left it unanswered (`YoyoScreenLink.unansweredMs`): never from the pictures, which a still screen doesn't send.
/// The session looks every `tick` and asks the computer for a sign of life every `askEvery`; so a round trip of 0.3 s
/// (or a steady one of 1 s: the answers to earlier asks keep coming) is no silence. Pure: the times come with the calls.
///
/// - Silent for `quietAfter`: `quiet`. Nothing is said yet, but input is kept here rather than handed to the link
///   (`ScreenInputQueue`): once the link has it, it can't be taken back.
/// - Silent for `stallAfter`: `stalled`. The page says the picture may be old, and input isn't sent.
/// - The hint (`stalled`) goes once the link has answered steadily for `clearAfter`, or with a new picture: a link that
///   lets one packet through now and then doesn't make it blink.
@available(iOS 26.0, *)
struct ScreenLinkWatch: Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Road: Sendable, Equatable { case open, quiet, stalled }

    static let tick: Duration = .milliseconds(100)
    static let askEvery: Duration = .milliseconds(200)
    /// While stalled (what is asked then waits in the link and goes out as it comes back).
    static let askEveryStalled: Duration = .milliseconds(500)
    static let quietAfter: Duration = .milliseconds(500)
    static let stallAfter: Duration = .milliseconds(1000)
    /// Longer than `quietAfter`: only an answered ask gets the hint away.
    static let clearAfter: Duration = .milliseconds(600)
    /// Looks further apart than this (the app was suspended, the main thread held up): the silence between them says
    /// nothing, it counts from the later one.
    static let maxGap: Duration = .milliseconds(500)

    /// The hint shows.
    private(set) var stalled = false
    /// How many times it stalled (an action that waited for the computer compares it: did it stall meanwhile?).
    private(set) var stalls = 0
    private var silence: Duration = .zero
    /// Looked at without a gap since.
    private var since: Instant?
    private var last: Instant?
    private var asked: Instant?
    private var answeringSince: Instant?

    init() {}

    /// Time to ask the computer again (and it counts as asked).
    mutating func shouldAsk(at now: Instant) -> Bool {
        if let asked, now - asked < (stalled ? Self.askEveryStalled : Self.askEvery) { return false }
        asked = now
        return true
    }

    /// What the link says now (nil: it can't say, nothing is ever stalled).
    mutating func observe(unansweredMs: Double?, at now: Instant) {
        if let last, now - last > Self.maxGap { since = now }
        let start = since ?? now
        since = start
        last = now
        guard let unansweredMs else {
            silence = .zero
            stalled = false
            return
        }
        silence = min(.milliseconds(Int64(min(max(unansweredMs, 0), 1e9))), now - start)
        if silence >= Self.stallAfter {
            if !stalled { stalls += 1 }
            stalled = true
            answeringSince = nil
        } else if stalled {
            if silence >= Self.quietAfter { answeringSince = nil; return }
            let answering = answeringSince ?? now
            answeringSince = answering
            if now - answering >= Self.clearAfter { stalled = false }
        }
    }

    /// A new picture shows: whatever the link did, this one isn't old.
    mutating func picture() {
        stalled = false
        answeringSince = nil
    }

    /// What input finds now. By the silence itself, not the hint: the link answering again is enough to send.
    var road: Road {
        silence >= Self.stallAfter ? .stalled : silence >= Self.quietAfter ? .quiet : .open
    }
}
