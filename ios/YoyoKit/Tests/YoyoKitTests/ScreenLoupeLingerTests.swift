import Foundation
import QuartzCore
import Testing
import UIKit
@testable import YoyoCore
@testable import YoyoScreen

/// The loupe once the fingers lifted (`ScreenLoupeLinger`, `YoyoTrackpadView`): it stays a moment for the next touch,
/// which takes it as it is, and goes at once for anything else.
@MainActor
@Suite("Loupe after the fingers lift", .serialized)
struct ScreenLoupeLingerTests {
    /// The one-finger pan, as far as it is told.
    final class Pan: UIPanGestureRecognizer {
        var now = UIGestureRecognizer.State.possible
        var moved = CGPoint.zero
        override var state: UIGestureRecognizer.State { get { now } set { now = newValue } }
        override func translation(in view: UIView?) -> CGPoint { moved }
        override func velocity(in view: UIView?) -> CGPoint { .zero }
    }

    /// A page in a window, controlling, whose trackpad is touched the way the touch observer tells it.
    @MainActor
    final class Pad {
        let page: ScreenStalledPageTests.Page
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        var picture: YoyoScreenPictureView { page.picture }
        var trackpad: YoyoTrackpadView { page.trackpad }
        var loupe: ScreenDropView { page.picture.loupe }

        init(pointer: CGPoint) async throws {
            page = try await ScreenStalledPageTests.Page()
            window.addSubview(page.picture)
            window.addSubview(page.trackpad)
            window.isHidden = false
            window.layoutIfNeeded()
            page.picture.pointer = pointer
        }

        func down() { trackpad.touchObserver.onFirstDown?() }

        /// The last finger lifts; `tap`: that was a tap.
        func up(tap: Bool = false) {
            trackpad.touchObserver.onAllUp?()
            if tap { trackpad.touchObserver.onTap?(1) } else { trackpad.touchObserver.onOtherTouch?() }
        }

        func pan(_ state: UIGestureRecognizer.State, _ moved: CGPoint) {
            let g = Pan()
            g.now = state
            g.moved = moved
            _ = trackpad.perform(NSSelectorFromString("trackpadPanned:"), with: g)
        }

        /// The finger down moves the pointer; it has come to rest.
        func move(_ by: CGPoint) async throws {
            pan(.began, CGPoint(x: by.x / 2, y: by.y / 2))
            pan(.changed, by)
            try await rests()
            pan(.ended, by)
        }

        /// Until the loupe is up and nothing of it moves any more, for a moment on end (a busy machine takes longer).
        func rests() async throws {
            var last = loupe.drawn, since = CACurrentMediaTime()
            let end = since + 10
            while CACurrentMediaTime() < min(since + 0.15, end) {
                try await Task.sleep(for: .milliseconds(10))
                let now = loupe.drawn
                if now.presence < 0.999 || hypot(now.tip.x - last.tip.x, now.tip.y - last.tip.y) > 0.001 { since = CACurrentMediaTime() }
                last = now
            }
        }

        /// A touch that moves the pointer and lifts, the loupe staying.
        func swipe(_ by: CGPoint = CGPoint(x: 12, y: 0)) async throws {
            down()
            try await move(by)
            up()
            #expect(loupe.visible && trackpad.loupeLingers)
        }

        /// Seconds until the loupe goes.
        func stays() async -> Double {
            let start = CACurrentMediaTime()
            await page.until { !self.loupe.visible }
            return CACurrentMediaTime() - start
        }

        /// It went, at once, and nothing of it is left to come.
        func gone(_ what: String) async {
            #expect(!loupe.visible && !trackpad.loupeLingers, "\(what)")
            await page.until { self.loupe.isHidden }
            #expect(loupe.isHidden, "\(what)")
        }

        func end() { page.session.stop(); window.isHidden = true }
    }

    static let middle = CGPoint(x: 0.5, y: 0.5)
    static let corner = CGPoint(x: 0.03, y: 0.04)

