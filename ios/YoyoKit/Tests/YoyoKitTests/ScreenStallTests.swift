import AVFoundation
import Foundation
import Testing
import UIKit
@testable import YoyoClipboard
@testable import YoyoCore
@testable import YoyoScreen

/// A link that stops answering (PROTOCOL.md「链路停住」): when it counts as stalled (`ScreenLinkWatch`), and what the
/// connection model says of it.
@Suite("Screen link watch")
struct ScreenLinkWatchTests {
    /// A link in made-up time: each ask is answered after `rtt` (ms), unless the answer falls in a `silent` stretch
    /// (ms): then it comes as that ends. Looks every tick, as the session does.
    private struct Run {
        var shown: [(from: Int, to: Int?)] = []
        var roads: [Int: ScreenLinkWatch.Road] = [:]

        init(ms length: Int, silent: [Range<Int>] = [], picturesAt: Set<Int> = [], pausedIn: Range<Int>? = nil, rtt: (Int) -> Int) {
            let base = ContinuousClock.now
            var watch = ScreenLinkWatch()
            // as the link's `unansweredMs`: from the first ask since anything last came, whichever ask that answered
            var answers: [Int] = [], heard = 0
            var askedAt: Int?
            for t in stride(from: 0, through: length, by: 100) {
                if let pausedIn, pausedIn.contains(t) { continue }
                let come = answers.count { $0 <= t }
                if come != heard { heard = come; askedAt = nil }
                let now = base + .milliseconds(t)
                if picturesAt.contains(t) { watch.picture() }
                watch.observe(unansweredMs: askedAt.map { Double(t - $0) } ?? 0, at: now)
                if watch.shouldAsk(at: now) {
                    let due = t + rtt(t)
                    answers.append(silent.first { $0.contains(due) || $0.contains(t) }?.upperBound ?? due)
                    askedAt = askedAt ?? t
                }
                roads[t] = watch.road
                if watch.stalled, shown.last.map({ $0.to != nil }) ?? true { shown.append((t, nil)) }
                if !watch.stalled, let last = shown.last, last.to == nil { shown[shown.count - 1].to = t }
            }
        }
    }

    @Test(arguments: [3000, 3100, 3130, 3170])
    func aStalledLinkIsSaidAfterAboutASecondAndTheHintGoesOnceItAnswers(_ start: Int) {
        let run = Run(ms: 12_000, silent: [start..<8000]) { _ in 280 }
        #expect(run.shown.count == 1)
        let from = run.shown.first?.from ?? 0
        #expect((start + 800...start + 1500).contains(from), "stalled at \(start), said at \(from)")
        #expect(run.shown.first?.to.map { (8000...9000).contains($0) } == true, "gone \(run.shown)")
    }

    @Test func aStillScreenWithAnsweringLinkIsNeverStalled() {
        // no picture at all in a minute: a round trip of 0.28 s, one that swings between 0.05 and 0.6 s, and a steady 1.4 s
        #expect(Run(ms: 60_000) { _ in 280 }.shown.isEmpty)
        #expect(Run(ms: 60_000) { t in 50 + (t / 100 * 7919) % 550 }.shown.isEmpty)
        let slow = Run(ms: 60_000) { t in t < 2000 ? 280 : min(280 + (t - 2000) / 8, 1400) }
        #expect(slow.shown.isEmpty, "slower and slower, but it goes on answering")
    }

    @Test func aShortGapShowsNothingButKeepsInputHere() {
        let run = Run(ms: 6000, silent: [3000..<3700]) { _ in 280 }
        #expect(run.shown.isEmpty)
        #expect(run.roads[3600] == .quiet && run.roads[2900] == .open && run.roads[4000] == .open)
    }

    @Test func aLinkThatLetsAPacketThroughNowAndThenDoesntBlink() {
        // an answer every 1.5 s or so
        let run = Run(ms: 9000, silent: [3000..<4600, 4601..<6000, 6001..<7500]) { _ in 1 }
        #expect(run.shown.count <= 2, "\(run.shown)")
    }

