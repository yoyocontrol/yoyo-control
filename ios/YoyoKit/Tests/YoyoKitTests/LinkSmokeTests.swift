#if canImport(YoyoLinkClient)
import AVFoundation
import Foundation
import Testing
import UIKit
@testable import YoyoConnect
@testable import YoyoCore
@testable import YoyoDirect
@testable import YoyoLink
@testable import YoyoLinkClient
@testable import YoyoScreen

/// End to end against a real uu Link server on this Mac, run only when `YOYO_LINK_SMOKE` names its info file
/// (`{fingerprint, binding, token}`; from xcodebuild, `TEST_RUNNER_YOYO_LINK_SMOKE=<path>`). The Mac server's own
/// test serves one: `cd mac && YOYO_LINK_SERVE=<path> swift test --filter LinkServeTests` (its real listener, video
/// loop and encoder, fake pictures, recorded input). Yoyo Control's own backend and routing over it: the connector
/// races the link first and takes it, the page's stream opens there (real H.264 through the decoder), `/status` and
/// `/events` go as RPC, input before control is refused (a 409 back to the page), `control.take` gets it, then moves and
/// keys flow for `YOYO_LINK_SMOKE_SECONDS` (default 3). Behind netem: `TEST_RUNNER_YOYO_LINK_BIND=::1` (docs/LINK.md
/// 「测试工具」). Prints a `link smoke:` summary.
@MainActor
@Suite("Link end to end", .enabled(if: ProcessInfo.processInfo.environment["YOYO_LINK_SMOKE"] != nil), .serialized)
struct LinkSmokeTests {
    struct Info {
        let fingerprint: String
        let binding: ConnectLinkBinding
        let token: String
    }