    @Test func itStaysOnlyForAPointerThatWasMovedLongerAtAnEdgeAndShortlyAfterATap() {
        var l = ScreenLoupeLinger()
        l.touched()
        let stays1 = l.lifted(at: 1)
        #expect(!stays1 && l.due(atEdge: true) == nil, "a tap by itself, a finger that rested")
        l.touched()
        l.movedPointer()
        #expect(l.due(atEdge: true) == nil, "a finger is down")
        let stays2 = l.lifted(at: 2)
        #expect(stays2)
        #expect(l.due(atEdge: false) == 2 + ScreenLoupe.linger && l.due(atEdge: true) == 2 + ScreenLoupe.edgeLinger)
        // put down and lifted again without moving: still the same go
        l.touched()
        #expect(l.due(atEdge: false) == nil)
        let stays3 = l.lifted(at: 3)
        #expect(stays3 && l.due(atEdge: false) == 3 + ScreenLoupe.linger)
        l.touched()
        let stays4 = l.lifted(at: 4)
        #expect(stays4)
        l.tap()
        #expect(l.due(atEdge: false) == 4 + ScreenLoupe.tapLinger && l.due(atEdge: true) == 4 + ScreenLoupe.tapLinger)
        // it went: the next one starts afresh
        l.ended()
        l.touched()
        let stays5 = l.lifted(at: 5)
        #expect(!stays5)
        #expect(ScreenLoupe.tapLinger < ScreenLoupe.linger && ScreenLoupe.linger < ScreenLoupe.edgeLinger)
    }

    @Test func afterAMoveItStaysAsItIsThenGoesByItself() async throws {
        for (pointer, seconds) in [(Self.middle, ScreenLoupe.linger), (Self.corner, ScreenLoupe.edgeLinger)] {
            let pad = try await Pad(pointer: pointer)
            try await pad.swipe()
            #expect(pad.loupe.atEdge == (pointer == Self.corner))
            let before = pad.loupe.drawn, start = CACurrentMediaTime()
            #expect(before.presence > 0.99)
            while CACurrentMediaTime() < start + seconds - 0.2 {
                let now = pad.loupe.drawn
                #expect(pad.loupe.visible && now.presence > 0.99)
                #expect(hypot(now.tip.x - before.tip.x, now.tip.y - before.tip.y) < 0.05 && abs(now.magnification - before.magnification) < 0.01)
                try await Task.sleep(for: .milliseconds(20))
            }
            let left = await pad.stays()
            #expect(left > 0.05 && left < 2, "\(left) s after \(seconds - 0.2)")
            await pad.gone("its time is up")
            pad.end()
        }
    }

    @Test func aFingerPutBackDownTakesItAsItIs() async throws {
        let pad = try await Pad(pointer: Self.corner)
        try await pad.swipe()
        for i in 0..<3 {
            try await Task.sleep(for: .milliseconds(400))
            let before = pad.loupe.drawn
            pad.down()
            #expect(pad.loupe.visible && !pad.trackpad.loupeLingers)
            // resting (the first one for longer than the loupe would have stayed): neither swelling up again nor moving
            // the arrow, still drawn to its corner
            let rests = CACurrentMediaTime() + (i == 0 ? ScreenLoupe.edgeLinger + 0.3 : 0.1)
            while CACurrentMediaTime() < rests {
                let now = pad.loupe.drawn
                #expect(pad.loupe.visible && now.presence > 0.99 && now.pull.x > 0.99 && now.pull.y > 0.99)
                #expect(hypot(now.tip.x - before.tip.x, now.tip.y - before.tip.y) < 0.05, "touch \(i)")
                try await Task.sleep(for: .milliseconds(10))
            }
            guard i > 0 else {
                pad.up()
                #expect(pad.loupe.visible && pad.trackpad.loupeLingers)
                continue
            }
            // and the arrow goes on from there, no faster than the finger takes it
            pad.pan(.began, CGPoint(x: 0, y: 1))
            var last = before.tip
            for step in 1...30 {
                pad.pan(.changed, CGPoint(x: 0, y: 1 + Double(step) * 0.2))
                try await Task.sleep(for: .milliseconds(10))
                let tip = pad.loupe.drawn.tip
                #expect(hypot(tip.x - last.x, tip.y - last.y) < 4, "touch \(i), step \(step)")
                last = tip
            }
            pad.pan(.ended, CGPoint(x: 0, y: 7))
            pad.up()
            #expect(pad.loupe.visible && pad.trackpad.loupeLingers)
        }
        pad.end()
    }