    @Test func aNewPictureTakesTheHintAwayAtOnce() {
        let run = Run(ms: 6000, silent: [2000..<4000], picturesAt: [4000]) { _ in 280 }
        #expect(run.shown.first?.to == 4000)
    }

    @Test func timeNobodyLookedIsNoSilence() {
        // the app was suspended for 5 s with an ask on its way
        let run = Run(ms: 10_000, pausedIn: 2100..<7000) { t in t < 2000 ? 280 : t < 7000 ? 5300 : 280 }
        #expect(run.shown.isEmpty, "\(run.shown)")
    }

    // MARK: The model

    private let t0 = ContinuousClock.now
    private func t(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

    @Test func theModelSaysStalledBesideLiveThenTheOverlayTakesOver() {
        var m = ScreenConnectionModel()
        m.target(display: 1, main: true)
        m.streamOpened()
        m.link(stalled: true)
        #expect(!m.output(at: t(0)).stalled, "no picture yet: nothing to be old")
        m.picture(at: t(0))
        #expect(m.output(at: t(5000)) == .init(phase: .live), "a still screen: live, nothing said")
        m.link(stalled: true)
        #expect(m.output(at: t(6000)) == .init(phase: .live, stalled: true))
        #expect(ScreenConnectionText.stats(m.output(at: t(6000))) == "live (stalled)")
        m.link(stalled: false)
        #expect(m.output(at: t(6100)) == .init(phase: .live))
        // the stream ends while stalled: the hint stays (a new link that answers doesn't make this picture new), then
        // the reconnecting overlay, then a picture
        m.link(stalled: true)
        m.streamEnded(at: t(7000))
        m.link(stalled: false)
        #expect(m.output(at: t(7500)).stalled)
        #expect(m.output(at: t(7700)) == .init(phase: .reconnecting(reason: nil)))
        m.picture(at: t(8000))
        #expect(m.output(at: t(8000)) == .init(phase: .live))
    }
}

/// Input while the link doesn't answer (PROTOCOL.md「过期的输入」), in the queue alone.
@MainActor
@Suite("Screen input queue, stale input")
struct ScreenStaleInputTests {
    @MainActor
    final class Link {
        var road = ScreenLinkWatch.Road.open
        var up = true
        var full = false
        var ended = false
        var now = ContinuousClock.now
        var sent: [ScreenInput] = []
        var lost: [ScreenInput] = []
        var failures = 0
        var requests: [ScreenInput] = []
        private var answers: [CheckedContinuation<Void, Never>] = []
        /// Requests wait for `answer()`.
        var holds = false
        lazy var queue = ScreenInputQueue(
            send: { [weak self] input in await self?.request(input) },
            failed: { [weak self] _ in self?.failures += 1 },
            link: { [weak self] in
                guard let self, self.up else { return nil }
                return { input in
                    if self.full { throw YoyoError.http(429, nil) }
                    if self.ended { throw URLError(.networkConnectionLost) }
                    self.sent.append(input)
                }
            },
            road: { [weak self] in self?.road ?? .open }, lost: { [weak self] in self?.lost += $0 }, firstSeq: 1,
            clock: { [weak self] in self?.now ?? .now })

        private func request(_ input: ScreenInput) async {
            requests.append(input)
            if holds { await withCheckedContinuation { answers.append($0) } }
        }
        func answer() { let a = answers; answers = []; a.forEach { $0.resume() } }
        func pass(_ ms: Int) { now += .milliseconds(ms) }
    }

    private func settle(until done: () -> Bool = { false }) async {
        for _ in 0..<100 where !done() { await Task.yield() }
    }

    private let p = CGPoint(x: 0.4, y: 0.4)
    private let far = CGPoint(x: 0.9, y: 0.9)