    static func info() throws -> Info {
        let path = try #require(ProcessInfo.processInfo.environment["YOYO_LINK_SMOKE"])
        let o = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        return Info(fingerprint: try #require(o["fingerprint"] as? String), binding: try #require(ConnectLinkBinding(json: o["binding"])),
                    token: try #require(o["token"] as? String))
    }

    private func settle(seconds: Double = 10, until done: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    nonisolated static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    @Test func aWrongCredentialIsRefused() async throws {
        let info = try Self.info()
        do {
            _ = try await YoyoLinkClient.shared.dial(info.binding, fingerprint: info.fingerprint, credential: "Bearer nope")
            Issue.record("dialed with a token the server doesn't know")
        } catch let YoyoLinkClient.Failure.unauthorized(message) {
            #expect(!message.isEmpty)
        }
    }

    /// Dialing ahead (docs/LINK.md「提前拨号」): a dial notes that the server takes standby sessions; one dialed ahead is
    /// taken by the next dial at once (no handshake) and works; an unused one closes when cancelled.
    @Test func aSessionDialedAheadIsTaken() async throws {
        let info = try Self.info()
        let client = YoyoLinkClient.shared
        let credential = "Bearer \(info.token)"
        let first = try await client.dial(info.binding, fingerprint: info.fingerprint, credential: credential)
        first.close()
        let id = try info.binding.verified(fingerprint: info.fingerprint)
        #expect(YoyoLinkClient.takesStandby(id))

        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        #expect(client.hasAhead)
        try await Task.sleep(for: .milliseconds(800))  // up by now on loopback
        let t0 = ContinuousClock.now
        let link = try await client.dial(info.binding, fingerprint: info.fingerprint, credential: credential)
        let took = Self.ms(ContinuousClock.now - t0)
        print("link smoke: took the session dialed ahead in \(took) ms")
        #expect(took < 20)
        // (with two roads the one not taken waits on: `twoRoads`)
        if LinkCellularRoad.testAddresses.isEmpty { #expect(!client.hasAhead) }
        let (data, response) = try await link.data(for: URLRequest(url: URL(string: "http://link/status")!))
        #expect(response.statusCode == 200 && !data.isEmpty)
        link.close()

        // taken without waiting (`takeReady`): nothing before one is dialed, nothing while it dials (and it isn't lost),
        // the session once it is up; never another credential's
        client.cancelAhead()  // (with two roads, the one not taken above waited on)
        #expect(client.takeReady(info.binding, fingerprint: info.fingerprint, credential: credential) == nil)
        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        #expect(client.takeReady(info.binding, fingerprint: info.fingerprint, credential: credential) == nil, "still dialing")
        #expect(client.hasAhead)
        try await Task.sleep(for: .milliseconds(800))
        #expect(client.takeReady(info.binding, fingerprint: info.fingerprint, credential: "Bearer nope") == nil)
        let ready = try #require(client.takeReady(info.binding, fingerprint: info.fingerprint, credential: credential))
        if LinkCellularRoad.testAddresses.isEmpty { #expect(!client.hasAhead) }
        let (readyData, readyResponse) = try await ready.data(for: URLRequest(url: URL(string: "http://link/status")!))
        #expect(readyResponse.statusCode == 200 && !readyData.isEmpty)
        ready.close()
        client.cancelAhead()

        // another credential isn't taken; cancelled, it closes
        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        do {
            _ = try await client.dial(info.binding, fingerprint: info.fingerprint, credential: "Bearer nope")
            Issue.record("dialed with a token the server doesn't know")
        } catch YoyoLinkClient.Failure.unauthorized {}
        #expect(client.hasAhead)
        client.cancelAhead()
        #expect(!client.hasAhead)
    }

    /// Two roads (docs/LINK.md「另一条路」), run when `YOYO_LINK_FADE` names the fade file of the impairment proxy in front
    /// of the main road (`uu-link-netem --fade-file`) and `YOYO_LINK_OTHER_BIND` the address that stands for the
    /// cellular interface: the main road is taken while it answers; when it stalls in use the session is left and the
    /// next dial has the cellular road at once; back to the main road once it answers steadily; a main road that died
    /// while it waited, or doesn't come up at all, is passed over when the page opens. Prints `link roads:` lines.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YOYO_LINK_FADE"] != nil && !LinkCellularRoad.testAddresses.isEmpty))
    func twoRoads() async throws {
        let info = try Self.info()
        let fadePath = try #require(ProcessInfo.processInfo.environment["YOYO_LINK_FADE"])
        func fade(_ text: String?) {
            if let text { try? text.write(toFile: fadePath, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(atPath: fadePath) }
        }
        func dial() async throws -> (YoyoLinkConnection, Double) {
            let t0 = ContinuousClock.now
            let c = try await YoyoLinkClient.shared.dial(info.binding, fingerprint: info.fingerprint, credential: "Bearer \(info.token)")
            return (c, Self.ms(ContinuousClock.now - t0))
        }
        func ended(_ c: YoyoLinkConnection, within seconds: Double) async -> Double? {
            let t0 = ContinuousClock.now
            await settle(seconds: seconds) { c.isClosed }
            return c.isClosed ? Self.ms(ContinuousClock.now - t0) : nil
        }
        let client = YoyoLinkClient.shared
        let credential = "Bearer \(info.token)"
        fade(nil)
        defer { fade(nil); client.cancelAhead() }
        client.cancelAhead()
        let (first, _) = try await dial()
        #expect(first.serverHas("ping"))
        first.close()
        client.cancelAhead()

        // both roads wait and answer: the main one is taken at once, the cellular one waits on beside it
        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        try await Task.sleep(for: .milliseconds(1500))
        let (onMain, tookMain) = try await dial()
        #expect(onMain.road == .main && tookMain < 20, "took \(tookMain) ms on \(onMain.road)")
        #expect(client.hasAhead && client.roadInUse == .main)

        // in use, the main road stalls: the session is left, and the next dial is the cellular road, there already
        try await Task.sleep(for: .milliseconds(1200))
        fade("")
        let left = try #require(await ended(onMain, within: 4), "a stalled main road is left")
        let (onCellular, tookCellular) = try await dial()
        #expect(onCellular.road == .cellular && tookCellular < 30, "took \(tookCellular) ms on \(onCellular.road)")
        let (data, response) = try await onCellular.data(for: URLRequest(url: URL(string: "http://link/status")!))
        #expect(response.statusCode == 200 && !data.isEmpty)
        print("link roads: a stalled main road left after \(left) ms, the cellular road taken in \(tookCellular) ms")

        // the main road answers again: back to it after a steady run of answers
        fade(nil)
        let back = try #require(await ended(onCellular, within: 20), "back to a main road that answers again")
        let (again, tookAgain) = try await dial()
        #expect(again.road == .main && tookAgain < 30, "took \(tookAgain) ms on \(again.road)")
        print("link roads: back on the main road \(back) ms after it answered again, taken in \(tookAgain) ms")
        again.close()
        client.cancelAhead()

        // the main road died while it waited: the page opens on the cellular one
        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        try await Task.sleep(for: .milliseconds(1500))
        fade("")
        try await Task.sleep(for: .milliseconds(1400))
        let (opened, tookOpened) = try await dial()
        #expect(opened.road == .cellular && tookOpened < 30, "took \(tookOpened) ms on \(opened.road)")
        print("link roads: opened on the cellular road in \(tookOpened) ms beside a main road that stopped answering")
        opened.close()
        client.cancelAhead()

        // a slow one (0.9 s each way) is passed over too
        fade(nil)
        try await Task.sleep(for: .milliseconds(300))
        client.dialAhead(info.binding, fingerprint: info.fingerprint, credential: credential)
        try await Task.sleep(for: .milliseconds(1500))
        fade("900")
        try await Task.sleep(for: .milliseconds(1400))
        let (slow, tookSlow) = try await dial()
        #expect(slow.road == .cellular && tookSlow < 30, "took \(tookSlow) ms on \(slow.road)")
        slow.close()
        client.cancelAhead()

        // nothing dialed ahead and the main road dead: both are dialed, the cellular one is taken after a short grace
        fade("")
        try await Task.sleep(for: .milliseconds(300))
        let (cold, tookCold) = try await dial()
        #expect(cold.road == .cellular && tookCold < 1500, "took \(tookCold) ms on \(cold.road)")
        print("link roads: dialed cold with a dead main road: on the cellular road in \(tookCold) ms")
        cold.close()
    }

    /// A link that stops letting packets through (PROTOCOL.md「链路停住」), run when `YOYO_LINK_STALL` names the fade file of
    /// the impairment proxy in front of the only road: nothing is said while it answers, the hint comes about a second
    /// after it stops and goes once it answers again, and a click handed over as it stopped is reported as not
    /// acknowledged. Prints a `link stall:` line.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YOYO_LINK_STALL"] != nil))
    func aLinkThatStopsStallsThePage() async throws {
        let info = try Self.info()
        let fade = try #require(ProcessInfo.processInfo.environment["YOYO_LINK_STALL"])
        try? FileManager.default.removeItem(atPath: fade)
        defer { try? FileManager.default.removeItem(atPath: fade) }
        let mac = YoyoMac(id: "link-stall", name: "Link Test", fingerprint: info.fingerprint, token: info.token, link: info.binding)
        let located = try await YoyoClient.locate(mac, pro: true)
        let ways = DirectWays(mac: located.mac, pro: true, link: located.link)
        defer { ways.close() }
        let backend = DirectBackend(ways: ways, token: info.token, serverId: mac.id, fingerprint: mac.fingerprint)
        let defaults = UserDefaults(suiteName: "link-stall-\(UUID().uuidString)")!
        defaults.set(false, forKey: ScreenAudio.defaultsKey)
        let host = ScreenSessionTests.Host()
        let session = ScreenSession(backend: backend, videoOutput: ScreenVideoOutput(renderer: AVSampleBufferDisplayLayer().sampleBufferRenderer),
                                    defaults: defaults)
        session.host = host
        var failures: [Error] = []
        session.onInputError = { failures.append($0) }
        session.newVisit()
        session.activate()
        await settle { host.videoShown > 0 }
        _ = try await session.control(.user)
        try await Task.sleep(for: .seconds(4))
        #expect(session.linkStalls == 0 && !session.shownConnection.stalled, "it answers: nothing said")

        let send = try #require(session.linkInput())
        let stopped = ContinuousClock.now
        try "".write(toFile: fade, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(150))
        try send(.click(display: nil, at: CGPoint(x: 0.5, y: 0.5)))
        await settle(seconds: 4) { session.shownConnection.stalled }
        let said = Self.ms(ContinuousClock.now - stopped)
        #expect(session.shownConnection.stalled && (800...1700).contains(said), "said after \(said) ms")
        #expect(session.inputRoad() == .stalled)
        await settle(seconds: 3) { !failures.isEmpty }
        let failed = Self.ms(ContinuousClock.now - stopped)
        #expect(failures.first.flatMap(YoyoUnconfirmedInput.kind) == .click, "\(failures)")

        try FileManager.default.removeItem(atPath: fade)
        let back = ContinuousClock.now
        await settle(seconds: 6) { !session.shownConnection.stalled }
        let gone = Self.ms(ContinuousClock.now - back)
        #expect(!session.shownConnection.stalled && session.shownConnection.phase == .live, "gone after \(gone) ms")
        print(String(format: "link stall: said %.0f ms after the link stopped, a click handed over just then reported at %.0f ms, "
                     + "gone %.0f ms after it answered again", said, failed, gone))
        _ = try? await session.control(.none)
        session.deactivate()
        session.leaveRoute()
    }

    /// The speed test against the real server (docs/LINK.md「测速」): its session sends the filler, the report comes.
    @Test func theSpeedTestRuns() async throws {
        let info = try Self.info()
        let link = try await YoyoLinkClient.shared.dial(info.binding, fingerprint: info.fingerprint, credential: "Bearer \(info.token)")
        defer { link.close() }
        let (r, json) = try await link.speedTest(durationMs: 3000)
        print("link smoke: speed test \(json)")
        #expect(r.frames > 30 && (r.finalMbps ?? 0) > 1)
        #expect(r.server?.reason == "done")
        #expect(r.lostFrames == 0)
    }

    @Test func thePageRunsOnTheLink() async throws {
        let info = try Self.info()
        let mac = YoyoMac(id: "link-smoke", name: "Link Test", fingerprint: info.fingerprint, token: info.token, link: info.binding)
        let located = try await YoyoClient.locate(mac, pro: true)
        let ways = DirectWays(mac: located.mac, pro: true, link: located.link)
        defer { ways.close() }
        let backend = DirectBackend(ways: ways, token: info.token, serverId: mac.id, fingerprint: mac.fingerprint)
        let name = "link-smoke-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(false, forKey: ScreenAudio.defaultsKey)
        let host = ScreenSessionTests.Host()
        let session = ScreenSession(backend: backend, videoOutput: ScreenVideoOutput(renderer: AVSampleBufferDisplayLayer().sampleBufferRenderer),
                                    defaults: defaults)
        session.host = host
        var refusals: [Error] = []
        session.onInputError = { refusals.append($0) }
        let started = ContinuousClock.now
        session.newVisit()
        session.activate()

        // the link is raced first and taken; the stream waited for it and opened there
        await settle { host.videoShown > 0 }
        let firstPicture = Self.ms(ContinuousClock.now - started)
        #expect(session.currentRoute.id == DirectConnect.linkId, "the way is the link")
        #expect(host.videoShown > 0, "a real H.264 picture came over the link and was decoded")
        let connection = try #require(backend.screenLink(for: session.currentRoute) as? YoyoLinkConnection)
        #expect(session.statsText().contains("link lan"), "loopback: the link's path is the local network")

        // the server's routes as RPC on the link
        _ = try await backend.status()
        let (code, lines) = try await backend.lines(backend.request("GET", "events", timeout: 5))
        #expect(code == 200, "/events answered \(code)")
        let firstEvent = Task { () -> String? in
            for try await l in lines { return l }
            return nil
        }

        // input before control: refused, back to the page as a 409
        let send = try #require(session.linkInput(), "input goes on the link")
        try send(.click(display: nil, at: CGPoint(x: 0.5, y: 0.5)))
        await settle(seconds: 5) { !refusals.isEmpty }
        if case YoyoError.http(409, _)? = refusals.first as? YoyoError {} else {
            Issue.record("input without control is refused as a 409: \(refusals)")
        }
        // control, then moves and keys
        _ = try await session.control(.user)
        let event = await Task { await (try? firstEvent.value) ?? nil }.value
        #expect(event?.contains("\"type\"") == true, "/events streams over RPC: \(event ?? "nil")")
        let seconds = Double(ProcessInfo.processInfo.environment["YOYO_LINK_SMOKE_SECONDS"] ?? "3") ?? 3
        let refusedBefore = refusals.count
        let end = ContinuousClock.now + .seconds(seconds)
        var n = 0
        while ContinuousClock.now < end {
            try send(.pointer(.move, display: nil, at: CGPoint(x: Double(n % 100) / 100, y: 0.5)))
            if n % 3 == 0 { try send(ScreenInput(.key, display: nil, key: "a")) }
            n += 1
            try await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(refusals.count == refusedBefore, "nothing refused while in control: \(refusals)")

        let counts = connection.frameCounts
        let stats = connection.session.stats()
        let line = session.statsText().replacingOccurrences(of: "\n", with: " / ")
        print(String(format: "link smoke: first picture %.0f ms; frames %d (%d key, %d recovery), decoded %d, decode failures %d; "
                     + "input ack p50 %.1f / p90 %.1f ms (%d); freeze %d / %d ms; lost %d, skipped %d; rtt %.1f/%.1f/%.1f ms",
                     firstPicture, counts.frames, counts.keys, counts.recoveries, counts.decoded, counts.decodeFailures,
                     stats.media.inputP50Ms ?? -1, stats.media.inputP90Ms ?? -1, Int(stats.media.inputN ?? 0),
                     Int(stats.media.freezeCount ?? 0), Int(stats.media.freezeMs ?? 0), Int(stats.media.lostFrames ?? 0),
                     Int(stats.media.skippedFrames ?? 0), stats.rttMinMs, stats.rttP50Ms, stats.rttP90Ms))
        print("link smoke: link line \(stats.line)")
        print("link smoke: stats line \(line)")
        #expect(counts.decoded >= Int(seconds * 10), "pictures keep coming and decode")
        #expect(counts.decodeFailures == 0)
        _ = try? await session.control(.none)
        session.deactivate()
        session.leaveRoute()
    }
}
#endif
