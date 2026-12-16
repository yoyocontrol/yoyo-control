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
        prestart.sessionOpened(device: "phone")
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
}
