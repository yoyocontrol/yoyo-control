import CoreGraphics
import QuartzCore
import Testing
import UIKit
@testable import YoyoCore
@testable import YoyoScreen

/// The same on the page: a finger's pan on `YoyoTrackpadView`, the picture with its loupe, the pointer that is sent.
@MainActor
@Suite("Pointer feel on the page", .serialized)
struct ScreenPointerFeelPageTests {
    typealias Pad = ScreenLoupeLingerTests.Pad

    private func magnification(_ pad: Pad) -> CGFloat {
        ScreenLoupe.magnification(picture: pad.picture.imageView.frame.size, displayWidth: pad.picture.trackpadDisplay.width)
    }

    @Test func aSlowFingerTakesThePointerAsFarEverywhereAndBackAgain() async throws {
        for at in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.3, y: 0.7), CGPoint(x: 0.12, y: 0.5), CGPoint(x: 0.03, y: 0.04), CGPoint(x: 0.95, y: 0.96)] {
            let pad = try await Pad(pointer: at)
            // (moving at once: held still first, it would drag)
            pad.down()
            let gain = ScreenTrackpad.curve(speed: 0, magnification: magnification(pad))
            let way = CGPoint(x: at.x > 0.5 ? -60 : 60, y: at.y > 0.5 ? -40 : 40)
            try await pad.move(way)
            let there = pad.loupe.drawn, f = pad.picture.imageView.frame, p = pad.picture.pointer
            #expect(abs((p.x - at.x) * f.width - way.x * gain) < 0.05 && abs((p.y - at.y) * f.height - way.y * gain) < 0.05, "\(p) from \(at)")
            // what the arrow is on is where the pointer is
            #expect(abs(there.focus.x - (f.minX + p.x * f.width)) < 0.01 && abs(there.focus.y - (f.minY + p.y * f.height)) < 0.01)
            pad.up()
            pad.down()
            try await pad.move(CGPoint(x: -way.x, y: -way.y))
            #expect(abs(pad.picture.pointer.x - at.x) * f.width < 0.05 && abs(pad.picture.pointer.y - at.y) * f.height < 0.05, "\(pad.picture.pointer), not \(at)")
            pad.up()
            pad.end()
        }
    }

    /// Pushed on again and again, each push lifted before the pointer has quite come after it: nothing of them is lost.
    @Test func pushesInQuickSuccessionAddUp() async throws {
        let pad = try await Pad(pointer: CGPoint(x: 0.5, y: 0.5))
        let gain = ScreenTrackpad.curve(speed: 0, magnification: magnification(pad)), f = pad.picture.imageView.frame
        for _ in 0..<10 {
            pad.down()
            pad.pan(.began, CGPoint(x: 6, y: 6))
            pad.pan(.changed, CGPoint(x: 12, y: 12))
            pad.pan(.ended, CGPoint(x: 12, y: 12))
            pad.up()
        }
        pad.down()
        let p = pad.picture.pointer
        #expect(abs((p.x - 0.5) * f.width - 120 * gain) < 0.05 && abs((p.y - 0.5) * f.height - 120 * gain) < 0.05, "\(p)")
        pad.up()
        pad.end()
    }

    /// A pan begins only some 10 points on. A slow finger that goes less far moves the pointer all the same: from 6 points
    /// on as it goes, less as it lifts; and a pan that begins after all goes on from there.
    @Test func aSlowPushTooSmallForAPanCountsToo() async throws {
        let pad = try await Pad(pointer: CGPoint(x: 0.5, y: 0.5))
        let gain = ScreenTrackpad.curve(speed: 0, magnification: magnification(pad)), f = pad.picture.imageView.frame, trackpad = pad.trackpad
        func went() -> CGPoint { CGPoint(x: (pad.picture.pointer.x - 0.5) * f.width / gain, y: (pad.picture.pointer.y - 0.5) * f.height / gain) }
        func creep(to way: CGFloat) async throws {
            pad.down()
            // (it never rests on the way, which would arm a drag: from side to side by more than a resting finger's wobble)
            for i in 1...12 {
                try await Task.sleep(for: .milliseconds(50))
                trackpad.fingerMoved(CGPoint(x: i == 12 ? 0 : i % 2 == 0 ? 1 : -1, y: way * CGFloat(i) / 12), at: CACurrentMediaTime())
            }
        }
        // 5 points up and down: as it lifts, and the loupe stays for the next
        for i in 1...2 {
            try await creep(to: -5)
            #expect(abs(went().y + 5 * CGFloat(i - 1)) < 0.05, "\(went())")
            pad.up()
            #expect(pad.loupe.visible && trackpad.loupeLingers)
            try await pad.rests()
            #expect(abs(went().y + 5 * CGFloat(i)) < 0.05 && abs(went().x) < 0.001, "\(went())")
        }
        // 9: before it lifts
        try await creep(to: -9)
        try await pad.rests()
        #expect(abs(went().y + 19) < 0.05, "\(went())")
        // on into a pan, whose own way starts anew (as it counts it)
        pad.pan(.began, CGPoint(x: 0, y: -1))
        pad.pan(.changed, CGPoint(x: 0, y: -11))
        try await pad.rests()
        #expect(abs(went().y + 29) < 0.05, "\(went())")
        pad.pan(.ended, CGPoint(x: 0, y: -11))
        pad.up()
        // a tap, however the finger rolls in it, and one held longer but still: no way
        pad.down()
        trackpad.fingerMoved(CGPoint(x: 4, y: 3), at: CACurrentMediaTime())
        pad.up(tap: true)
        pad.down()
        trackpad.fingerMoved(CGPoint(x: 1, y: 0.5), at: CACurrentMediaTime())
        try await Task.sleep(for: .milliseconds(700))
        pad.up()
        try await pad.rests()
        #expect(abs(went().y + 29) < 0.05 && abs(went().x) < 0.001, "\(went())")
        pad.end()
    }

    /// No loupe shows: the finger moves the pointer over the picture as it always did.
    @Test func aDragGoesAsItDid() async throws {
        let pad = try await Pad(pointer: CGPoint(x: 0.1, y: 0.1))
        pad.down()
        pad.up(tap: true)
        pad.down()
        pad.pan(.began, CGPoint(x: 1, y: 0))
        #expect(!pad.loupe.visible)
        pad.pan(.changed, CGPoint(x: 60, y: 30))
        try await Task.sleep(for: .seconds(1))
        let display = pad.picture.trackpadDisplay, f = pad.picture.imageView.frame, p = pad.picture.pointer
        let goes = ScreenTrackpad.moved(CGPoint(x: 0.1, y: 0.1), by: CGVector(dx: 60, dy: 30), display: display,
                                        gain: ScreenTrackpad.preciseGain * ScreenTrackpad.pictureFactor(display: display, picture: f.size))
        #expect(abs(p.x - goes.x) * f.width < 0.1 && abs(p.y - goes.y) * f.height < 0.1, "\(p), not \(goes)")
        pad.pan(.ended, CGPoint(x: 60, y: 30))
        pad.up()
        pad.end()
    }
}