    @Test func whatIsTappedWhileStalledIsSaidAndNeverSent() async {
        let link = Link(), q = link.queue
        link.road = .stalled
        q.send(.click(display: 1, at: p))
        q.send(ScreenInput(.key, key: "return"))
        q.send(ScreenInput(.type, text: "rm"))
        await settle { link.lost.count == 3 }
        #expect(link.lost.map(\.type) == [.click, .key, .type] && q.outbox.isEmpty)
        link.pass(5000)
        link.road = .open
        q.retry()
        await settle()
        #expect(link.sent.isEmpty && link.requests.isEmpty, "the link is back: nothing of it goes")
        // and the next one does
        q.send(.click(display: 1, at: far))
        await settle { !link.sent.isEmpty }
        #expect(link.sent.map(\.type) == [.click] && link.sent[0].x == 0.9)
    }

    @Test func aQuietLinkKeepsInputHereUntilItAnswersOrItIsStale() async {
        let link = Link(), q = link.queue
        link.road = .quiet
        q.send(.click(display: 1, at: p))
        await settle()
        #expect(link.sent.isEmpty && q.outbox.count == 1 && link.lost.isEmpty)
        // it answers in time: it goes
        link.pass(300)
        link.road = .open
        q.retry()
        #expect(link.sent.map(\.type) == [.click])
        // it doesn't: dropped as it stalls
        link.road = .quiet
        q.send(.click(display: 1, at: p))
        await settle()
        link.pass(400)
        link.road = .stalled
        q.retry()
        #expect(link.sent.count == 1 && link.lost.count == 1 && q.outbox.isEmpty)
        // a click that waited a second is stale even if the link has just answered (no look in between)
        link.road = .quiet
        q.send(.click(display: 1, at: p))
        await settle()
        link.pass(1000)
        link.road = .open
        q.retry()
        #expect(link.sent.count == 1 && link.lost.count == 2)
    }

    @Test func aDragWhoseDownWasDroppedIsDroppedWhole() async {
        let link = Link(), q = link.queue
        link.road = .stalled
        q.send(.pointer(.down, display: 1, at: p))
        await settle { link.lost.count == 1 }
        // the link comes back in the middle of it
        link.road = .open
        q.move(to: far, display: 1, button: .left)
        q.send(.pointer(.up, display: 1, at: far))
        await settle()
        #expect(link.sent.isEmpty && link.lost.map(\.type) == [.down], "no move with the button, no `up` of its own")
        // the next drag is whole
        q.send(.pointer(.down, display: 1, at: p))
        q.move(to: far, display: 1, button: .left)
        q.send(.pointer(.up, display: 1, at: far))
        await settle { link.sent.count == 3 }
        #expect(link.sent.map(\.type) == [.down, .move, .up])
    }

    @Test func theUpOfADownThatWentAlwaysGoes() async {
        let link = Link(), q = link.queue
        q.send(.pointer(.down, display: 1, at: p))
        await settle { link.sent.count == 1 }
        link.road = .stalled
        q.move(to: p, display: 1, button: .left)
        q.move(to: far, display: 1, button: .left)
        q.send(.pointer(.up, display: 1, at: far))
        q.send(.click(display: 1, at: p))
        await settle { !link.lost.isEmpty }
        link.pass(17_000)
        q.retry()
        #expect(link.sent.count == 1 && link.lost.map(\.type) == [.click])
        link.road = .open
        q.retry()
        #expect(link.sent.map(\.type) == [.down, .move, .up] && link.sent[2].x == 0.9, "\(link.sent.map(\.type))")
        #expect(q.outbox.isEmpty)
    }