    @Test func aTapClicksAtOnceAndTheLoupeSoonGoes() async throws {
        let pad = try await Pad(pointer: Self.corner)
        // by itself: as before, it goes with the finger
        pad.down()
        #expect(pad.loupe.visible)
        pad.up(tap: true)
        await pad.gone("a tap by itself")
        // where it stayed: the click shows at once, it goes much sooner than it would have
        try await pad.swipe()
        pad.down()
        let rings = pad.picture.clickRings
        pad.up(tap: true)
        #expect(pad.picture.clickRings == rings + 1 && pad.loupe.visible)
        let left = await pad.stays()
        #expect(left > ScreenLoupe.tapLinger - 0.05 && left < ScreenLoupe.edgeLinger - 0.3, "\(left)")
        await pad.gone("after the tap")
        // and that tap leaves nothing for the next
        pad.down()
        pad.up(tap: true)
        await pad.gone("the next tap")
        pad.end()
    }

    @Test func anythingElseTakesItAwayAtOnceAndLeavesNoTimer() async throws {
        let ways: [(String, @MainActor (Pad) -> Void)] = [
            ("two fingers", { $0.down(); $0.trackpad.touchObserver.onFingerCount?(2) }),
            ("a drag", { $0.down(); $0.up(tap: true); $0.down(); $0.pan(.began, CGPoint(x: 5, y: 0)) }),
            ("the keyboard's tap", { $0.down(); $0.trackpad.quietenTap(); $0.up(tap: true) }),
            ("control lost", { pad in
                var status = pad.page.session.status!
                status.controller = .agent
                pad.page.session.apply(status)
                #expect(!pad.page.session.isControlling)
            }),
            ("the page left", { $0.page.session.stop() }),
            ("in the background", { $0.page.session.appDidEnterBackground() }),
            ("the picture hidden", { $0.picture.isHidden = true }),
            ("the picture faded out", { $0.picture.alpha = 0 }),
            ("the trackpad hidden", { $0.trackpad.isHidden = true }),
            ("the picture off the screen", { $0.picture.removeFromSuperview() }),
            ("the trackpad off the screen", { $0.trackpad.removeFromSuperview() }),
            ("another picture size", { $0.picture.frame.size.width = 300; $0.picture.layoutIfNeeded() }),
            ("no pointer any more", { $0.picture.applyCursor(ScreenCursorUpdate(x: 0.5, y: 0.5, visible: false, shapeId: nil, shape: nil)) }),
        ]
        // side by side: each waits for its loupe to come first
        let all = ways.map { what, way in
            Task { @MainActor in
                let pad = try await Pad(pointer: Self.middle)
                try await pad.swipe()
                way(pad)
                await pad.gone(what)
                pad.end()
            }
        }
        for t in all { try await t.value }
    }

    @Test func aFingerOnThePictureTakesItAway() async throws {
        let pad = try await Pad(pointer: Self.middle)
        try await pad.swipe()
        let observer = try #require((pad.picture.gestureRecognizers ?? []).compactMap { $0 as? ScreenTouchObserver }.first)
        observer.onFirstDown?()
        await pad.gone("a pinch, a tap on the picture")
        pad.end()
    }

    @Test func whileItStaysItFollowsTheComputersPointer() async throws {
        let pad = try await Pad(pointer: Self.middle)
        pad.picture.applyCursor(ScreenCursorUpdate(x: 0.5, y: 0.5, visible: true, shapeId: nil, shape: nil))
        try await pad.swipe()
        let here = try #require(pad.picture.currentPointer)
        // the computer has it where this phone put it, then someone moves it there
        pad.picture.applyCursor(ScreenCursorUpdate(x: here.x, y: here.y, visible: true, shapeId: nil, shape: nil))
        pad.picture.applyCursor(ScreenCursorUpdate(x: 0.7, y: 0.4, visible: true, shapeId: nil, shape: nil))
        #expect(pad.loupe.visible && pad.trackpad.loupeLingers)
        let f = pad.picture.imageView.frame, focus = pad.loupe.drawn.focus
        #expect(abs(focus.x - (f.minX + 0.7 * f.width)) < 0.01 && abs(focus.y - (f.minY + 0.4 * f.height)) < 0.01)
        let left = await pad.stays()
        #expect(left < 2)
        await pad.gone("its time is up")
        pad.end()
    }
}
