import CoreAudio
import XCTest
@testable import YoyoServer

/// `GET /voice-line` (VoiceLine*.swift): the wire's framing and messages, the resampler, the real-time playout and its
/// marks, the watchers' mix, the default input's loan, and a line served end to end over a socket pair (no app, no
/// microphone: Core Audio's taps and the driver are for the manual check in docs/LOCAL-API.md).
final class VoiceLineTests: XCTestCase {
    // MARK: - Framing

    func testFramesRoundTripAcrossAnySplit() throws {
        let a = VoiceLineFrame.encode(type: 1, Data(#"{"t":"clear"}"#.utf8))
        let b = VoiceLineFrame.encode(type: 2, Data([1, 2, 3, 4]))
        let c = VoiceLineFrame.encode(type: 9, Data())
        XCTAssertEqual(Array(b.prefix(5)), [2, 0, 0, 0, 4], "type, then the length big-endian")
        let all = a + b + c
        for split in 0...all.count {
            var r = VoiceLineFrame.Reader()
            r.feed(all.prefix(split))
            var got: [(UInt8, Data)] = []
            while let f = try r.next() { got.append((f.type, f.payload)) }
            r.feed(all.dropFirst(split))
            while let f = try r.next() { got.append((f.type, f.payload)) }
            XCTAssertEqual(got.map(\.0), [1, 2, 9], "split at \(split)")
            XCTAssertEqual(got[1].1, Data([1, 2, 3, 4]))
            XCTAssertEqual(got[2].1, Data())
        }
    }

    func testAFrameTooLongIsRefused() {
        var r = VoiceLineFrame.Reader()
        r.feed(Data([2, 0x7f, 0xff, 0xff, 0xff]))
        XCTAssertThrowsError(try r.next())
    }

    // MARK: - The request

    func testQuery() throws {
        XCTAssertEqual(try VoiceLineRequest.parse([:]), VoiceLineRequest())
        let r = try VoiceLineRequest.parse(["app": "com.example.Chat", "mic": "1", "hear": "24000"])
        XCTAssertEqual(r.app, "com.example.Chat")
        XCTAssertTrue(r.mic && r.hears)
        XCTAssertEqual(r.hear, 24_000)
        XCTAssertEqual(try VoiceLineRequest.parse(["pid": "123"]).pid, 123)
        for bad in [["hear": "7999"], ["hear": "48050"], ["hear": "11025"], ["hear": "x"], ["mic": "yes"], ["app": "not a bundle id"],
                    ["app": ""], ["pid": "0"], ["pid": "-3"], ["app": "com.example.A", "pid": "12"]] {
            XCTAssertThrowsError(try VoiceLineRequest.parse(bad), "\(bad)") { XCTAssertEqual(($0 as? HTTPError)?.status, 400) }
        }
    }

    func testUpgradeHeaders() {
        XCTAssertTrue(VoiceLineRequest.asksUpgrade(["connection": "Upgrade", "upgrade": "yoyo-voice-line"]))
        XCTAssertTrue(VoiceLineRequest.asksUpgrade(["connection": "keep-alive, upgrade", "upgrade": "Yoyo-Voice-Line"]))
        XCTAssertFalse(VoiceLineRequest.asksUpgrade(["upgrade": "yoyo-voice-line"]))
        XCTAssertFalse(VoiceLineRequest.asksUpgrade(["connection": "Upgrade", "upgrade": "websocket"]))
    }

    func testCommands() {
        func parse(_ s: String) -> VoiceLineCommand { VoiceLineCommand.parse(Data(s.utf8)) }
        XCTAssertEqual(parse(#"{"t":"rate","hz":24000}"#), .rate(24_000))
        XCTAssertEqual(parse(#"{"t":"mark","id":7}"#), .mark(.number(7)))
        XCTAssertEqual(parse(#"{"t":"mark","id":"l3"}"#), .mark(.string("l3")))
        XCTAssertEqual(parse(#"{"t":"clear"}"#), .clear)
        XCTAssertEqual(parse(#"{"t":"later-thing"}"#), .unknown)
        for bad in [#"{"t":"rate","hz":96000}"#, #"{"t":"rate","hz":22050.5}"#, #"{"t":"rate"}"#, #"{"t":"mark"}"#,
                    #"{"t":"mark","id":true}"#, "[1]", "nope"] {
            guard case .invalid = parse(bad) else { return XCTFail(bad) }
        }
        XCTAssertEqual(VoiceLineMarkID.number(7).json as? Int64, 7, "an integer id goes back as one")
    }

    func testPCMConversion() {
        let back = VoiceLinePCM.floats(fromS16: VoiceLinePCM.s16([0, 0.5, -0.5, 1, -1, 2]))
        XCTAssertEqual(back.count, 6)
        for (a, b) in zip(back, [0, 0.5, -0.5, 1, -1, 1] as [Float]) { XCTAssertEqual(a, b, accuracy: 1e-3) }
        XCTAssertEqual(VoiceLinePCM.floats(fromS16: Data([1, 0, 2])).count, 1, "an odd byte is left out")
    }

    // MARK: - Resampling

    private func tone(_ hz: Double, rate: Double, seconds: Double) -> [Float] {
        (0..<Int(rate * seconds)).map { Float(0.5 * sin(2 * .pi * hz * Double($0) / rate)) }
    }

    private func crossings(_ x: [Float]) -> Int {
        zip(x, x.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    }

    func testResamplerKeepsLengthAndPitchChunkByChunk() {
        for (from, to) in [(16_000.0, 48_000.0), (24_000, 48_000), (48_000, 16_000), (44_100, 16_000), (48_000, 48_000), (8_000, 44_100)] {
            let input = tone(440, rate: from, seconds: 1)
            var whole = StreamResampler(from: from, to: to)
            let a = whole.process(input)
            var chunked = StreamResampler(from: from, to: to)
            var b: [Float] = []
            var at = 0
            while at < input.count {
                let n = min(input.count - at, 7 + at % 300)
                b += chunked.process(Array(input[at..<(at + n)]))
                at += n
            }
            XCTAssertEqual(Double(a.count), to, accuracy: max(3, 1.5 * to / from), "\(from) → \(to)")
            XCTAssertEqual(Double(a.count), Double(b.count), accuracy: 1, "\(from) → \(to): chunked as whole")
            for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: 0.05) }
            XCTAssertEqual(crossings(a), 440, accuracy: 1, "\(from) → \(to): still 440 Hz")
        }
    }

    // MARK: - Playout and marks

    func testPlayoutIsPacedByTheClock() {
        var p = VoicePlayout(sourceRate: 16_000)
        XCTAssertEqual(p.take(now: 100), [], "nothing queued")
        p.enqueue([Float](repeating: 0.25, count: 16_000))  // 1 s
        XCTAssertEqual(Double(p.enqueued), 48_000, accuracy: 3)
        XCTAssertEqual(p.take(now: 100).count, 480, "the first tick: 10 ms")
        XCTAssertEqual(Double(p.take(now: 100.005).count), 240, accuracy: 1)
        XCTAssertEqual(Double(p.played), 720, accuracy: 1)
        _ = p.take(now: 100.5)
        XCTAssertEqual(Double(p.played), 24_480, accuracy: 1)
        var rest = 0
        for i in 1...100 { rest += p.take(now: 100.5 + Double(i) * 0.01).count }
        XCTAssertEqual(Double(rest), Double(p.enqueued) - 24_480, accuracy: 1, "all of it, not more")
        XCTAssertEqual(p.played, p.enqueued)
        XCTAssertEqual(p.take(now: 200), [])
        // dry, then more: the clock starts again with it
        p.enqueue([Float](repeating: 0.25, count: 1_600))
        XCTAssertEqual(p.take(now: 300).count, 480)
    }

    func testClearCountsEverythingSentAsPlayed() {
        var p = VoicePlayout(sourceRate: 48_000)
        p.enqueue([Float](repeating: 0.1, count: 4_800))
        _ = p.take(now: 1)
        let mark = p.enqueued
        XCTAssertLessThan(p.played, mark)
        p.clear()
        XCTAssertEqual(p.played, mark, "a mark sent before clear answers at once")
        XCTAssertEqual(p.queued, 0)
        XCTAssertEqual(p.take(now: 2), [])
    }

    func testRateChangesTheSamplesPerSecond() {
        var p = VoicePlayout(sourceRate: 16_000)
        p.setSourceRate(24_000)
        p.enqueue([Float](repeating: 0, count: 24_000))
        XCTAssertEqual(Double(p.enqueued), 48_000, accuracy: 3)
    }

    // MARK: - The watchers' mix

    func testMixBusPrimesThenMixesAndDropsWhenNobodyListens() {
        let bus = VoiceMixBus()
        let id = bus.newSource()
        bus.push(id, [Float](repeating: 0.3, count: 4_800))
        XCTAssertFalse(bus.listening)
        var l = [Float](repeating: 0.1, count: 960), r = l
        XCTAssertFalse(bus.mix(left: &l, right: &r, frames: 960), "no capture: nothing was kept")

        let capture = ObjectIdentifier(self)
        bus.attach(capture, rate: 48_000)
        XCTAssertTrue(bus.listening)
        bus.push(id, [Float](repeating: 0.3, count: 960))  // 20 ms: not enough to start
        XCTAssertFalse(bus.mix(left: &l, right: &r, frames: 960))
        XCTAssertEqual(l[0], 0.1)
        bus.push(id, [Float](repeating: 0.3, count: 960))  // 40 ms: plays
        XCTAssertTrue(bus.mix(left: &l, right: &r, frames: 960))
        XCTAssertEqual(l[0], 0.4, accuracy: 1e-6)
        XCTAssertEqual(r[959], 0.4, accuracy: 1e-6)
        l = [Float](repeating: 0.9, count: 960)
        r = l
        XCTAssertTrue(bus.mix(left: &l, right: &r, frames: 960))
        XCTAssertEqual(l[0], 1, "clipped")
        XCTAssertFalse(bus.mix(left: &l, right: &r, frames: 960), "dry")

        // more than the cap: the oldest goes
        bus.push(id, [Float](repeating: 0.2, count: 48_000))
        l = [Float](repeating: 0, count: 960)
        r = l
        var mixed = 0
        while bus.mix(left: &l, right: &r, frames: 960) { mixed += 1 }
        XCTAssertLessThanOrEqual(mixed, Int(VoiceMixBus.cap * 50) + 1)

        // another rate: resampled on the way in
        bus.attach(capture, rate: 24_000)
        bus.push(id, [Float](repeating: 0.2, count: 4_800))  // 100 ms
        var frames = 0
        while bus.mix(left: &l, right: &r, frames: 240) { frames += 240 }
        XCTAssertEqual(Double(frames), 2_400, accuracy: 240)
        bus.detach(capture)
        XCTAssertFalse(bus.listening)
        bus.removeSource(id)
    }

    // MARK: - The default input's loan

    final class FakeInputs: DefaultInputSystem {
        var current: String?
        var devices: Set<String>
        var builtIn: String?
        var refuse = false
        init(current: String?, devices: Set<String>, builtIn: String? = nil) {
            self.current = current
            self.devices = devices
            self.builtIn = builtIn
        }
        var defaultInputUID: String? { current }
        func setDefaultInput(uid: String) -> Bool {
            guard !refuse, devices.contains(uid) else { return false }
            current = uid
            return true
        }
        func exists(uid: String) -> Bool { devices.contains(uid) }
        func fallbackInputUID(excluding: String) -> String? { builtIn == excluding ? nil : builtIn }
    }

    private func loanFile() -> String {
        let f = NSTemporaryDirectory() + "voice-line-loan-\(UUID().uuidString).json"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: f) }
        return f
    }

    func testLoanSwitchesAndPutsBack() {
        let inputs = FakeInputs(current: "headset", devices: ["headset", "mic", "builtin"])
        let loan = DefaultInputLoan(file: loanFile(), system: inputs)
        XCTAssertTrue(loan.borrow(mic: "mic"))
        XCTAssertEqual(inputs.current, "mic")
        XCTAssertEqual(loan.record, .init(previous: "headset", mic: "mic"), "written down before the switch")
        XCTAssertEqual(loan.giveBack(), "headset")
        XCTAssertEqual(inputs.current, "headset")
        XCTAssertNil(loan.record)
        XCTAssertNil(loan.giveBack(), "nothing to give back twice")
    }

    func testLoanSurvivesACrash() {
        let file = loanFile()
        let inputs = FakeInputs(current: "builtin", devices: ["builtin", "mic"])
        XCTAssertTrue(DefaultInputLoan(file: file, system: inputs).borrow(mic: "mic"))
        // the process died; the next one starts
        XCTAssertEqual(DefaultInputLoan(file: file, system: inputs).giveBack(), "builtin")
        XCTAssertEqual(inputs.current, "builtin")
    }

    func testLoanLeavesAnInputSomebodyPickedMeanwhile() {
        let inputs = FakeInputs(current: "builtin", devices: ["builtin", "mic", "usb"])
        let loan = DefaultInputLoan(file: loanFile(), system: inputs)
        XCTAssertTrue(loan.borrow(mic: "mic"))
        inputs.current = "usb"
        XCTAssertNil(loan.giveBack())
        XCTAssertEqual(inputs.current, "usb")
        XCTAssertNil(loan.record)
    }

    func testLoanFallsBackWhenThePreviousInputIsGone() {
        let inputs = FakeInputs(current: "headset", devices: ["headset", "mic", "builtin"], builtIn: "builtin")
        let loan = DefaultInputLoan(file: loanFile(), system: inputs)
        XCTAssertTrue(loan.borrow(mic: "mic"))
        inputs.devices.remove("headset")
        XCTAssertEqual(loan.giveBack(), "builtin")
        XCTAssertEqual(inputs.current, "builtin")
    }

    func testLoanAlreadyOnTheMicOrRefused() {
        let inputs = FakeInputs(current: "mic", devices: ["mic", "builtin"])
        let loan = DefaultInputLoan(file: loanFile(), system: inputs)
        XCTAssertTrue(loan.borrow(mic: "mic"))
        XCTAssertNil(loan.record, "nothing borrowed: nothing to put back")
        inputs.current = "builtin"
        inputs.refuse = true
        XCTAssertFalse(loan.borrow(mic: "mic"))
        XCTAssertNil(loan.record, "a refused switch leaves no record")
        XCTAssertEqual(inputs.current, "builtin")
    }

    // MARK: - A line over a socket

    /// A client end of `GET /voice-line…` served on a socket pair: the request (and `extra` bytes right behind it).
    private final class Client {
        let fd: Int32
        var reader = VoiceLineFrame.Reader()
        let done = XCTestExpectation(description: "the route returned")

        init(test: XCTestCase, target: String, headers: String = "Connection: Upgrade\r\nUpgrade: yoyo-voice-line\r\n", extra: Data = Data()) {
            var fds: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            fd = fds[1]
            var on: Int32 = 1
            setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let serverFD = fds[0]
            let done = self.done
            Thread.detachNewThread {
                let conn = Connection(fd: serverFD)
                do {
                    let req = try conn.readRequest()
                    try Router.handle(req, conn)
                } catch let e as HTTPError {
                    conn.error(e)
                } catch {}
                done.fulfill()
            }
            write(Data("GET \(target) HTTP/1.1\r\nHost: x\r\n\(headers)\r\n".utf8) + extra)
        }

        deinit { Darwin.close(fd) }

        func write(_ d: Data) {
            _ = d.withUnsafeBytes { send(fd, $0.baseAddress!, d.count, 0) }
        }

        func json(_ s: String) { write(VoiceLineFrame.encode(type: 1, Data(s.utf8))) }

        /// The response head, as text.
        func head() -> String {
            var bytes = Data()
            var b: UInt8 = 0
            while !bytes.suffix(4).elementsEqual([13, 10, 13, 10]) {
                guard recv(fd, &b, 1, 0) == 1 else { break }
                bytes.append(b)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        /// The next JSON frame (PCM frames are skipped), within the socket's 5 s.
        func nextJSON() -> [String: Any]? {
            while true {
                if let f = try? reader.next() {
                    if f.type == 1 { return (try? JSONSerialization.jsonObject(with: f.payload)) as? [String: Any] }
                    continue
                }
                var chunk = [UInt8](repeating: 0, count: 4096)
                let n = recv(fd, &chunk, chunk.count, 0)
                guard n > 0 else { return nil }
                reader.feed(Data(chunk[0..<n]))
            }
        }
    }

    func testNotAnUpgradeIs426() {
        let c = Client(test: self, target: "/voice-line", headers: "")
        XCTAssertTrue(c.head().hasPrefix("HTTP/1.1 426 "))
        wait(for: [c.done], timeout: 5)
    }

    func testUnknownAppIs404() {
        let c = Client(test: self, target: "/voice-line?app=com.example.not-running-anywhere")
        XCTAssertTrue(c.head().hasPrefix("HTTP/1.1 404 "))
        wait(for: [c.done], timeout: 5)
    }

    func testOverTheLinkIs404() {
        let res = Router.call(HTTPRequest(method: "GET", path: "/voice-line", query: [:],
                                          headers: ["connection": "Upgrade", "upgrade": "yoyo-voice-line"], body: Data()))
        XCTAssertEqual(res.status, 404, "not a socket: no raw connection to hand over")
    }

    func testMicWithoutAVoiceMicrophoneIs503() throws {
        guard VoiceMic.find() == nil else { throw XCTSkip("this Mac has a voice microphone") }
        let c = Client(test: self, target: "/voice-line?mic=1")
        XCTAssertTrue(c.head().hasPrefix("HTTP/1.1 503 "))
        wait(for: [c.done], timeout: 5)
    }

    /// A watchers-only line (no app, no microphone): ready, then the marks of type-3 sound answer once it was played
    /// in real time, `clear` answers the rest at once, and closing ends the route. The first frames ride with the
    /// request (they wait in the connection's buffer through the upgrade).
    func testWatchersOnlyLinePlaysInRealTimeAndAnswersMarks() throws {
        var first = VoiceLineFrame.encode(type: 1, Data(#"{"t":"rate","hz":8000}"#.utf8))
        first += VoiceLineFrame.encode(type: 3, VoiceLinePCM.s16([Float](repeating: 0.2, count: 1_600)))  // 200 ms
        first += VoiceLineFrame.encode(type: 1, Data(#"{"t":"mark","id":1}"#.utf8))
        let c = Client(test: self, target: "/voice-line", extra: first)
        let head = c.head()
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 101 Switching Protocols"), head)
        XCTAssertTrue(head.lowercased().contains("upgrade: yoyo-voice-line"))
        let started = Date()
        let ready = try XCTUnwrap(c.nextJSON())
        XCTAssertEqual(ready["t"] as? String, "ready")
        XCTAssertTrue(ready["app"] is NSNull)
        XCTAssertTrue(ready["mic"] is NSNull)
        let marked = try XCTUnwrap(c.nextJSON())
        XCTAssertEqual(marked["t"] as? String, "marked")
        XCTAssertEqual(marked["id"] as? Int, 1)
        XCTAssertEqual(Date().timeIntervalSince(started), 0.2, accuracy: 0.1, "played in real time")

        // 10 s queued, a mark, clear: the mark answers now
        c.write(VoiceLineFrame.encode(type: 3, VoiceLinePCM.s16([Float](repeating: 0.2, count: 80_000))))
        c.json(#"{"t":"mark","id":"after"}"#)
        c.json(#"{"t":"bogus"}"#)
        c.json(#"{"t":"rate","hz":1}"#)
        let error = try XCTUnwrap(c.nextJSON())
        XCTAssertEqual(error["t"] as? String, "error", "a bad rate is named, the line goes on")
        let t = Date()
        c.json(#"{"t":"clear"}"#)
        let after = try XCTUnwrap(c.nextJSON())
        XCTAssertEqual(after["id"] as? String, "after")
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)

        XCTAssertEqual(VoiceLines.shared.count, 1)
        shutdown(c.fd, SHUT_RDWR)
        wait(for: [c.done], timeout: 5)
        XCTAssertEqual(VoiceLines.shared.count, 0)
    }
}