    @Test func anUpTheLinkGaveUpOnGoesAgainOnce() async {
        let link = Link(), q = link.queue
        q.send(.pointer(.down, display: 1, at: p))
        q.send(.pointer(.up, display: 1, at: far))
        await settle { link.sent.count == 2 }
        // handed over just before the link stalled; 2 s later the link gives up on both
        link.road = .stalled
        q.unconfirmed(.down)
        q.unconfirmed(.up)
        await settle()
        #expect(link.sent.count == 2 && q.outbox.map(\.type) == [.up])
        link.road = .open
        q.retry()
        #expect(link.sent.map(\.type) == [.down, .up, .up])
        // a click that failed is not repeated
        q.send(.click(display: 1, at: p))
        await settle { link.sent.count == 4 }
        q.unconfirmed(.click)
        await settle()
        #expect(link.sent.count == 4)
        // no room in the link: the `up` waits for some
        link.full = true
        q.send(.pointer(.up, display: 1, at: p))
        await settle()
        #expect(q.outbox.map(\.type) == [.up])
        link.full = false
        q.retry()
        #expect(link.sent.last?.type == .up && q.outbox.isEmpty)
    }

    @Test func betweenTwoSessionsInputIsStaleToo() async {
        let link = Link(), q = link.queue
        link.up = false
        link.road = .stalled
        q.send(.click(display: 1, at: p))
        await settle { !link.lost.isEmpty }
        #expect(link.requests.isEmpty && link.lost.count == 1, "not a request that would wait for the next session")
        // a session that ended a moment ago, not known yet: never handed over, said
        link.up = true
        link.road = .open
        link.ended = true
        q.send(.click(display: 1, at: p))
        await settle { link.lost.count == 2 }
        #expect(link.lost.count == 2 && link.failures == 0)
    }

    @Test func aScrollKeepsItsEndsAndNothingOfItRunsLate() async {
        let link = Link(), q = link.queue
        q.scroll(by: CGVector(dx: 0, dy: 5), at: p, display: 1, phase: .began)
        await settle { link.sent.count == 1 }
        link.road = .stalled
        q.scroll(by: CGVector(dx: 0, dy: 50), at: p, display: 1, phase: .changed)
        await settle()
        q.scroll(by: CGVector(dx: 0, dy: 50), at: p, display: 1, phase: .ended, velocity: CGVector(dx: 0, dy: 900))
        await settle()
        link.road = .open
        q.retry()
        #expect(link.sent.map(\.phase) == [.began, .ended] && link.sent[1].dy == 0 && link.sent[1].vy == 0, "it ends, no late glide")
        // one that began while stalled and goes on after it begins there
        link.road = .stalled
        q.scroll(by: CGVector(dx: 0, dy: 5), at: p, display: 1, phase: .began)
        await settle()
        link.road = .open
        q.scroll(by: CGVector(dx: 0, dy: 7), at: p, display: 1, phase: .changed)
        await settle { link.sent.count == 3 }
        q.scroll(by: CGVector(dx: 0, dy: 1), at: p, display: 1, phase: .ended)
        await settle { link.sent.count == 4 }
        #expect(link.sent.suffix(2).map(\.phase) == [.began, .ended] && link.sent[2].dy == 7)
        #expect(link.lost.isEmpty, "a scroll that doesn't come shows by itself")
    }

    @Test func aStoppedPageStillLetsGoOfTheButton() async {
        let link = Link(), q = link.queue
        q.send(.pointer(.down, display: 1, at: p))
        await settle { link.sent.count == 1 }
        link.road = .stalled
        q.send(.pointer(.up, display: 1, at: far))
        q.send(.click(display: 1, at: far))
        q.cancel()
        #expect(link.sent.map(\.type) == [.down, .up] && q.outbox.isEmpty)
    }

