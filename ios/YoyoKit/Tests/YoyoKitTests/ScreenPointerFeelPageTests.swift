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

    @Test func aSlowFingerTakesTheArrowAsFarEverywhereAndBackAgain() async throws {
        for at in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.3, y: 0.7), CGPoint(x: 0.12, y: 0.5), CGPoint(x: 0.03, y: 0.04), CGPoint(x: 0.95, y: 0.96)] {
            let pad = try await Pad(pointer: at)
            // (moving at once: held still first, it would drag)
            pad.down()
            let gain = ScreenTrackpad.curve(speed: 0, magnification: magnification(pad)), before = pad.loupe.drawn.tip
            let way = CGPoint(x: at.x > 0.5 ? -60 : 60, y: at.y > 0.5 ? -40 : 40)
            try await pad.move(way)
            let there = pad.loupe.drawn
            // (it glides on until it is this near the finger)
            #expect(abs(there.tip.x - before.x - way.x * gain) < 0.1 && abs(there.tip.y - before.y - way.y * gain) < 0.1, "\(there.tip) from \(before)")
            // what the arrow is on is where the pointer is
            let f = pad.picture.imageView.frame, p = pad.picture.pointer
            #expect(abs(there.focus.x - (f.minX + p.x * f.width)) < 0.01 && abs(there.focus.y - (f.minY + p.y * f.height)) < 0.01)
            #expect(p != at)
            pad.up()
            pad.down()
            try await pad.move(CGPoint(x: -way.x, y: -way.y))
            #expect(abs(pad.picture.pointer.x - at.x) * f.width < 0.3 && abs(pad.picture.pointer.y - at.y) * f.height < 0.3, "\(pad.picture.pointer), not \(at)")
            pad.up()
            pad.end()
        }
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
