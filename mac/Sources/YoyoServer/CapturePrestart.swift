#if os(macOS)
import Foundation
import ScreenCaptureKit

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
    /// How long a stream's capture stays running after the stream ended, for the same device's next open (the screen
    /// closed and opened again: `startCapture` is 35–100 ms on an M1 Pro, the whole wait for a warm open).
    static let linger: TimeInterval = 10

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
    /// `owner`: the session it is for (the device's newest); only that session's end drops it.
    private var pending: [String: (id: Int, owner: ObjectIdentifier, key: String, ready: DispatchSemaphore, started: Started?)] = [:]
    private var nextID = 0
    /// Per device: the capture of its last stream, still running until `linger` is over (`park`).
    private var parked: [String: (id: Int, started: Started)] = [:]

    /// ScreenCaptureKit's first capture in a process is slow (`startCapture` 571 ms vs 35–100 ms after, an M1 Pro,
    /// 2026-12-16: the first open after every restart showed its picture 751 ms after asking); a tiny screenshot at
    /// launch does that once, off the way. Only with the permission (no prompt) and a GUI session.
    static func warmUpCapture() {
        guard !warmedUp.value, CGPreflightScreenCaptureAccess(), SessionInfo.current().loggedIn else { return }
        warmedUp.set()
        Thread.detachNewThread {
            let t0 = Date()
            do {
                _ = try blocking(timeout: 10) {
                    let display = try await scDisplay(CGMainDisplayID())
                    let config = SCStreamConfiguration()
                    config.width = 64
                    config.height = 40
                    return try await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
                }
                log("capture: warmed up in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            } catch {
                log("capture: warm-up failed: \(error)")
            }
        }
    }
    private static let warmedUp = LockedFlag()

    /// A stream ended: its capture stays running `linger` seconds for this device's next open (`sessionOpened`,
    /// `take`), with an encoder warmed again; then it stops. A newer one replaces it.
    func park(device: String, frames: FrameStream, setup: Router.CaptureSetup) {
        guard frames.isRunning else { frames.stop(); return }
        frames.onTrace = nil
        frames.pointer = nil
        let started = Started(key: Self.key(setup), frames: frames, warm: setup.warmEncoder(ltr: true), setup: setup)
        lock.lock()
        nextID += 1
        let id = nextID
        let old = parked.updateValue((id, started), forKey: device)
        lock.unlock()
        old?.started.frames.stop()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.linger) { [self] in
            lock.lock()
            let gone = parked[device]?.id == id ? parked.removeValue(forKey: device) : nil
            lock.unlock()
            gone?.started.frames.stop()
        }
    }

    /// The device's parked capture, if it is still running (removed either way).
    private func unpark(device: String) -> Started? {
        lock.lock()
        let p = parked.removeValue(forKey: device)
        lock.unlock()
        guard let p else { return nil }
        guard p.started.frames.isRunning else { p.started.frames.stop(); return nil }
        return p.started
    }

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
    ///
    /// A phone ends its previous session a few seconds after the screen closed, so a reopen often comes before that
    /// end: what is waiting belongs to the newest session, and the older one's end leaves it alone.
    func sessionOpened(device: String, session: ObjectIdentifier) {
        // the capture of this device's last stream is still running: it is the one started ahead
        if let started = unpark(device: device) {
            lock.lock()
            if pending[device] != nil {
                pending[device]?.owner = session
                lock.unlock()
                started.frames.stop()
                return
            }
            nextID += 1
            let id = nextID
            // ready already (signalled twice like a start's: a semaphore made with a value traps when disposed below it)
            let ready = DispatchSemaphore(value: 0)
            ready.signal()
            ready.signal()
            pending[device] = (id, session, started.key, ready, started)
            lock.unlock()
            expire(device: device, id: id, display: started.setup.params.display)
            return
        }
        lock.lock()
        if pending[device] != nil { pending[device]?.owner = session; lock.unlock(); return }
        guard let query = lastQuery[device] else { lock.unlock(); return }
        nextID += 1
        let id = nextID
        let ready = DispatchSemaphore(value: 0)
        let req = HTTPRequest(method: "GET", path: "/stream", query: query, headers: [:], body: Data(), remote: nil)
        guard let setup = try? Router.captureSetup(req) else { lock.unlock(); return }
        let key = Self.key(setup)
        pending[device] = (id, session, key, ready, nil)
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
            expire(device: device, id: id, display: setup.params.display)
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// A capture started ahead and not asked for in `keep` seconds stops.
    private func expire(device: String, id: Int, display: CGDirectDisplayID) {
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.keep) { [self] in
            lock.lock()
            let unused = pending[device]?.id == id ? pending.removeValue(forKey: device)?.started : nil
            lock.unlock()
            if let unused {
                unused.frames.stop()
                log("display \(display): capture started ahead, not asked for in \(Int(Self.keep)) s; stopped")
            }
        }
    }

    /// The device's capture started ahead (or parked: a stream reopened in the same session) when it matches `setup`
    /// (waits for its start); nil: none (the caller starts its own). One that doesn't match is stopped.
    func take(device: String, setup: Router.CaptureSetup) -> Started? {
        lock.lock()
        guard let p = pending[device] else {
            lock.unlock()
            guard let parked = unpark(device: device) else { return nil }
            guard parked.key == Self.key(setup) else { parked.frames.stop(); return nil }
            return parked
        }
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

    /// The session ended without asking (or after): drop what is still waiting for it (not a newer session's).
    func sessionClosed(device: String, session: ObjectIdentifier) {
        lock.lock()
        let p = pending[device]?.owner == session ? pending.removeValue(forKey: device) : nil
        lock.unlock()
        guard let p else { return }
        DispatchQueue.global().async {
            p.ready.wait()
            p.started?.frames.stop()
        }
    }
}
#endif