    /// No link: the requests' line.
    @Test func whatWaitedBehindASlowRequestIsDroppedInPairs() async {
        let link = Link(), q = link.queue
        link.up = false
        link.holds = true
        q.send(ScreenInput(.key, key: "a"))
        await settle { link.requests.count == 1 }
        q.send(.click(display: 1, at: p))
        q.send(.pointer(.down, display: 1, at: p))
        q.send(.pointer(.up, display: 1, at: far))
        link.pass(4000)
        link.holds = false
        link.answer()
        await settle { link.lost.count == 2 }
        await settle()
        #expect(link.requests.map(\.type) == [.key] && link.lost.map(\.type) == [.click, .down])
        // a line that is only long (each answer quick) drops nothing
        link.holds = true
        for k in ["b", "c", "d"] { q.send(ScreenInput(.key, key: k)) }
        for n in 2...4 {
            await settle { link.requests.count == n }
            link.pass(600)
            link.answer()
        }
        await settle()
        #expect(link.requests.compactMap(\.key) == ["a", "b", "c", "d"] && link.lost.count == 2)
    }
}

/// The page's layers on a link that stops answering, end to end but for the network.
@MainActor
@Suite("Screen on a stalled link")
struct ScreenStalledPageTests {
    final class Backend: YoyoBackend, @unchecked Sendable {
        let link = LinkScreenSessionTests.FakeLink()
        let cacheScope = "stalled-link-tests:\(UUID().uuidString)"
        private let base = LinkScreenSessionTests.Backend()
        var route: YoyoRoute { base.route }
        func screenLink(for route: YoyoRoute) -> (any YoyoScreenLink)? { link }
        private var answer: ScreenStatus {
            ScreenStatus(available: true, screenRecording: true, accessibility: true,
                         displays: [ScreenDisplay(id: 1, width: 1280, height: 800, main: true)], controller: .user, platform: .linux)
        }
        func status() async throws -> ScreenStatus { answer }
        func streamRequest(display: UInt32?, maxWidth: Int?, quality: Int?, fps: Int?, options: ScreenStreamOptions,
                           route: YoyoRoute) throws -> URLRequest {
            try base.streamRequest(display: display, maxWidth: maxWidth, quality: quality, fps: fps, options: options, route: route)
        }
        func ackRequest(_ ack: ScreenStreamAck, route: YoyoRoute) throws -> URLRequest { try base.ackRequest(ack, route: route) }
        func audioRequest(route: YoyoRoute) throws -> URLRequest { try base.audioRequest(route: route) }
        func input(_ input: ScreenInput, route: YoyoRoute) async throws { Issue.record("input goes on the link") }
        func setControl(_ controller: ScreenController, route: YoyoRoute) async throws -> ScreenStatus { answer }
    }

    @MainActor
    final class Page {
        let backend = Backend()
        let session: YoyoScreenSession
        let picture: YoyoScreenPictureView
        let trackpad: YoyoTrackpadView
        var messages: [String] = []
        private var observation: YoyoScreenObservation?

