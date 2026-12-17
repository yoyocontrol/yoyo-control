import Foundation
import Synchronization
import Testing
@testable import YoyoCore
@testable import YoyoScreen

/// A page opening on a computer whose last status said its screen can be shown asks for the stream at once, not after
/// its first `GET /screen` (a round trip through the server); the first visit to a computer, or one whose last status
/// said no, still waits for it. A status that says no stops the stream asked for on the old word.
@MainActor
@Suite("Screen open before the status", .serialized)
struct ScreenOpenBeforeStatusTests {
    typealias FakeLink = LinkScreenSessionTests.FakeLink

    /// A Mac whose `GET /screen` answers only when the test lets it (`answer`).
    final class Backend: YoyoBackend, @unchecked Sendable {
        let link = FakeLink()
        let cacheScope: String
        let recording = Mutex(true)
        private let waiting = Mutex<[CheckedContinuation<Void, Never>]>([])
        init(scope: String) { cacheScope = scope }
        var route: YoyoRoute { YoyoRoute(id: "link", isLocalNetwork: false, label: "link") }
        func screenLink(for route: YoyoRoute) -> (any YoyoScreenLink)? { link }
        func status() async throws -> ScreenStatus {
            await withCheckedContinuation { c in waiting.withLock { $0.append(c) } }
            return ScreenStatus(available: true, screenRecording: recording.withLock { $0 }, accessibility: true,
                                displays: [ScreenDisplay(id: 1, width: 1512, height: 982, main: true)],
                                controller: ScreenController.none, platform: .mac)
        }
        /// Answers the status requests waiting now.
        func answer() { for c in waiting.withLock({ w -> [CheckedContinuation<Void, Never>] in defer { w = [] }; return w }) { c.resume() } }
        var asked: Int { waiting.withLock { $0.count } }
        func streamRequest(display: UInt32?, maxWidth: Int?, quality: Int?, fps: Int?, options: ScreenStreamOptions,
                           route: YoyoRoute) throws -> URLRequest {
            URLRequest(url: URL(string: "https://link.invalid/stream")!)
        }
        func ackRequest(_ ack: ScreenStreamAck, route: YoyoRoute) throws -> URLRequest { throw YoyoError.badServerURL }
        func audioRequest(route: YoyoRoute) throws -> URLRequest { URLRequest(url: URL(string: "https://link.invalid/audio")!) }
        func input(_ input: ScreenInput, route: YoyoRoute) async throws {}
        func setControl(_ controller: ScreenController, route: YoyoRoute) async throws -> ScreenStatus { try await status() }
    }

    private func until(_ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func theStreamIsAskedForBeforeTheStatusOnceTheComputerSaidItCanBeShown() async throws {
        let scope = "open-before-status:\(UUID().uuidString)"
        // the first visit: nothing known, the stream waits for the status
        let first = Backend(scope: scope)
        let a = YoyoScreenSession(backend: first)
        a.start()
        await until { first.asked > 0 }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(first.link.videos.isEmpty && !a.canShow)
        first.answer()
        await until { !first.link.videos.isEmpty }
        #expect(first.link.videos.count == 1)
        #expect(YoyoCapabilities.showable(scope: scope) == true)
        a.stop()

        // the next visit (a new page): the stream at once, the status still on its way
        let second = Backend(scope: scope)
        let b = YoyoScreenSession(backend: second)
        b.start()
        await until { !second.link.videos.isEmpty }
        #expect(second.link.videos.count == 1)
        #expect(b.status == nil && b.canShow)
        // the status says no after all (Screen Recording taken away): the stream goes, the page says why
        second.recording.withLock { $0 = false }
        await until { second.asked > 0 }
        second.answer()
        let opened = try #require(second.link.videos.first)
        await until { opened.lock.withLock { opened.closed } }
        #expect(!b.canShow)
        #expect(opened.lock.withLock { opened.closed })
        #expect(YoyoCapabilities.showable(scope: scope) == false)
        b.stop()

        // and the visit after that waits for the status again
        let third = Backend(scope: scope)
        let c = YoyoScreenSession(backend: third)
        c.start()
        await until { third.asked > 0 }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(third.link.videos.isEmpty)
        third.answer()
        c.stop()
    }
}
