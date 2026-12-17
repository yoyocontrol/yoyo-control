import XCTest
import ScreenCaptureKit
@testable import YoyoServer

/// A stream's capture lingers for the same device's next open (CapturePrestart.park). Live: needs the Screen
/// Recording permission and a GUI session (skipped otherwise).
final class CaptureLingerTests: XCTestCase {
    func testAParkedCaptureIsTheNextOpensAndAnotherDevicesIsNot() throws {
        guard CGPreflightScreenCaptureAccess(), SessionInfo.current().loggedIn else {
            throw XCTSkip("no Screen Recording permission or GUI session here")
        }
        let req = HTTPRequest(method: "GET", path: "/stream", query: ["fps": "60"], headers: [:], body: Data(), remote: nil)
        let setup = try Router.captureSetup(req)
        let frames = FrameStream(setup.params, fps: setup.fps, showsCursor: !setup.options.cursorClient)
        try frames.start(fps: setup.fps)
        XCTAssertTrue(frames.isRunning)
        let prestart = CapturePrestart()
        prestart.park(device: "phone", frames: frames, setup: setup)
        XCTAssertNil(prestart.take(device: "other", setup: setup), "another device's open starts its own")
        prestart.sessionOpened(device: "phone", session: ObjectIdentifier(self))
        let t0 = Date()
        let taken = try XCTUnwrap(prestart.take(device: "phone", setup: setup))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.05, "no capture to start")
        XCTAssertTrue(taken.frames === frames && taken.frames.isRunning)
        XCTAssertNil(prestart.take(device: "phone", setup: setup), "taken once")
        taken.frames.stop()
        XCTAssertFalse(frames.isRunning)
        // a stopped capture is not parked
        prestart.park(device: "phone", frames: frames, setup: setup)
        XCTAssertNil(prestart.take(device: "phone", setup: setup))
    }

    /// The phone ends its last session a few seconds after the screen closed: a reopen before that end keeps its
    /// capture (2026-12-17 on 5G: the old end stopped it, the open waited 1.7 s).
    func testAnOlderSessionsEndLeavesTheNewOnesCapture() throws {
        guard CGPreflightScreenCaptureAccess(), SessionInfo.current().loggedIn else {
            throw XCTSkip("no Screen Recording permission or GUI session here")
        }
        let req = HTTPRequest(method: "GET", path: "/stream", query: ["fps": "60"], headers: [:], body: Data(), remote: nil)
        let setup = try Router.captureSetup(req)
        let frames = FrameStream(setup.params, fps: setup.fps, showsCursor: !setup.options.cursorClient)
        try frames.start(fps: setup.fps)
        let prestart = CapturePrestart()
        let old = NSObject(), new = NSObject()
        prestart.sessionOpened(device: "phone", session: ObjectIdentifier(old))  // nothing asked yet: nothing waits
        prestart.park(device: "phone", frames: frames, setup: setup)             // its stream ended
        prestart.sessionOpened(device: "phone", session: ObjectIdentifier(new))
        prestart.sessionClosed(device: "phone", session: ObjectIdentifier(old))
        let taken = try XCTUnwrap(prestart.take(device: "phone", setup: setup))
        XCTAssertTrue(taken.frames === frames && taken.frames.isRunning)
        // the newest session's own end does drop it
        prestart.park(device: "phone", frames: frames, setup: setup)
        prestart.sessionOpened(device: "phone", session: ObjectIdentifier(old))
        prestart.sessionClosed(device: "phone", session: ObjectIdentifier(old))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(frames.isRunning)
        withExtendedLifetime((old, new)) {}
    }
}