        /// Started, controlling, one picture shown, the link answering in 0.3 s. Nothing more comes from the screen.
        init() async throws {
            backend.link.answersAfter = 0.3
            session = YoyoScreenSession(backend: backend)
            picture = YoyoScreenPictureView(session: session)
            picture.frame = CGRect(x: 0, y: 0, width: 390, height: 244)
            trackpad = YoyoTrackpadView(session: session, picture: picture)
            trackpad.frame = CGRect(x: 0, y: 260, width: 390, height: 400)
            observation = session.observe { [weak self] in if case let .notice(.message(m)) = $0 { self?.messages.append(m) } }
            session.start()
            await until { !self.backend.link.videos.isEmpty && self.session.isControlling }
            let video = try #require(backend.link.videos.first)
            video.onEvent(.opened(codec: "h264", width: TestVideo.width, height: TestVideo.height, headers: [:]))
            video.onEvent(.frame(LinkScreenSessionTests.frame(1, try #require(LinkScreenSessionTests.pictures.first), kind: "key")))
            await until { self.session.hasPicture }
            picture.layoutIfNeeded()
            #expect(session.isControlling && session.hasPicture)
        }

        func until(_ seconds: Double = 5, _ done: () -> Bool) async {
            let end = CACurrentMediaTime() + seconds
            while !done(), CACurrentMediaTime() < end { try? await Task.sleep(for: .milliseconds(10)) }
        }

        /// Discrete input the link was handed, by type.
        var sent: [String] {
            backend.link.inputs.filter { !$0.move }.compactMap {
                ((try? JSONSerialization.jsonObject(with: $0.json)) as? [String: Any])?["type"] as? String
            }
        }
    }

    @Test func theHintComesAboutASecondAfterTheLinkStopsAndGoesByItself() async throws {
        let page = try await Page()
        // a still screen on a link with a 0.3 s round trip: nothing is ever said
        var said = false
        let watch = page.session.observe { [session = page.session] _ in if session.isStalled { said = true } }
        try await Task.sleep(for: .seconds(2.5))
        #expect(!said && page.picture.stallHint.isHidden && page.session.isLive)
        #expect(page.backend.link.asked >= 5, "it was asked all along")
        watch.cancel()
        // it stops
        let start = CACurrentMediaTime()
        page.backend.link.silent = true
        await page.until { page.session.isStalled }
        let after = CACurrentMediaTime() - start
        #expect((0.7...1.5).contains(after), "after \(after) s")
        #expect(page.picture.stallHint.shown && !page.picture.stallHint.isHidden && page.session.isLive && !page.picture.dimmed)
        // it answers again, no new picture (the screen is still)
        page.backend.link.silent = false
        await page.until(3) { !page.session.isStalled }
        #expect(!page.session.isStalled && !page.picture.stallHint.shown)
        page.session.stop()
    }

    @Test func aTapShowsAtOnceAndWhileStalledIsSaidNotSentLater() async throws {
        let page = try await Page()
        page.session.click(at: CGPoint(x: 0.5, y: 0.5))
        await page.until { page.sent.count == 1 }
        #expect(page.sent == ["click"])
        page.backend.link.silent = true
        await page.until { page.session.isStalled }
        // the tap's own feedback: the ring is there before the call returns, with nothing from the computer
        let rings = page.picture.clickRings
        page.trackpad.touchObserver.onTap?(1)
        #expect(page.picture.clickRings == rings + 1)
        // what the tap recognizers then send
        page.session.click(at: CGPoint(x: 0.2, y: 0.2))
        page.session.pressKey("return")
        page.session.beginDrag(at: CGPoint(x: 0.2, y: 0.2))
        page.session.moveDrag(to: CGPoint(x: 0.3, y: 0.3))
        await page.until { !page.messages.isEmpty }
        #expect(page.messages == [ScreenConnectionText.notSent], "said, once for the burst")
        page.backend.link.silent = false
        await page.until(3) { !page.session.isStalled }
        page.session.endDrag(at: CGPoint(x: 0.3, y: 0.3))
        try await Task.sleep(for: .milliseconds(400))
        #expect(page.sent == ["click"], "back: none of it goes, not even the drag's `up`")
        page.session.click(at: CGPoint(x: 0.6, y: 0.6))
        await page.until { page.sent.count == 2 }
        #expect(page.sent == ["click", "click"])
        page.session.stop()
    }

    @Test func inputTheLinkGaveUpOnIsSaidAndOnlyAnUpGoesAgain() async throws {
        let page = try await Page()
        let point = CGPoint(x: 0.5, y: 0.5)
        page.session.beginDrag(at: point)
        page.session.endDrag(at: point)
        page.session.click(at: point)
        await page.until { page.sent.count == 3 }
        #expect(page.sent == ["down", "up", "click"])
        for input in page.backend.link.inputs { page.backend.link.reject(YoyoUnconfirmedInput.error(.timedOut, input: input.json)) }
        await page.until { page.sent.count == 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(page.sent == ["down", "up", "click", "up"])
        #expect(page.messages == [ScreenConnectionText.unconfirmed])
        page.session.stop()
    }
}
