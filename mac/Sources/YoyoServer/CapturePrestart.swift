#if os(macOS)
import Foundation

/// A device's screen capture started when its link session opens, before it asks for video (docs/LINK.md「服务端：Mac」).
///
/// A session to this service is a phone or browser opening the screen, and its `video.open` comes a few hundred ms
/// later (Link's control stream, the page's own set-up). Starting ScreenCaptureKit takes ~150 ms on an idle M1 Pro
/// (the shareable content, then `startCapture`) and over a second on a loaded Mac; the encoder's first picture ~50 ms
/// more. Started at the session's opening with what that device asked for last time, both are done by the time it asks
/// again; a request that asks for something else starts its own capture as before, and an unused one stops after
/// `keep` seconds.
final class CapturePrestart: @unchecked Sendable {
    static let shared = CapturePrestart()

    /// How long a started capture waits for its `video.open`.
    static let keep: TimeInterval = 5

    struct Started {
        let key: String
        let frames: FrameStream
        let warm: WarmEncoder
        let setup: Router.CaptureSetup
    }

    private let lock = NSLock()
    /// Per device: the last `video.open` query of a display capture.
    private var lastQuery: [String: [String: String]] = [:]
    /// Per device: a capture starting or started; `ready` is signalled once `start` returned (`failed`: it threw).
    private var pending: [String: (id: Int, key: String, ready: DispatchSemaphore, started: Started?)] = [:]
    private var nextID = 0

    /// The settings a capture is made with (a request with the same key can take a capture started for another).
    static func key(_ s: Router.CaptureSetup) -> String {
        "\(s.params.display) \(s.params.maxWidth) \(s.fps) \(s.codec.rawValue) \(s.options.cursorClient)"
    }

    /// A display capture's `video.open` query, remembered for the device's next session.
    func remember(device: String, query: [String: String]) {
        lock.lock(); lastQuery[device] = query; lock.unlock()
    }

    /// The device's session opened: start what it asked for last time (nothing when it never asked, or when the
    /// query no longer makes a capture: a display gone).
    func sessionOpened(device: String) {
        lock.lock()
        guard let query = lastQuery[device], pending[device] == nil else { lock.unlock(); return }
        nextID += 1
        let id = nextID
        let ready = DispatchSemaphore(value: 0)
        let req = HTTPRequest(method: "GET", path: "/stream", query: query, headers: [:], body: Data(), remote: nil)
        guard let setup = try? Router.captureSetup(req) else { lock.unlock(); return }
        let key = Self.key(setup)
        pending[device] = (id, key, ready, nil)
        lock.unlock()
        let t = Thread { [self] in
            let frames = FrameStream(setup.params, fps: setup.fps, showsCursor: !setup.options.cursorClient)
            let warm = setup.warmEncoder(ltr: true)
            var started: Started?
            do {
                try frames.start(fps: setup.fps)
                started = Started(key: key, frames: frames, warm: warm, setup: setup)
            } catch {
                log("display \(setup.params.display): capture started ahead failed: \(error)")
            }
            lock.lock()
            if pending[device]?.id == id { pending[device]?.started = started }
            lock.unlock()
            ready.signal()
            ready.signal()  // `take` and `sessionClosed` each wait at most once
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.keep) { [self] in
                lock.lock()
                let unused = pending[device]?.id == id ? pending.removeValue(forKey: device)?.started : nil
                lock.unlock()
                if let unused {
                    unused.frames.stop()
                    log("display \(setup.params.display): capture started ahead, not asked for in \(Int(Self.keep)) s; stopped")
                }
            }
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// The device's capture started ahead when it matches `setup` (waits for its start); nil: none (the caller starts
    /// its own). One that doesn't match is stopped.
    func take(device: String, setup: Router.CaptureSetup) -> Started? {
        lock.lock()
        guard let p = pending[device] else { lock.unlock(); return nil }
        lock.unlock()
        p.ready.wait()
        lock.lock()
        let mine = pending[device]?.id == p.id ? pending.removeValue(forKey: device) : nil
        lock.unlock()
        guard let started = mine?.started else { return nil }
        guard started.key == Self.key(setup) else {
            started.frames.stop()
            return nil
        }
        return started
    }

    /// The session ended without asking (or after): drop what is still waiting.
    func sessionClosed(device: String) {
        lock.lock()
        let p = pending.removeValue(forKey: device)
        lock.unlock()
        guard let p else { return }
        DispatchQueue.global().async {
            p.ready.wait()
            p.started?.frames.stop()
        }
    }
}
#endif
