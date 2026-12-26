import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd
import Testing
@testable import YoyoClipboard
@testable import YoyoCore
@testable import YoyoDirect
@testable import YoyoScreen

/// The Screen page's gestures as values: the three-finger drag and its lock, the trackpad's pointer and its
/// acceleration, the loupe, the page's layout, the gesture card's flag, the live playback while a finger is down, and
/// the input's wire shape.
@Suite("Screen gestures")
struct ScreenGestureTests {
    private let a = CGPoint(x: 0.3, y: 0.3)

    // MARK: Three-finger drag

    @Test func threeFingersDragFromWhereThePointerIs() {
        var drag = ScreenDrag()
        let b = CGPoint(x: 0.31, y: 0.32), c = CGPoint(x: 0.35, y: 0.35)
        // `down` at once (nothing waits for a hold), then the moves
        let v1 = drag.began(at: a)
        #expect(v1 == [.down(a)])
        #expect(drag.isPressed && drag.isDragging)
        let v2 = drag.moved(to: b)
        #expect(v2 == [.move(b)])
        let v3 = drag.moved(to: c)
        #expect(v3 == [.move(c)])
        // lifted: the button stays down for the lock's window
        let v4 = drag.ended(at: c, now: 10)
        #expect(v4 == [])
        #expect(drag.phase == .locked(at: c, until: 10 + ScreenDrag.lockWindow))
        #expect(drag.isPressed && drag.isLocked && !drag.isDragging)
        // the end again: nothing
        let v5 = drag.ended(at: c, now: 10.1)
        #expect(v5 == [])
        // not yet run out: nothing; then `up` where the pointer was
        let r1 = drag.expire(at: 10.5)
        #expect(r1 == [])
        let v6 = drag.expire(at: 10 + ScreenDrag.lockWindow)
        #expect(v6 == [.up(c)])
        #expect(drag.phase == .idle)
        let r2 = drag.expire(at: 20)
        #expect(r2 == [], "let go once")
        // idle: moves and ends do nothing
        let r3 = drag.moved(to: a)
        let r4 = drag.ended(at: a, now: 21)
        #expect(r3 == [] && r4 == [])
    }

    @Test func aTapThenATouchThatMovesDrags() {
        var t = ScreenTapToDrag()
        // a touch with no tap before it: not armed
        t.touched(at: 1)
        #expect(!t.armed)
        let r1 = t.take()
        #expect(!r1)
        // a tap, then a touch within the window: armed; it moves: it drags, once
        t.tapped(at: 2)
        t.touched(at: 2 + ScreenTapToDrag.window - 0.01)
        #expect(t.armed)
        let r2 = t.take()
        let r3 = t.take()
        #expect(r2 && !r3)
        // too late: a plain touch
        t.tapped(at: 5)
        t.touched(at: 5 + ScreenTapToDrag.window + 0.01)
        #expect(!t.armed)
        // landing far from the tap: a finger put down to move the pointer on, not a drag
        t.tapped(at: 6, location: CGPoint(x: 100, y: 100))
        t.touched(at: 6.1, location: CGPoint(x: 100 + ScreenTapToDrag.reach + 1, y: 100))
        #expect(!t.armed)
        t.tapped(at: 6.5, location: CGPoint(x: 100, y: 100))
        t.touched(at: 6.6, location: CGPoint(x: 120, y: 110))
        #expect(t.armed)
        // the tap counts once: the touch after the next one isn't armed by it
        t.tapped(at: 7)
        t.touched(at: 7.1)
        t.lifted()
        #expect(!t.armed)
        t.touched(at: 7.2)
        #expect(!t.armed)
        // a second finger (a scroll, a right-click) or three-finger drag disarms it
        t.tapped(at: 9)
        t.touched(at: 9.1)
        t.disarm()
        let r4 = t.take()
        #expect(!r4)
        // a clock running backwards: not armed
        t.tapped(at: 11)
        t.touched(at: 10)
        #expect(!t.armed)
    }

    // MARK: Drag lock

    /// A drag lifted at `now` with the pointer at `at`.
    private func lockedDrag(at: CGPoint, now: TimeInterval) -> ScreenDrag {
        var drag = ScreenDrag()
        _ = drag.began(at: a)
        _ = drag.moved(to: at)
        _ = drag.ended(at: at, now: now)
        return drag
    }

    @Test func aTouchHeldStillArmsADragThatMovingThenStarts() {
        var h = ScreenHoldToDrag()
        h.touched(at: 1)
        // not yet: the pointer may still start moving
        let early = h.check(at: 1 + ScreenHoldToDrag.delay - 0.01)
        #expect(!early)
        // a fingertip wobbling on its spot is at rest
        h.moved(CGPoint(x: 1, y: 0), at: 1.1)
        h.moved(CGPoint(x: 0, y: 1), at: 1.2)
        let armed = h.check(at: 1 + ScreenHoldToDrag.delay)
        let again = h.check(at: 2)
        #expect(armed && !again && h.armed)
        // armed, the finger may move as far as it likes: the pan begins and it drags, once
        h.moved(CGPoint(x: 80, y: 0), at: 2.1)
        let t1 = h.take()
        let t2 = h.take()
        #expect(t1 && !t2)
        // moving first: only the pointer moves, and the hold has no chance later in this touch
        h.touched(at: 10)
        h.moved(CGPoint(x: ScreenHoldToDrag.stillness + 1, y: 0), at: 10.1)
        let moved = h.check(at: 11)
        #expect(!moved && h.due == nil)
        let t3 = h.take()
        #expect(!t3)
        // the pan began before the hold: no hold this touch
        h.touched(at: 20)
        let t4 = h.take()
        let late = h.check(at: 21)
        #expect(!t4 && !late)
        // a second finger, or the lift, cancels it; nonsense offsets don't arm it
        h.touched(at: 30)
        h.cancel()
        let cancelled = h.check(at: 31)
        h.touched(at: 40)
        h.moved(CGPoint(x: CGFloat.nan, y: 0), at: 40.1)
        let nonsense = h.check(at: 41)
        #expect(!cancelled && !nonsense)
        // held and released without moving is no tap: the spotter's limit is the hold's delay
        #expect(ScreenTapSpotter.maxDuration == ScreenHoldToDrag.delay)
        // a deliberate "tap, then touch" (a double tap's tempo) still arms the tap's drag
        var t = ScreenTapToDrag()
        t.tapped(at: 50)
        t.touched(at: 50.25)
        #expect(t.armed)
    }

    @Test func aFingerCreepingSlowlyNeverArmsAHold() {
        // the start of a fine pointer move: 5 pt over 0.6 s, under the pan's start and within `stillness`
        var h = ScreenHoldToDrag()
        h.touched(at: 0)
        var armed = false
        for i in 1...60 {
            let t = Double(i) * 0.01
            h.moved(CGPoint(x: CGFloat(t) * 8, y: 0), at: t)
            armed = armed || h.check(at: t)
        }
        #expect(!armed)
        // it stops: once it has rested `restTime` the hold arms (later than `delay`)
        let due = h.due ?? 0
        #expect(due > 0.6 && due <= 0.6 + ScreenHoldToDrag.restTime)
        let notYet = h.check(at: due - 0.01)
        let now = h.check(at: due)
        #expect(!notYet && now)
        // shifting on its spot puts the moment off, then it arms
        var g = ScreenHoldToDrag()
        g.touched(at: 0)
        g.moved(CGPoint(x: 0, y: 3), at: 0.4)
        #expect(g.due == 0.4 + ScreenHoldToDrag.restTime)
        let early = g.check(at: ScreenHoldToDrag.delay)
        let later = g.check(at: 0.4 + ScreenHoldToDrag.restTime)
        #expect(!early && later)
    }

    @Test func onlyTapsTheSpotterSawClick() {
        var g = ScreenTapGate()
        // a tap: its recognizer's answer clicks, once
        g.tapped(fingers: 1, at: 1)
        let a1 = g.single(fingers: 1, at: 1.3)
        let a2 = g.single(fingers: 1, at: 1.31)
        #expect(a1 && !a2)
        // a quick short move the single-tap recognizer took for a tap: no click
        g.other(at: 2)
        let b = g.single(fingers: 1, at: 2.3)
        #expect(!b)
        // a tap, then a touch that moved: the tap still clicks (its answer comes while the second touch goes on)
        g.tapped(fingers: 1, at: 3)
        g.other(at: 3.4)
        let c = g.single(fingers: 1, at: 3.45)
        #expect(c)
        // two taps: a double click (each tap once: no single click after it)
        g.tapped(fingers: 1, at: 4)
        g.tapped(fingers: 1, at: 4.2)
        let d1 = g.double(at: 4.25)
        let d2 = g.single(fingers: 1, at: 4.3)
        #expect(d1 && !d2)
        // a tap and a touch that moved: no double click
        g.tapped(fingers: 1, at: 5)
        g.other(at: 5.2)
        let e = g.double(at: 5.25)
        #expect(!e)
        // two fingers: only the two-finger recognizer's answer
        g.tapped(fingers: 2, at: 6)
        let f1 = g.single(fingers: 1, at: 6.1)
        let f2 = g.single(fingers: 2, at: 6.1)
        #expect(!f1 && f2)
        // a drag took the tap before it; a stale answer doesn't click
        g.tapped(fingers: 1, at: 7)
        g.drop()
        let h = g.single(fingers: 1, at: 7.3)
        #expect(!h)
        g.tapped(fingers: 1, at: 8)
        let i = g.single(fingers: 1, at: 8 + ScreenTapGate.maxAge + 0.1)
        #expect(!i)
    }

    @Test func threeFingersBackWithinTheWindowCarryOnTheSameDrag() {
        let b = CGPoint(x: 0.5, y: 0.4), c = CGPoint(x: 0.7, y: 0.45)
        var drag = lockedDrag(at: b, now: 10)
        // touched again in time: the lock holds while the fingers rest, however long
        let r1 = drag.touched(at: 10.5)
        #expect(r1 == [])
        #expect(drag.phase == .locked(at: b, until: nil))
        #expect(drag.lockedUntil == nil)
        let r2 = drag.expire(at: 15)
        #expect(r2 == [], "resting fingers hold it open")
        // they move: the same drag from where its pointer is, no new `down`
        let v1 = drag.began(at: a)
        #expect(v1 == [])
        #expect(drag.phase == .dragging(at: b))
        let v2 = drag.moved(to: c)
        #expect(v2 == [.move(c)])
        // and lift again: another window
        let v3 = drag.ended(at: c, now: 16)
        #expect(v3 == [])
        #expect(drag.lockedUntil == 16 + ScreenDrag.lockWindow)
    }

    @Test func anythingElseOnALockedDragLetsGoWhereThePointerIs() {
        let b = CGPoint(x: 0.5, y: 0.4)
        // a tap (touched, lifted) / a one-finger move / a scroll
        var drag = lockedDrag(at: b, now: 10)
        _ = drag.touched(at: 10.2)
        let v1 = drag.released()
        #expect(v1 == [.up(b)])
        #expect(drag.phase == .idle)
        let r1 = drag.released()
        #expect(r1 == [], "let go once")
        // a lock still running down (no touch seen): a release lets go too
        drag = lockedDrag(at: b, now: 10)
        let r2 = drag.released()
        #expect(r2 == [.up(b)])
        // locked: moves without three fingers beginning do nothing
        drag = lockedDrag(at: b, now: 10)
        let r3 = drag.moved(to: a)
        #expect(r3 == [])
    }

    @Test func aLockRunsOutWhenNoFingerComesBack() {
        let b = CGPoint(x: 0.5, y: 0.4)
        var drag = lockedDrag(at: b, now: 10)
        let r1 = drag.expire(at: 10.79)
        #expect(r1 == [])
        let r2 = drag.expire(at: 10.81)
        #expect(r2 == [.up(b)])
        // a touch after the window (the timer was late) lets go first, then is an ordinary touch
        drag = lockedDrag(at: b, now: 10)
        let r3 = drag.touched(at: 11)
        #expect(r3 == [.up(b)])
        #expect(drag.phase == .idle)
        let r4 = drag.touched(at: 11)
        #expect(r4 == [], "nothing locked: a touch does nothing")
        // three fingers after that start a new drag
        let r5 = drag.began(at: a)
        #expect(r5 == [.down(a)])
    }

    @Test func anInterruptedDragLiftsTheButtonWhereThePointerWas() {
        var drag = ScreenDrag()
        let r1 = drag.cancelled()
        #expect(r1 == [], "nothing pressed: nothing to lift")
        let b = CGPoint(x: 0.4, y: 0.4)
        _ = drag.began(at: a)
        _ = drag.moved(to: b)
        let v1 = drag.cancelled()
        #expect(v1 == [.up(b)])
        let v2 = drag.cancelled()
        #expect(v2 == [])
        // a locked one, and one held open by resting fingers
        drag = lockedDrag(at: b, now: 10)
        let v3 = drag.cancelled()
        #expect(v3 == [.up(b)])
        drag = lockedDrag(at: b, now: 10)
        _ = drag.touched(at: 10.1)
        let v4 = drag.cancelled()
        #expect(v4 == [.up(b)])
        // a new drag while one was dragging lifts the old one first
        _ = drag.began(at: a)
        _ = drag.moved(to: b)
        let v5 = drag.began(at: a)
        #expect(v5 == [.up(b), .down(a)])
    }

    // MARK: Trackpad

    @Test func theTrackpadMovesThePointerByTheGainInDisplayPoints() {
        let display = CGSize(width: 1500, height: 1000)
        let p = ScreenTrackpad.moved(CGPoint(x: 0.5, y: 0.5), by: CGVector(dx: 100, dy: -40), display: display, gain: 1.5)
        #expect(abs(p.x - 0.6) < 1e-9 && abs(p.y - 0.44) < 1e-9)
        // kept on the display
        let edge = ScreenTrackpad.moved(CGPoint(x: 0.95, y: 0.02), by: CGVector(dx: 500, dy: -500), display: display, gain: 1.5)
        #expect(edge == CGPoint(x: 1, y: 0))
        // no display size: it stays put
        #expect(ScreenTrackpad.moved(a, by: CGVector(dx: 10, dy: 10), display: .zero, gain: 1.5) == a)
        #expect(ScreenTrackpad.clamp(CGPoint(x: CGFloat.nan, y: 2)) == CGPoint(x: 0.5, y: 1))
    }

    @Test func theCurveIsPreciseSlowOneAtANormalSpeedAndFarFast() {
        // slow: fine, flat below the precise speed
        #expect(ScreenTrackpad.curve(speed: 0) == ScreenTrackpad.preciseGain)
        #expect(ScreenTrackpad.curve(speed: ScreenTrackpad.preciseSpeed) == ScreenTrackpad.preciseGain)
        #expect(abs(ScreenTrackpad.curve(speed: 20) - 0.55) < 1e-9)
        // the pointer tracks the finger over the picture at a normal speed
        #expect(abs(ScreenTrackpad.curve(speed: ScreenTrackpad.normalSpeed) - 1) < 1e-9)
        // far when fast, flat above the top
        #expect(abs(ScreenTrackpad.curve(speed: ScreenTrackpad.fastSpeed) - ScreenTrackpad.fastGain) < 1e-9)
        #expect(ScreenTrackpad.curve(speed: 5000) == ScreenTrackpad.fastGain)
        #expect(abs(ScreenTrackpad.fastGain - 2.6) < 1e-9)
        // unknown or negative speeds count as still
        #expect(ScreenTrackpad.curve(speed: .nan) == ScreenTrackpad.preciseGain)
        #expect(ScreenTrackpad.curve(speed: -300) == ScreenTrackpad.preciseGain)
        #expect(ScreenTrackpad.curve(speed: .infinity) == ScreenTrackpad.preciseGain)
    }

    @Test func theCurveRisesSmoothlyAndNeverFalls() {
        let speeds = stride(from: 26.0, through: 1399.0, by: 1.0).map { CGFloat($0) }
        let gains = speeds.map { ScreenTrackpad.curve(speed: $0) }
        #expect(zip(gains, gains.dropFirst()).allSatisfy { $0 < $1 })
        // continuous: no jump between neighbouring speeds, nor at either end of the rise
        #expect(zip(gains, gains.dropFirst()).allSatisfy { $1 - $0 < 0.01 })
        #expect(ScreenTrackpad.curve(speed: 25.5) - ScreenTrackpad.preciseGain < 0.001)
        #expect(ScreenTrackpad.fastGain - ScreenTrackpad.curve(speed: 1399) < 0.001)
    }

    @Test func theGainIsRelativeToThePicture() {
        let display = CGSize(width: 1728, height: 1117)
        let landscape = CGSize(width: 870, height: 562), portrait = CGSize(width: 440, height: 284)
        #expect(abs(ScreenTrackpad.pictureFactor(display: display, picture: landscape) - 1728.0 / 870) < 1e-9)
        #expect(ScreenTrackpad.pictureFactor(display: display, picture: .zero) == 1)
        #expect(ScreenTrackpad.pictureFactor(display: .zero, picture: landscape) == 1)
        // at a normal speed one phone point is one picture point
        let normal = ScreenTrackpad.gain(speed: ScreenTrackpad.normalSpeed, display: display, picture: portrait)
        #expect(abs(normal - 1728.0 / 440) < 1e-9)
        // the setting scales it all; nonsense counts as 1
        let base = ScreenTrackpad.gain(speed: 300, display: display, picture: landscape)
        #expect(abs(ScreenTrackpad.gain(speed: 300, display: display, picture: landscape, scale: 2) - 2 * base) < 1e-9)
        #expect(ScreenTrackpad.gain(speed: 300, display: display, picture: landscape, scale: -1) == base)
        #expect(ScreenTrackpad.gain(speed: 300, display: display, picture: landscape, scale: .nan) == base)
    }

    @Test func aSwipeAcrossThePhoneCrossesTheDisplay() {
        let display = CGSize(width: 1728, height: 1117)
        // landscape: a 900-pt swipe at 300 pt/s over an 870-pt picture reaches across the whole display
        let landscape = ScreenTrackpad.gain(speed: 300, display: display, picture: CGSize(width: 870, height: 562))
        #expect(900 * landscape >= display.width)
        let crossed = ScreenTrackpad.moved(CGPoint(x: 0, y: 0.5), by: CGVector(dx: 900, dy: 0), display: display, gain: landscape)
        #expect(crossed.x == 1)
        // portrait: a 400-pt swipe over the pad at 300 pt/s, a 440-pt picture: at least 90 % of it
        let portrait = ScreenTrackpad.gain(speed: 300, display: display, picture: CGSize(width: 440, height: 284))
        #expect(400 * portrait >= 0.9 * display.width)
        // slow still means fine: under one picture point per phone point
        #expect(ScreenTrackpad.curve(speed: 20) * 870 < 870)
    }

    // MARK: Finger speed

    @Test func theFingersSpeedIsItsPathOverTheLastMoment() {
        var f = ScreenFingerSpeed()
        f.reset(at: CGPoint(x: 100, y: 100), time: 1)
        #expect(f.speed == 0, "just down: at rest")
        #expect(f.location == CGPoint(x: 100, y: 100))
        // 300 pt/s to the right, a sample every 1/120 s
        for i in 1...12 { f.add(CGPoint(x: 100 + 2.5 * CGFloat(i), y: 100), at: 1 + Double(i) / 120) }
        #expect(abs(f.speed - 300) < 1)
        #expect(f.samples.count <= 7, "only the last moment is kept")
        // the path, not the displacement: a zigzag counts every leg
        var z = ScreenFingerSpeed()
        z.reset(at: .zero, time: 0)
        for i in 1...8 { z.add(CGPoint(x: i % 2 == 0 ? 0 : 3, y: 0), at: Double(i) / 200) }
        #expect(abs(z.speed - 600) < 1)
        // sub-point moves keep their precision
        var s = ScreenFingerSpeed()
        s.reset(at: .zero, time: 0)
        for i in 1...10 { s.add(CGPoint(x: 0.1 * CGFloat(i), y: 0), at: Double(i) / 240) }
        #expect(abs(s.speed - 24) < 0.5)
    }

    @Test func aFingerThatPausedStartsSlowAndBadSamplesAreIgnored() {
        var f = ScreenFingerSpeed()
        f.reset(at: .zero, time: 0)
        for i in 1...10 { f.add(CGPoint(x: 10 * CGFloat(i), y: 0), at: Double(i) / 100) }
        #expect(abs(f.speed - 1000) < 1)
        // still for a second (no samples), then a point: the pause is in the path's time
        f.add(CGPoint(x: 101, y: 0), at: 1.1)
        #expect(f.speed < 2)
        // out of order, NaN: ignored
        let before = f.speed
        f.add(CGPoint(x: 500, y: 0), at: 0.5)
        f.add(CGPoint(x: CGFloat.nan, y: 0), at: 1.2)
        #expect(f.speed == before && f.location == CGPoint(x: 101, y: 0))
        // a first move right after landing isn't taken for a flick
        var g = ScreenFingerSpeed()
        g.reset(at: .zero, time: 0)
        g.add(CGPoint(x: 2, y: 0), at: 0.002)
        #expect(g.speed <= 2 / ScreenFingerSpeed.minSpan + 1e-6)
        // reset: nothing known
        g.reset()
        #expect(g.speed == 0 && g.location == nil)
        g.add(CGPoint(x: 5, y: 5), at: 3)
        #expect(g.speed == 0, "one sample: at rest")
    }

    // MARK: Finger smoothing

    @Test func aSlowFingersTremorIsSmoothedAway() {
        var f = ScreenFingerSmoother()
        f.reset(at: CGPoint(x: 100, y: 100), time: 0)
        // creeping right at 10 pt/s with a ±1 pt wobble across, a sample every 1/120 s
        var worst: CGFloat = 0
        for i in 1...240 {
            let t = Double(i) / 120
            let wobble: CGFloat = i % 2 == 0 ? 1 : -1
            let p = f.add(CGPoint(x: 100 + 10 * CGFloat(t), y: 100 + wobble), at: t, speed: 10)
            if i > 60 { worst = max(worst, abs(p.y - 100)) }
        }
        #expect(worst < 0.2, "the wobble mostly gone: \(worst)")
        // and it keeps up: under a point behind
        let lag = 100 + 10 * 2 - f.location!.x
        #expect(lag > 0 && lag < 1, "lag \(lag)")
    }

    @Test func aFastFingerIsSmoothedLittle() {
        var f = ScreenFingerSmoother()
        f.reset(at: .zero, time: 0)
        // 1400 pt/s for a quarter second
        var p = CGPoint.zero
        for i in 1...30 { p = f.add(CGPoint(x: 1400 * Double(i) / 120, y: 0), at: Double(i) / 120, speed: 1400) }
        let lag = 1400 * 30 / 120 - p.x
        #expect(lag > 0 && lag <= ScreenFingerSmoother.maxLag + 0.5, "lag \(lag)")
        #expect(ScreenFingerSmoother.maxLag < 3)
    }

    @Test func theSmootherIgnoresBadSamplesAndStartsAfresh() {
        var f = ScreenFingerSmoother()
        // nothing yet: the first sample is taken as it is
        #expect(f.add(CGPoint(x: 5, y: 6), at: 1, speed: 0) == CGPoint(x: 5, y: 6))
        let before = f.add(CGPoint(x: 6, y: 6), at: 1.01, speed: 0)
        // same time, older, NaN, unknown speed: nothing moves (or a still finger's cutoff)
        #expect(f.add(CGPoint(x: 50, y: 50), at: 1.01, speed: 0) == before)
        #expect(f.add(CGPoint(x: 50, y: 50), at: 0.5, speed: 0) == before)
        #expect(f.add(CGPoint(x: CGFloat.nan, y: 0), at: 2, speed: 0) == before)
        let slow = f
        var nanSpeed = f
        _ = f.add(CGPoint(x: 7, y: 6), at: 1.02, speed: 0)
        _ = nanSpeed.add(CGPoint(x: 7, y: 6), at: 1.02, speed: .nan)
        #expect(nanSpeed == f && slow != f)
        // a long pause: the next sample is (nearly) taken as it is
        let late = f.add(CGPoint(x: 20, y: 6), at: 10, speed: 0)
        #expect(abs(late.x - 20) < 0.1)
        f.reset(at: CGPoint(x: 1, y: 1), time: 11)
        #expect(f.location == CGPoint(x: 1, y: 1))
    }

    @MainActor @Test func everyPointerShapeGrowsByTheArrowsFactor() {
        // a 1117-pt-tall display drawn 252 pt tall: the 40-pt arrow image comes out exactly `minPointerHeight` tall
        let display: CGFloat = 1117, screen: CGFloat = 252
        let g = YoyoScreenPictureView.pointerGrow(shapeHeight: 40 / 1117, screenHeight: screen, displayHeight: display)
        #expect(abs(40 / display * screen * g - YoyoScreenPictureView.minPointerHeight) < 1e-9)
        // the 22-pt I-beam grows by the same factor: about half the arrow, not as tall as it
        let ibeam = YoyoScreenPictureView.pointerGrow(shapeHeight: 22 / 1117, screenHeight: screen, displayHeight: display)
        #expect(ibeam == g)
        #expect(22 / display * screen * ibeam < 12)
        // drawn big enough already: as it is
        #expect(YoyoScreenPictureView.pointerGrow(shapeHeight: 40 / 1117, screenHeight: 1117, displayHeight: display) == 1)
        // the display's size unknown: each shape on its own
        let alone = YoyoScreenPictureView.pointerGrow(shapeHeight: 0.02, screenHeight: 250, displayHeight: nil)
        #expect(abs(0.02 * 250 * alone - YoyoScreenPictureView.minPointerHeight) < 1e-9)
        #expect(YoyoScreenPictureView.pointerGrow(shapeHeight: 0, screenHeight: 250, displayHeight: nil) == 1)
    }

    @Test func theMacsPointerCountsAsCaughtUpOnlyWhenItIsWhereThePhoneSentIt() {
        let display = CGSize(width: 1728, height: 1117)
        let sent = CGPoint(x: 0.5, y: 0.5)
        // within a pixel or two (the Mac rounds): there
        #expect(YoyoScreenPictureView.caughtUp(server: CGPoint(x: 0.5 + 1.5 / 1728, y: 0.5 - 1 / 1117), local: sent, display: display))
        // a few points behind (its answer to an earlier, slow move): not yet
        #expect(!YoyoScreenPictureView.caughtUp(server: CGPoint(x: 0.5 - 5 / 1728, y: 0.5), local: sent, display: display))
        #expect(!YoyoScreenPictureView.caughtUp(server: CGPoint(x: 0.5, y: 0.5 + 4 / 1117), local: sent, display: display))
        // display unknown: taken as 1000 points
        #expect(YoyoScreenPictureView.caughtUp(server: CGPoint(x: 0.5005, y: 0.5), local: sent, display: .zero))
        #expect(!YoyoScreenPictureView.caughtUp(server: CGPoint(x: 0.504, y: 0.5), local: sent, display: .zero))
    }

    // MARK: Edge move

    @Test func aDraggingFingerNearAnEdgeKeepsThePointerGoing() {
        let bounds = CGRect(x: 0, y: 0, width: 932, height: 430)
        let w: CGFloat = 870
        // the middle: nothing
        #expect(ScreenEdgeMove.velocity(finger: CGPoint(x: 466, y: 215), bounds: bounds, pictureWidth: w) == .zero)
        #expect(ScreenEdgeMove.velocity(finger: CGPoint(x: ScreenEdgeMove.band, y: 215), bounds: bounds, pictureWidth: w) == .zero)
        // into the right band: rightwards, faster the deeper
        let shallow = ScreenEdgeMove.velocity(finger: CGPoint(x: 932 - 30, y: 215), bounds: bounds, pictureWidth: w)
        let deep = ScreenEdgeMove.velocity(finger: CGPoint(x: 932 - 5, y: 215), bounds: bounds, pictureWidth: w)
        #expect(shallow.dx > 0 && deep.dx > shallow.dx && shallow.dy == 0)
        // at the edge (and past it): the top speed
        let edge = ScreenEdgeMove.velocity(finger: CGPoint(x: 932, y: 215), bounds: bounds, pictureWidth: w)
        #expect(abs(edge.dx - ScreenEdgeMove.maxRate * w) < 1e-9)
        #expect(ScreenEdgeMove.velocity(finger: CGPoint(x: 940, y: 215), bounds: bounds, pictureWidth: w) == edge)
        // the top-left corner: both axes, each on its own
        let corner = ScreenEdgeMove.velocity(finger: CGPoint(x: 10, y: 20), bounds: bounds, pictureWidth: w)
        #expect(corner.dx < 0 && corner.dy < 0 && corner.dx < corner.dy)
        // nonsense: nothing
        #expect(ScreenEdgeMove.velocity(finger: CGPoint(x: CGFloat.nan, y: 0), bounds: bounds, pictureWidth: w) == .zero)
        #expect(ScreenEdgeMove.velocity(finger: CGPoint(x: 0, y: 0), bounds: bounds, pictureWidth: 0) == .zero)
        #expect(ScreenEdgeMove.velocity(finger: .zero, bounds: CGRect(x: 0, y: 0, width: 50, height: 50), pictureWidth: w) == .zero)
        // in display points (the picture's factor): 1.2 display widths a second at the edge
        let factor = ScreenTrackpad.pictureFactor(display: CGSize(width: 1728, height: 1117), picture: CGSize(width: w, height: 562))
        #expect(abs(edge.dx * factor - 1.2 * 1728) < 1e-6)
    }

    // MARK: Loupe and layout

    @Test func theLoupeMagnifiesTowardsTheMacsOwnSize() {
        // a 1728-pt display drawn 384 pt wide (portrait): 0.5 phone pt per display pt, 2.25×
        let phone = CGSize(width: 384, height: 248)
        let mac = ScreenLoupe.magnification(picture: phone, displayWidth: 1728)
        #expect(abs(mac * 384 / 1728 - ScreenLoupe.targetScale) < 1e-9)
        #expect(abs(mac - 2.25) < 1e-9)
        // drawn big already: the minimum; drawn tiny: the maximum; unknown display or picture: the minimum
        #expect(ScreenLoupe.magnification(picture: CGSize(width: 1000, height: 600), displayWidth: 1000) == ScreenLoupe.minMagnification)
        #expect(ScreenLoupe.magnification(picture: CGSize(width: 100, height: 60), displayWidth: 5000) == ScreenLoupe.maxMagnification)
        #expect(ScreenLoupe.magnification(picture: phone, displayWidth: 0) == ScreenLoupe.minMagnification)
        #expect(ScreenLoupe.magnification(picture: .zero, displayWidth: 1728) == ScreenLoupe.minMagnification)
    }

    @Test func theLoupeReachesALegibleSizeOnBigDisplays() {
        // portrait phone pictures of 16:10-ish and 16:9 displays: the target is reached (3456: 4.5×, 3840: 5×) and in bounds
        for picture in [CGSize(width: 384, height: 248), CGSize(width: 402, height: 226), CGSize(width: 440, height: 248)] {
            for width: CGFloat in [3456, 3840, 2560] {
                let m = ScreenLoupe.magnification(picture: picture, displayWidth: width)
                #expect(abs(m * picture.width / width - ScreenLoupe.targetScale) < 1e-9)
                #expect(m >= ScreenLoupe.minMagnification && m <= ScreenLoupe.maxMagnification)
            }
        }
        let phone = CGSize(width: 384, height: 248)
        #expect(abs(ScreenLoupe.magnification(picture: phone, displayWidth: 3456) - 4.5) < 1e-9)
        #expect(abs(ScreenLoupe.magnification(picture: phone, displayWidth: 3840) - 5) < 1e-9)
        // 3840×2160 at 150 % reported in its logical points (2560 wide): 0.5 pt per logical point
        #expect(abs(ScreenLoupe.magnification(picture: phone, displayWidth: 2560) - 2560.0 / 768) < 1e-9)
    }

    @Test func theLoupeIsSeventyPercentOfThePicturesShortSide() {
        // portrait phone (~248 pt high: ~174), landscape phone and iPad (capped), tiny (floored)
        let cases: [(CGSize, CGFloat)] = [
            (CGSize(width: 384, height: 248), 173.6), (CGSize(width: 402, height: 226), 158.2),
            (CGSize(width: 956, height: 538), 200), (CGSize(width: 1194, height: 672), 200),
            (CGSize(width: 100, height: 60), 100), (CGSize(width: 250, height: 200), 140),
        ]
        for (picture, expected) in cases {
            let d = ScreenLoupe.diameter(picture: picture)
            #expect(abs(d - expected) < 1e-9)
            #expect(d >= 100 && d <= 200)
            #expect(abs(ScreenDrop.radius(picture: picture) * 2 - d * ScreenDrop.sizeScale) < 1e-9)
        }
    }

    @Test func theDropMagnifiesItsMiddleEvenlyAndItsBevelRefractsWhatIsAroundIt() {
        // the bevel's pull: 0 where it starts (level: no crease against the flat middle), 1 at the rim, only rising,
        // steeper and steeper outwards, but finite at the rim
        #expect(ScreenDrop.profile(0) == 0)
        #expect(abs(ScreenDrop.profile(1) - 1) < 1e-12)
        #expect(ScreenDrop.profile(1e-4) < 1e-6)
        var last = -1.0, lastStep = 0.0
        for i in 0...100 {
            let v = ScreenDrop.profile(Double(i) / 100)
            #expect(v > last)
            if i > 0 { #expect(v - last >= lastStep - 1e-12); lastStep = v - last }
            last = v
        }
        #expect(lastStep < 0.1)
        #expect(ScreenDrop.bevelPosition(ScreenDrop.flatRadius) == 0 && abs(ScreenDrop.bevelPosition(1) - 1) < 1e-9)
        // the shape agrees: the middle shows what is under the pointer, evenly magnified out to the bevel
        var motion = ScreenDropMotion()
        motion.aim(at: CGPoint(x: 100, y: 80))
        motion.setVisible(true, animated: false)
        let r = 70.0, m = 3.5
        let shape = motion.shape(radius: CGFloat(r), magnification: CGFloat(m))
        #expect(shape.refraction == ScreenDrop.refraction(magnification: m) && shape.presence == 1)
        #expect(shape.source(at: CGPoint(x: 100, y: 80)) == CGPoint(x: 100, y: 80))
        let near = shape.source(at: CGPoint(x: 120, y: 80))
        #expect(abs(near.x - (100 + 20 / m)) < 1e-9)
        let flatEdge = shape.source(at: CGPoint(x: 100 + ScreenDrop.flatRadius * r, y: 80))
        #expect(abs(flatEdge.x - (100 + ScreenDrop.flatRadius * r / m)) < 1e-9)
        // the rim shows the picture from beyond the drop (squeezed into the bevel); outside, the picture itself
        let rim = shape.source(at: CGPoint(x: 100 + r * 0.999999, y: 80))
        let rimError = abs(rim.x - (100 + r * (1 + ScreenDrop.rimReach)))
        #expect(rimError < 0.01, "\(rimError)")
        #expect(abs(shape.rho(at: CGPoint(x: 170, y: 80)) - 1) < 1e-9)
        #expect(shape.source(at: CGPoint(x: 171, y: 80)) == CGPoint(x: 171, y: 80))
        // a point never folds over another along a ray: the source only moves outwards
        var x0 = -1.0
        for i in 0..<200 {
            let src = shape.source(at: CGPoint(x: 100 + r * Double(i) / 200, y: 80)).x
            #expect(src > x0)
            x0 = src
        }
        // it refracts as it swells: nothing while it is a point
        var popping = ScreenDropMotion()
        popping.aim(at: CGPoint(x: 100, y: 80))
        popping.setVisible(true, animated: true)
        #expect(popping.shape(radius: 70, magnification: 3.5).refraction == 0)
        for m in [1.6, 2.0, 4.0, 6.0] { #expect(abs(1 / m + ScreenDrop.refraction(magnification: m) - 1 - ScreenDrop.rimReach) < 1e-12) }
        #expect(abs(ScreenDrop.radius(picture: CGSize(width: 390, height: 252)) - 0.7 * 252 * ScreenDrop.sizeScale / 2) < 1e-9)
    }

    // MARK: The drop at the picture's edges

    /// A portrait phone's picture of a 2056 × 1329 Mac, a landscape phone's, an iPad's, and one zoomed in (the picture
    /// reaches past what shows): what shows, the whole picture, the drop's radius and magnification.
    private struct DropPlace {
        var area: CGRect, picture: CGRect, radius: CGFloat, m: CGFloat
        var room: ScreenDropMotion.Room { .init(radius: radius, magnification: m, area: area) }
        /// How far (points) from an edge the pointer is when the edge draws the drop, and when it lets it go.
        var snaps: CGFloat { distance(ScreenDrop.snapReach) }
        var releases: CGFloat { distance(ScreenDrop.releaseReach) }
        private func distance(_ arrow: Double) -> CGFloat {
            CGFloat(ScreenDrop.pointerDistance(arrow: arrow, magnification: Double(m), short: Double(min(area.width, area.height) / radius))) * radius
        }
    }
    private static let dropPlaces: [DropPlace] = [
        CGRect(x: 0, y: 0, width: 420, height: 271), CGRect(x: 0, y: 0, width: 680, height: 440), CGRect(x: 0, y: 0, width: 1194, height: 772),
    ].map { DropPlace(area: $0, picture: $0, radius: ScreenDrop.radius(picture: $0.size), m: ScreenLoupe.magnification(picture: $0.size, displayWidth: 2056)) }
        + [DropPlace(area: CGRect(x: 0, y: 0, width: 420, height: 271), picture: CGRect(x: -300, y: -271, width: 1050, height: 678), radius: 100, m: 1.6)]

    /// The drop at rest with the pointer at `p`, dragged there from the middle of the picture; `tapped`: a touch there.
    private func restingDrop(_ place: DropPlace, at p: CGPoint, tapped: Bool = false) -> ScreenDropShape {
        var motion = ScreenDropMotion()
        motion.room = place.room
        motion.aim(at: tapped ? p : CGPoint(x: place.area.midX, y: place.area.midY))
        motion.setVisible(true, animated: false)
        if !tapped {
            motion.aim(at: p)
            for _ in 0..<3 { motion.step(1, reduceMotion: true) }
        }
        return motion.shape(radius: place.radius, magnification: place.m, inside: place.area)
    }

    /// The whole drop on the picture, the pointer drawn under it on what it points at, nothing from beyond the picture.
    private func expectWhole(_ s: ScreenDropShape, on place: DropPlace, pointer: CGPoint, sampled: Bool = true, still: Bool = true) {
        #expect(place.area.insetBy(dx: -0.25, dy: -0.25).contains(s.frame), "\(s.frame) off \(place.area) for \(pointer)")
        guard sampled else { return }
        let rho = s.rho(at: s.tip)
        #expect(rho <= 1 + 1e-4, "the pointer \(pointer) is drawn outside")
        // (right on the outline `source` answers the picture around it)
        let shown = s.source(at: s.tip)
        if still, rho < 1 - 1e-9 { #expect(hypot(shown.x - pointer.x, shown.y - pointer.y) * s.magnification < 0.25, "\(shown) under the pointer \(pointer)") }
        let picture = place.picture.insetBy(dx: -1e-6, dy: -1e-6)
        let box = s.frame
        for i in 0...24 {
            for j in 0...24 {
                let p = CGPoint(x: box.minX + box.width * CGFloat(i) / 24, y: box.minY + box.height * CGFloat(j) / 24)
                guard s.rho(at: p) < 1 else { continue }
                if !picture.contains(s.source(at: p)) { Issue.record("\(p) shows \(s.source(at: p)), off the picture, for \(pointer)"); return }
            }
        }
    }

    @Test func theDropStaysWholeOnThePictureWithThePointerUnderIt() {
        for place in Self.dropPlaces {
            let a = place.area
            for i in 0...12 {
                for j in 0...12 {
                    let p = CGPoint(x: a.minX + a.width * CGFloat(i) / 12, y: a.minY + a.height * CGFloat(j) / 12)
                    for tapped in [false, true] {
                        let s = restingDrop(place, at: p, tapped: tapped)
                        #expect(s.radius == place.radius)
                        expectWhole(s, on: place, pointer: p)
                    }
                }
            }
            // out in the open: a disc with the pointer in its middle
            let mid = CGPoint(x: a.midX, y: a.midY), s = restingDrop(place, at: mid)
            #expect(hypot(s.center.x - mid.x, s.center.y - mid.y) < 1e-6 && s.corners == .one)
            #expect(hypot(s.tip.x - mid.x, s.tip.y - mid.y) < 1e-6 && s.flat == ScreenDrop.flatRadius)
        }
        // a picture smaller than the drop: a smaller drop
        let tiny = CGRect(x: 0, y: 0, width: 100, height: 60)
        let place = DropPlace(area: tiny, picture: tiny, radius: 50, m: 4)
        expectWhole(restingDrop(place, at: CGPoint(x: 3, y: 57)), on: place, pointer: CGPoint(x: 3, y: 57))
        // no edges: where the pointer is
        var free = ScreenDropMotion()
        free.aim(at: CGPoint(x: 2, y: 160))
        free.setVisible(true, animated: false)
        #expect(free.shape(radius: 70, magnification: 2).center == CGPoint(x: 2, y: 160))
    }

    @Test func inACornerTheDropTightensOnlyThatCornerAndTheEdgeReadsStraight() {
        let place = Self.dropPlaces[0], a = place.area, r = Double(place.radius), m = Double(place.m)
        let corners = [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY), CGPoint(x: a.minX, y: a.maxY), CGPoint(x: a.maxX, y: a.maxY)]
        for (i, c) in corners.enumerated() {
            let s = restingDrop(place, at: c)
            for k in 0..<4 { #expect(k == i ? s.corners[k] < 1e-9 : s.corners[k] > (k == 3 - i ? 0.99 : 0.7), "\(s.corners) at \(c)") }
            // along both edges out of the corner, right on the rim: the picture evenly magnified, not bent
            let (dx, dy) = (c.x == a.minX ? 1.0 : -1.0, c.y == a.minY ? 1.0 : -1.0)
            for d in stride(from: 2.0, to: r, by: 5) {
                let along = s.source(at: CGPoint(x: c.x + dx * d, y: c.y + dy * 0.5))
                #expect(abs(abs(along.x - c.x) - d / m) < 0.5 && abs(along.y - c.y) < 0.5, "\(along) at \(d)")
            }
        }
        // not drawn to the edges yet: round, the arrow in its middle, clear of them
        let near = restingDrop(place, at: CGPoint(x: a.minX + place.snaps + 1, y: a.minY + place.snaps + 1))
        #expect(near.frame.minX > a.minX && near.frame.minY > a.minY && near.corners == .one && hypot(near.center.x - near.tip.x, near.center.y - near.tip.y) < 1e-6)
    }

    /// The picture's point at the drop's left, right, top and bottom.
    private func view(_ s: ScreenDropShape) -> (left: Double, right: Double, top: Double, bottom: Double) {
        let f = s.frame, m = s.magnification
        return (Double(s.focus.x + (f.minX - s.tip.x) / m), Double(s.focus.x + (f.maxX - s.tip.x) / m),
                Double(s.focus.y + (f.minY - s.tip.y) / m), Double(s.focus.y + (f.maxY - s.tip.y) / m))
    }

    @Test func nearAnEdgeOrACornerTheDropShowsItBeforeThePointerIsThere() {
        // a portrait phone, a 2056 × 1329 Mac: 34 pt from the left and the top, both edges are in view, the drop's
        // corner there square enough for what is in the picture's corner, the others round
        let phone = Self.dropPlaces[0], a = phone.area
        for (i, c) in [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY), CGPoint(x: a.minX, y: a.maxY), CGPoint(x: a.maxX, y: a.maxY)].enumerated() {
            let right = c.x == a.maxX, below = c.y == a.maxY
            let s = restingDrop(phone, at: CGPoint(x: right ? c.x - 34 : c.x + 34, y: below ? c.y - 34 : c.y + 34)), v = view(s)
            let (x, y) = (right ? Double(a.maxX) - v.right : v.left, below ? Double(a.maxY) - v.bottom : v.top)
            #expect(abs(x) < 0.4 && abs(y) < 0.4, "\(x), \(y) from the corner \(c)")
            for k in 0..<4 { #expect(k == i ? s.corners[k] < 0.1 : s.corners[k] > (k == 3 - i ? 0.99 : 0.7), "\(s.corners) at \(c)") }
            // 1.5 display points into the picture's corner show in the drop, close to its corner
            let corner = CGPoint(x: s.tip.x + (c.x + (right ? -1.5 : 1.5) - s.focus.x) * s.magnification,
                                 y: s.tip.y + (c.y + (below ? -1.5 : 1.5) - s.focus.y) * s.magnification)
            #expect(s.rho(at: corner) < 1)
            // the pointer well inside
            #expect(s.rho(at: s.tip) < 0.9)
        }
        // every edge and corner of every picture: in view well before the pointer is there
        for place in Self.dropPlaces {
            let a = place.area, r = Double(place.radius)
            // (numbers, not the constants: no change to those may bring an edge into view later than this)
            let fits = place.m > 2 ? 0.33 : 0.55
            // and it is, but for a hair, wherever the edges draw the drop
            let snaps = place.snaps - 0.1, tight = view(restingDrop(place, at: CGPoint(x: a.minX + snaps, y: a.midY)))
            #expect(Double(snaps) > fits * r && tight.left - Double(a.minX) < 1, "\(tight) at \(snaps)")
            for part in [0.0, 0.25, 0.5, 0.75, 1] {
                let d = CGFloat(fits * r * part)
                let left = view(restingDrop(place, at: CGPoint(x: a.minX + d, y: a.midY))), right = view(restingDrop(place, at: CGPoint(x: a.maxX - d, y: a.midY)))
                let top = view(restingDrop(place, at: CGPoint(x: a.midX, y: a.minY + d))), bottom = view(restingDrop(place, at: CGPoint(x: a.midX, y: a.maxY - d)))
                for v in [left.left - Double(a.minX), Double(a.maxX) - right.right, top.top - Double(a.minY), Double(a.maxY) - bottom.bottom] {
                    #expect(abs(v) < 1e-6, "\(v) at \(d)")
                }
                let tl = view(restingDrop(place, at: CGPoint(x: a.minX + d, y: a.minY + d))), br = view(restingDrop(place, at: CGPoint(x: a.maxX - d, y: a.maxY - d)))
                for v in [tl.left - Double(a.minX), tl.top - Double(a.minY), Double(a.maxX) - br.right, Double(a.maxY) - br.bottom] {
                    #expect(abs(v) < 1e-6, "\(v) at \(d)")
                }
            }
        }
    }

    /// Runs the drop for a pointer going from `path[0]` to the next points and on at `speed` (points per second), then
    /// resting for `rest` seconds, at 120 Hz; `each`: the motion, its shape and the pointer after every frame.
    @discardableResult
    private func run(_ place: DropPlace, _ path: [CGPoint], speed: Double, rest: Double = 0.8, reduce: Bool = false,
                     _ each: (ScreenDropMotion, ScreenDropShape, CGPoint) -> Void = { _, _, _ in }) -> ScreenDropMotion {
        var motion = ScreenDropMotion()
        motion.room = place.room
        motion.aim(at: path[0])
        motion.setVisible(true, animated: false)
        func frame(_ p: CGPoint) {
            motion.aim(at: p, jump: reduce)
            motion.step(1.0 / 120, reduceMotion: reduce)
            each(motion, motion.shape(radius: place.radius, magnification: place.m, inside: place.area), p)
        }
        for (a, b) in zip(path, path.dropFirst()) {
            let n = max(Int((Double(hypot(b.x - a.x, b.y - a.y)) / speed * 120).rounded(.up)), 1)
            for i in 1...n { let t = CGFloat(i) / CGFloat(n); frame(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) }
        }
        for _ in 0..<Int(rest * 120) { frame(path[path.count - 1]) }
        return motion
    }

    /// For each edge (left, right, top, bottom): the point `d` from its middle, and that edge's gap to a shape.
    private static var edges: [(at: (CGRect, CGFloat) -> CGPoint, gap: (CGRect, CGRect) -> CGFloat, corners: [Int], across: (CGRect) -> CGFloat)] { [
        ({ CGPoint(x: $0.minX + $1, y: $0.midY) }, { $1.minX - $0.minX }, [0, 2], { $0.width }),
        ({ CGPoint(x: $0.maxX - $1, y: $0.midY) }, { $0.maxX - $1.maxX }, [1, 3], { $0.width }),
        ({ CGPoint(x: $0.midX, y: $0.minY + $1) }, { $1.minY - $0.minY }, [0, 1], { $0.height }),
        ({ CGPoint(x: $0.midX, y: $0.maxY - $1) }, { $0.maxY - $1.maxY }, [2, 3], { $0.height }),
    ] }

    @Test func everyEdgeDrawsTheDropToLieAlongItItsOtherSideRound() {
        for place in Self.dropPlaces {
            let a = place.area, r = Double(place.radius)
            for edge in Self.edges {
                let snaps = place.snaps
                // just before: clear of the edge, round, the arrow in its middle
                let off = restingDrop(place, at: edge.at(a, snaps + 1))
                #expect(Double(edge.gap(a, off.frame)) > 0.9 * ScreenDrop.snapGap * r && off.corners == .one && off.pull == .zero)
                #expect(hypot(off.center.x - off.tip.x, off.center.y - off.tip.y) < 1e-6)
                // from there on: along the edge, flat between its corners there; the far side round
                for d in [snaps - 0.1, snaps * 0.7, snaps * 0.3] {
                    let s = restingDrop(place, at: edge.at(a, d))
                    #expect(abs(Double(edge.gap(a, s.frame))) < 0.02, "\(edge.gap(a, s.frame)) at \(d)")
                    for k in 0..<4 {
                        #expect(edge.corners.contains(k) ? s.corners[k] <= ScreenDrop.cornerAtEdge + 1e-9 && s.corners[k] > 0.3 : s.corners[k] == 1, "\(s.corners) at \(d)")
                    }
                    #expect(s.radius == place.radius)
                }
            }
            // along an edge it stays on it, and follows the pointer one to one
            var last: CGPoint?
            run(place, [CGPoint(x: a.midX - 0.2 * place.radius, y: a.minY + 20), CGPoint(x: a.midX + 0.2 * place.radius, y: a.minY + 20)], speed: 80, rest: 0) { _, s, p in
                #expect(abs(Double(s.frame.minY - a.minY)) < 0.02)
                if let last { #expect(abs(Double(s.center.y - last.y)) < 0.4 && abs(Double(s.center.x - p.x)) < 6) }
                last = s.center
            }
        }
    }

    @Test func aTremblingHandDoesntMakeTheDropFlap() {
        for place in Self.dropPlaces {
            let a = place.area
            for edge in Self.edges {
                let snaps = place.snaps, releases = place.releases
                #expect(releases - snaps > 0.1 * place.radius, "\(snaps), \(releases)")
                for around in [snaps, releases] {
                    var motion = ScreenDropMotion(), changes = 0
                    motion.room = place.room
                    motion.aim(at: CGPoint(x: a.midX, y: a.midY))
                    motion.setVisible(true, animated: false)
                    motion.aim(at: edge.at(a, around > snaps ? snaps - 1 : releases + 1))
                    var side = motion.snap.side
                    let amplitude = (releases - snaps) * 0.45
                    for i in 0..<480 {
                        motion.aim(at: edge.at(a, around + amplitude * CGFloat(sin(Double(i) * 0.7))))
                        motion.step(1.0 / 120, reduceMotion: false)
                        if motion.snap.side != side { changes += 1; side = motion.snap.side }
                    }
                    #expect(changes == 1, "\(changes) times around \(around)")
                }
            }
        }
    }

    @Test func turnedBackOnTheWayTheSnapGoesOnFromWhereItIsAndAsFast() {
        let dt = 1.0 / 120
        for place in Self.dropPlaces {
            let a = place.area
            for edge in Self.edges {
                let near = edge.at(a, place.snaps - 2), off = edge.at(a, place.releases + 2)
                func springs(_ m: ScreenDropMotion) -> [ScreenSpring] { [m.snap.x.lo, m.snap.x.hi, m.snap.y.lo, m.snap.y.hi] }
                func shape(_ m: ScreenDropMotion) -> ScreenDropShape { m.shape(radius: place.radius, magnification: place.m, inside: a) }
                for turns in [[6, 14, 22], [10, 16, 40, 47], [3, 6, 9, 12, 15]] {
                    var motion = ScreenDropMotion()
                    motion.room = place.room
                    motion.aim(at: CGPoint(x: a.midX, y: a.midY))
                    motion.setVisible(true, animated: false)
                    motion.aim(at: off)
                    for _ in 0..<240 { motion.step(dt, reduceMotion: false) }
                    motion.aim(at: near)
                    var last = shape(motion), speed = SIMD2<Double>.zero, inwards = true
                    let there = last.tip, back = { var m = motion; m.aim(at: off); return shape(m).tip }(), jump = Double(hypot(there.x - back.x, there.y - back.y))
                    for frame in 0..<120 {
                        if turns.contains(frame) {
                            let before = springs(motion), was = shape(motion)
                            inwards.toggle()
                            motion.aim(at: inwards ? near : off)
                            // told to turn back, nothing jumps: the same place, the same speed, another target
                            #expect(zip(before, springs(motion)).allSatisfy { $0.value == $1.value && $0.velocity == $1.velocity })
                            let now = shape(motion)
                            #expect(before.map(\.target) != springs(motion).map(\.target) && now.center == was.center && now.corners == was.corners)
                        }
                        motion.step(dt, reduceMotion: false)
                        let s = shape(motion), now = SIMD2(Double(s.center.x - last.center.x), Double(s.center.y - last.center.y)) / dt
                        // no faster change of its speed than the springs' own: an edge's, and the one by which the drop follows
                        // the arrow (which goes from one place to the other in a frame here)
                        #expect(simd_length(now - speed) < 130 + ScreenLoupe.follow.stiffness * jump * dt, "\(speed) → \(now) at \(frame)")
                        #expect(simd_reduce_max(simd_abs(s.corners - last.corners)) < 0.08)
                        (last, speed) = (s, now)
                    }
                }
            }
        }
    }

    @Test func drawnToAnEdgeItNeitherBouncesNorLeavesThePictureHoweverFastThePointerComes() {
        for place in Self.dropPlaces {
            let a = place.area, middle = CGPoint(x: a.midX, y: a.midY)
            for edge in Self.edges {
                for speed in [60.0, 400, 3000, 12000] {
                    var least = CGFloat.infinity, most = 0.0
                    run(place, [middle, edge.at(a, 5)], speed: speed) { motion, s, p in
                        least = min(least, edge.gap(a, s.frame))
                        most = max(most, motion.snap.x.lo.value, motion.snap.x.hi.value, motion.snap.y.lo.value, motion.snap.y.hi.value)
                        expectWhole(s, on: place, pointer: p, sampled: false)
                    }
                    #expect(Double(least) > -0.01, "\(least) at \(speed)")
                    #expect(most > 0.999 && most < 1.01, "\(most)")
                }
                // out in the open again, flung across to the far edge: never off the picture
                run(place, [edge.at(a, 5), CGPoint(x: 2 * middle.x - edge.at(a, 5).x, y: 2 * middle.y - edge.at(a, 5).y)], speed: 5000) { _, s, p in
                    expectWhole(s, on: place, pointer: p, sampled: false)
                }
            }
        }
    }

    @Test func allTheWayToAnEdgeAndOffItThePointerIsDrawnOnWhatItPointsAt() {
        for place in Self.dropPlaces {
            let a = place.area, middle = CGPoint(x: a.midX, y: a.midY)
            for edge in Self.edges {
                let near = edge.at(a, place.snaps - 1)
                var worst = 0.0, frames = 0
                let motion = run(place, [middle, near, middle], speed: 60) { motion, s, p in
                    let under = s.source(at: s.tip)
                    #expect(s.rho(at: s.tip) < 0.96, "\(s.rho(at: s.tip)) at \(p)")
                    #expect(s.focus == p)
                    worst = max(worst, Double(hypot(under.x - p.x, under.y - p.y)))
                    if s.pull.max() > 0.01, s.pull.max() < 0.99 { frames += 1 }
                    // the pointer itself, where a click goes, is never touched
                    #expect(motion.x.target == Double(p.x) && motion.y.target == Double(p.y))
                }
                #expect(frames > 20)
                #expect(worst < 0.1, "\(worst)")
                #expect(motion.settled || motion.presence.value == 1)
            }
        }
    }

    // MARK: The arrow under the drop: only the hand moves it

    /// Where the pointer rests or the drop pops up: the middle, below it, near each edge, near and in each corner.
    private static func spots(_ a: CGRect) -> [CGPoint] {
        [(0.5, 0.5), (0.5, 0.6), (0.45, 0.68), (0.5, 0.76), (0.3, 0.4),
         (0.04, 0.5), (0.15, 0.5), (0.96, 0.5), (0.85, 0.5), (0.5, 0.06), (0.5, 0.2), (0.5, 0.94), (0.5, 0.86),
         (0.05, 0.06), (0.95, 0.06), (0.05, 0.94), (0.95, 0.94), (0.14, 0.2), (0.86, 0.2), (0.14, 0.8), (0.86, 0.8), (0, 0), (1, 1)]
            .map { CGPoint(x: a.minX + a.width * $0.0, y: a.minY + a.height * $0.1) }
    }

    @Test func aTouchThatDoesntMoveThePointerDoesntMoveTheArrow() {
        // portrait, landscape and an iPad; opened, held and closed; closed again before it is open; tapped quickly over
        // and over, each before the last is gone: (frames down, frames up)
        let touches: [[(down: Int, up: Int)]] = [[(90, 60)], [(5, 40)], [(9, 7), (9, 7), (12, 20), (4, 4), (4, 40)]]
        for place in Self.dropPlaces {
            for reduce in [false, true] {
                for p in Self.spots(place.area) {
                    for course in touches {
                        var motion = ScreenDropMotion(), most = 0.0
                        motion.room = place.room
                        for touch in course {
                            for frame in 0..<(touch.down + touch.up) {
                                if frame < touch.down { motion.aim(at: p, jump: reduce) }
                                if frame == 0 { motion.setVisible(true, reduceMotion: reduce) }
                                if frame == touch.down { motion.setVisible(false, reduceMotion: reduce) }
                                motion.step(1.0 / 120, reduceMotion: reduce)
                                let s = motion.shape(radius: place.radius, magnification: place.m, inside: place.area)
                                most = max(most, Double(hypot(s.tip.x - p.x, s.tip.y - p.y)))
                                guard s.radius > 0.5 else { continue }
                                let under = s.source(at: s.tip), rho = s.rho(at: s.tip)
                                if rho > 1 + 1e-4 { Issue.record("outside (\(rho)) at \(p), \(frame)") }
                                if rho < 1 - 1e-9, hypot(under.x - p.x, under.y - p.y) * s.magnification > 0.75 { Issue.record("points beside \(p), \(frame)") }
                                if !place.area.insetBy(dx: -0.01, dy: -0.01).contains(s.frame) { Issue.record("\(s.frame) off the picture for \(p), \(frame)") }
                            }
                        }
                        #expect(most <= 0.5, "the arrow goes \(most) for a tap at \(p) (\(reduce))")
                    }
                }
            }
        }
    }

    @Test func aTremblingFingerTakesTheArrowAlongAndNoFurther() {
        for place in Self.dropPlaces {
            for p in Self.spots(place.area) where place.area.insetBy(dx: 4, dy: 4).contains(p) {
                let rest = restingDrop(place, at: p, tapped: true)
                guard rest.tip == p, abs(ScreenDrop.arrow(for: p, in: place.area, radius: Double(place.radius), magnification: Double(place.m)).x - p.x) > 1 else { continue }
                var motion = ScreenDropMotion()
                motion.room = place.room
                motion.aim(at: p)
                motion.setVisible(true)
                for i in 0..<120 {
                    let at = CGPoint(x: p.x + 3 * CGFloat(sin(Double(i) * 0.9)), y: p.y + 3 * CGFloat(sin(Double(i) * 1.3)))
                    motion.aim(at: at)
                    motion.step(1.0 / 120, reduceMotion: false)
                    #expect(abs(motion.shape(radius: place.radius, magnification: place.m, inside: place.area).tip.x - at.x) < 1e-6)
                }
            }
        }
    }

    /// The pointer's way over `path` at `speed`, touched down at its first point (the drop popping up): the arrow, frame by
    /// frame, checked against the pointer along both axes; returns the last shape.
    @discardableResult
    private func drag(_ place: DropPlace, _ path: [CGPoint], speed: Double, _ each: (ScreenDropShape, CGPoint) -> Void = { _, _ in }) -> ScreenDropMotion {
        var motion = ScreenDropMotion(), last = (tip: path[0], p: path[0], went: SIMD2(0.0, 0.0), way: SIMD2(0.0, 0.0))
        motion.room = place.room
        motion.aim(at: path[0])
        motion.setVisible(true)
        let m = Double(place.m)
        for (a, b) in zip(path, path.dropFirst()) {
            let n = max(Int((Double(hypot(b.x - a.x, b.y - a.y)) / speed * 120).rounded(.up)), 1)
            for i in 1...n {
                let t = CGFloat(i) / CGFloat(n), p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                motion.aim(at: p)
                motion.step(1.0 / 120, reduceMotion: false)
                let s = motion.shape(radius: place.radius, magnification: place.m, inside: place.area)
                let way = SIMD2(Double(p.x - last.p.x), Double(p.y - last.p.y)), went = SIMD2(Double(s.tip.x - last.tip.x), Double(s.tip.y - last.tip.y))
                for k in 0..<2 {
                    // with the finger, always: no slower than its own least pace, no faster than the picture under a drop
                    // that stands; still when the finger is
                    if way[k] * went[k] < -1e-9 || abs(went[k]) < 0.25 * abs(way[k]) - 1e-6 || abs(went[k]) > 1.01 * m * abs(way[k]) + 1e-6 {
                        Issue.record("goes \(went) for \(way) at \(p), from \(path[0])")
                    }
                    // and not by a jump: its pace changes with the way (but where the finger turns)
                    if way[k] * last.way[k] > 0, abs(way[k] - last.way[k]) < 1e-6 {
                        let change = abs(went[k] - last.went[k]), least = 0.75 * m * way[k] * way[k] + 0.02
                        if change > least { Issue.record("jerks \(last.went[k]) → \(went[k]) for \(way[k]) at \(p), from \(path[0])") }
                    }
                }
                let under = s.source(at: s.tip), rho = s.rho(at: s.tip)
                if rho > 1 + 1e-4 { Issue.record("outside (\(rho)) at \(p)") }
                if rho < 1 - 1e-9, hypot(under.x - p.x, under.y - p.y) * s.magnification > 0.75 { Issue.record("points beside \(p)") }
                if !place.area.insetBy(dx: -0.01, dy: -0.01).contains(s.frame) { Issue.record("\(s.frame) off the picture at \(p)") }
                each(s, p)
                last = (s.tip, p, went, way)
            }
        }
        return motion
    }

    @Test func draggedToAnEdgeFromATouchNearItOrFarOffTheArrowNeverTurnsAndTheEdgeShows() {
        for place in Self.dropPlaces {
            let a = place.area
            for edge in Self.edges {
                let snaps = place.snaps
                for from in [12, 20, snaps - 1, snaps + 8, 1.2 * place.radius, edge.across(a) / 2] {
                    for speed in [30.0, 240] {
                        // how far from the edge what the drop shows starts, the pointer `d` from it
                        var missing: [(d: Double, off: Double)] = []
                        var motion = drag(place, [edge.at(a, from), edge.at(a, 0)], speed: speed) { s, p in
                            let v = view(s), off = edge.corners == [0, 2] ? v.left - Double(a.minX) : edge.corners == [1, 3] ? Double(a.maxX) - v.right
                                : edge.corners == [0, 1] ? v.top - Double(a.minY) : Double(a.maxY) - v.bottom
                            missing.append((Double(edge.gap(a, CGRect(origin: p, size: .zero))), off))
                        }
                        for _ in 0..<120 { motion.step(1.0 / 120, reduceMotion: false) }
                        // all of it by the time the pointer is there; slowly enough for the drop to keep up, well before
                        let there = motion.shape(radius: place.radius, magnification: place.m, inside: a)
                        #expect(abs(edge.gap(a, CGRect(origin: there.focus, size: .zero))) < 1e-6 && Double(edge.gap(a, there.frame)) < 0.05)
                        #expect(abs(missing.last!.off) < 0.75, "\(missing.last!) from \(from)")
                        if speed == 30, let first = missing.first(where: { $0.off < 1 }) {
                            #expect(first.d > min(0.2 * Double(from), 0.3 * Double(snaps)) - 2, "only from \(first.d) on, touched at \(from)")
                        }
                    }
                }
            }
        }
    }

    @Test func turnedBackAndRoundNearTheEdgesTheArrowStillGoesWithTheFinger() {
        for place in Self.dropPlaces {
            let a = place.area
            func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: a.minX + x, y: a.minY + y) }
            for speed in [40.0, 400] {
                drag(place, [at(40, 45), at(22, 45), at(38, 40), at(10, 30), at(30, 12), at(8, 8), at(60, 50), at(15, 60), at(0, 0), at(70, 70)], speed: speed)
                drag(place, [at(20, 100), at(12, 100), at(20, 100), at(9, 90), at(20, 100), at(4, 100), at(90, 100), at(4, 100)], speed: speed)
            }
            // the same way, told in one go or in many: the same place
            let ends = [1, 7, 90].map { n in
                var motion = ScreenDropMotion()
                motion.room = place.room
                motion.aim(at: at(40, 45))
                motion.setVisible(true, animated: false)
                for i in 1...n { motion.aim(at: at(40 - 24 * CGFloat(i) / CGFloat(n), 45 - 30 * CGFloat(i) / CGFloat(n))) }
                return motion.shape(radius: place.radius, magnification: place.m, inside: a).tip
            }
            for end in ends { #expect(hypot(end.x - ends[0].x, end.y - ends[0].y) < 0.5, "\(ends)") }
        }
    }

    @Test func liftedAfterADragTheArrowGoesBackToThePointerAndNotPastIt() {
        for place in Self.dropPlaces {
            let a = place.area
            for reduce in [false, true] {
                for p in Self.spots(a) {
                    var motion = run(place, [CGPoint(x: a.midX, y: a.midY), p], speed: 600, rest: 0.2, reduce: reduce)
                    let from = motion.shape(radius: place.radius, magnification: place.m, inside: a).tip
                    motion.setVisible(false, reduceMotion: reduce)
                    var last = Double(hypot(from.x - p.x, from.y - p.y))
                    for _ in 0..<90 {
                        motion.step(1.0 / 120, reduceMotion: reduce)
                        let tip = motion.shape(radius: place.radius, magnification: place.m, inside: a).tip, left = Double(hypot(tip.x - p.x, tip.y - p.y))
                        #expect(left <= last + 1e-6 && (tip.x - p.x) * (from.x - p.x) >= 0 && (tip.y - p.y) * (from.y - p.y) >= 0)
                        last = left
                    }
                    #expect(last < 0.1)
                }
            }
        }
    }

    @Test func whileThePointerRestsNothingOfTheDropMovesTheArrow() {
        for place in [Self.dropPlaces[0], Self.dropPlaces[3]] {
            let a = place.area
            for edge in Self.edges {
                let snaps = place.snaps, releases = place.releases
                // stopped just across the line where an edge draws it, and where it lets it go, at any speed
                for (from, to) in [(releases + 25, snaps - 1), (snaps - 15, releases + 1), (releases + 25, 0), (0, releases + 25), (snaps - 1, 0.3 * snaps)] {
                    for (speed, reduce) in [(60.0, false), (3000, false), (400, true)] {
                        let stop = edge.at(a, to)
                        var arrows: [CGPoint] = [], glass: [CGRect] = []
                        run(place, [CGPoint(x: a.midX, y: a.midY), edge.at(a, from), stop], speed: speed, rest: 0.5, reduce: reduce) { _, s, p in
                            #expect(s.rho(at: s.tip) <= 1 + 1e-4, "outside at \(p)")
                            guard p == stop else { return }
                            arrows.append(s.tip)
                            glass.append(s.frame)
                        }
                        let off = arrows.map { hypot($0.x - arrows[0].x, $0.y - arrows[0].y) }.max()!
                        #expect(off <= 1e-6, "the arrow goes \(off) by itself, \(from) → \(to) at \(speed)")
                        // (the glass does go)
                        if to == snaps - 1 || to == releases + 1 { #expect(glass.contains { $0 != glass[0] }) }
                    }
                }
            }
        }
    }

    @Test func movedEvenlyOverAnEdgesLinesTheArrowGoesEvenlyToo() {
        for place in Self.dropPlaces + [4.5, 6].map({ DropPlace(area: Self.dropPlaces[0].area, picture: Self.dropPlaces[0].area, radius: 90, m: $0) }) {
            let a = place.area, m = Double(place.m)
            for edge in Self.edges {
                for inwards in [true, false] {
                    let length = Double(edge.across(a)), speed = 120.0, inner = edge.at(a, edge.across(a) / 2), outer = edge.at(a, 0)
                    var last: Double?, step: Double?, sides = 0, side = SIMD2<Int>(repeating: 9)
                    run(place, inwards ? [inner, outer] : [outer, inner], speed: speed, rest: 0) { motion, s, _ in
                        if motion.snap.side != side { sides += 1; side = motion.snap.side }
                        // how far the arrow is from the edge
                        let at = Double(edge.gap(a, CGRect(origin: s.tip, size: .zero)))
                        defer { last = at }
                        guard let last else { return }
                        let moved = (at - last) * (inwards ? -1 : 1), pointer = speed / 120
                        // never back, never faster than the picture under a drop that stands
                        if moved < 0.25 * pointer || moved > m * pointer * 1.01 { Issue.record("moves \(moved) at \(at) of \(length), m \(m)") }
                        // nor by a jump: a change of a small part of the pointer's own step
                        if let step, abs(moved - step) > 8 * m * pointer * pointer / Double(place.radius) { Issue.record("jerks \(step) → \(moved) at \(at), m \(m)") }
                        step = moved
                    }
                    #expect(sides == 2, "an edge draws it, or lets it go, on the way: \(sides)")
                }
            }
        }
    }

    @Test func howeverThePointerGetsThereTheArrowIsOnWhatItPointsAtUnderTheGlass() {
        for place in Self.dropPlaces {
            let a = place.area
            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: a.minX + a.width * x, y: a.minY + a.height * y) }
            // to each edge, along it into the corners and out of them, across, flung or slowly
            let path = [at(0.5, 0.5), at(0.5, 0.05), at(0.02, 0.05), at(0.02, 0.98), at(0.9, 0.98), at(0.98, 0.1), at(0.5, 0.5), at(0, 0), at(1, 1), at(0.5, 0.7), at(1, 0), at(0, 1), at(0.5, 0.5)]
            for speed in [240.0, 6000] {
                run(place, path, speed: speed, rest: 0.3) { motion, s, p in
                    let rest = ScreenDrop.arrow(for: p, in: a, radius: ScreenDrop.resting(radius: place.radius, on: a), magnification: Double(place.m))
                    if hypot(s.tip.x - rest.x, s.tip.y - rest.y) > 1e-6 || s.focus != p { Issue.record("\(s.tip), not \(rest), for \(p)") }
                    if motion.x.target != Double(p.x) || motion.y.target != Double(p.y) { Issue.record("a click would go elsewhere") }
                    let rho = s.rho(at: s.tip), under = s.source(at: s.tip)
                    if rho > 1 + 1e-4 { Issue.record("outside (\(rho)) at \(p), \(speed)") }
                    let off = Double(hypot(under.x - p.x, under.y - p.y) * s.magnification)
                    if rho < 1 - 1e-9, off > 0.75 { Issue.record("points \(off) beside \(p), \(speed)") }
                    if !a.insetBy(dx: -0.01, dy: -0.01).contains(s.frame) { Issue.record("\(s.frame) off the picture at \(p), \(speed)") }
                }
            }
        }
    }

    @Test func reducedMotionStillDrawsTheDropToTheEdgeShortlyWithoutBounceOrStretch() {
        for place in Self.dropPlaces {
            let a = place.area
            for edge in Self.edges {
                let near = edge.at(a, place.snaps - 2), off = edge.at(a, place.releases + 2)
                var frames = [Bool: Int]()
                for reduce in [true, false] {
                    var pulls: [Double] = [], last: ScreenDropShape?
                    run(place, [CGPoint(x: a.midX, y: a.midY), off, near], speed: 100_000, reduce: reduce) { _, s, p in
                        guard p == near else { return }
                        pulls.append(s.pull.max())
                        if reduce { #expect(abs(Double(s.frame.width / s.radius) - 2) < 0.01 && abs(Double(s.frame.height / s.radius) - 2) < 0.01) }
                        last = s
                    }
                    frames[reduce] = pulls.firstIndex { $0 > 0.95 }
                    if reduce { #expect(zip(pulls, pulls.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 } && pulls[0] > 0 && pulls[0] < 0.5) }
                    // the same in the end
                    let rest = restingDrop(place, at: near)
                    if let last { #expect(hypot(last.center.x - rest.center.x, last.center.y - rest.center.y) < 0.1 && simd_reduce_max(simd_abs(last.corners - rest.corners)) < 0.01) }
                }
                #expect(frames[true]! <= 18 && frames[true]! < frames[false]!, "\(frames)")
            }
        }
    }

    @Test func goingToAnEdgeOrACornerWhatTheDropShowsOnlyEverMovesThere() {
        for place in Self.dropPlaces + [4.5, 6].map({ DropPlace(area: Self.dropPlaces[0].area, picture: Self.dropPlaces[0].area, radius: 90, m: $0) }) {
            let a = place.area, m = Double(place.m), r = Double(place.radius)
            let targets = [(0, 0.5), (1, 0.5), (0.5, 0), (0.5, 1), (0, 0), (1, 0), (0, 1), (1, 1), (0.1, 0), (0, 0.2)]
            for (tx, ty) in targets {
                let from = CGPoint(x: a.midX, y: a.midY), to = CGPoint(x: a.minX + a.width * tx, y: a.minY + a.height * ty)
                var last: (view: SIMD2<Double>, speed: SIMD2<Double>, tip: CGPoint)?
                run(place, [from, to], speed: 90) { _, s, _ in
                    // what shows at its sides that go there
                    let v = view(s), at = SIMD2(tx < 0.5 ? v.left : v.right, ty < 0.5 ? v.top : v.bottom)
                    let speed = (at - (last?.view ?? at)) * 120
                    defer { last = (at, speed, s.tip) }
                    guard let last else { return }
                    for k in 0..<2 {
                        // never back (but for the little a drop being stretched to the other axis's edge narrows)
                        let other = s.pull[1 - k], back = other > 0 && other < 0.999 ? 60.0 : 15
                        let way = k == 0 ? to.x - from.x : to.y - from.y
                        if way != 0, speed[k] * (way < 0 ? -1 : 1) < -back { Issue.record("goes back \(speed) at \(s.focus), m \(m)") }
                        // no sudden change of speed: the spring's own, over the way it draws what shows (a radius at most)
                        if abs(speed[k] - last.speed[k]) > r { Issue.record("jerks \(last.speed) → \(speed) at \(s.focus), m \(m)") }
                    }
                    let moved = Double(hypot(s.tip.x - last.tip.x, s.tip.y - last.tip.y))
                    if moved > 0.12 * r { Issue.record("the pointer jumps \(moved) at \(s.focus), m \(m)") }
                }
            }
        }
    }

    @Test func appearingMovingAndGoingThePointerNeitherJumpsNorLeavesTheDrop() {
        for place in Self.dropPlaces {
            let a = place.area, r = place.radius
            for (reduce, start) in [false, true].flatMap({ x in [CGPoint(x: a.minX + 54, y: a.minY + 69), CGPoint(x: a.maxX - 40, y: a.maxY - 40), CGPoint(x: a.minX, y: a.maxY)].map { (x, $0) } }) {
                var motion = ScreenDropMotion(), pointer = start
                motion.room = place.room
                motion.aim(at: pointer)
                // it starts where the pointer is
                #expect(motion.shape(radius: r, magnification: place.m, inside: a).tip == pointer)
                var last = pointer, lately = 0.0
                // it pops up, the pointer still; is then moved about (some of it fast), rests, and goes
                for frame in 0..<330 {
                    if frame == 0 { motion.setVisible(true, reduceMotion: reduce) }
                    if frame == 210 { motion.setVisible(false, reduceMotion: reduce) }
                    var moved = 0.0
                    if frame >= 60, frame < 150 {
                        let angle = Double(frame - 60) / 90 * 2 * .pi
                        let next = CGPoint(x: min(max(start.x + 90 * CGFloat(sin(angle)), a.minX), a.maxX), y: min(max(start.y + 60 * CGFloat(sin(2 * angle)), a.minY), a.maxY))
                        moved = Double(hypot(next.x - pointer.x, next.y - pointer.y))
                        pointer = next
                        motion.aim(at: pointer, jump: reduce)
                    }
                    motion.step(1.0 / 120, reduceMotion: reduce)
                    let s = motion.shape(radius: r, magnification: place.m, inside: a), arrow = s.tip
                    if s.presence > 0.8 { #expect(s.rho(at: arrow) <= 1 + 1e-4, "outside at \(frame)") }
                    let jump = Double(hypot(arrow.x - last.x, arrow.y - last.y))
                    // it goes to its place in the drop with the swelling; moved, with the picture
                    lately = max(moved, lately * 0.9)
                    let room = Double(r) * (reduce ? 0.25 : 0.15) + lately * 2.5 * Double(place.m)
                    #expect(jump < room, "jumps \(jump) in a frame, \(frame) (\(reduce))")
                    // it ends where the pointer is, and at rest it is on what it points at
                    if frame == 329 { #expect(hypot(arrow.x - pointer.x, arrow.y - pointer.y) < 0.5, "\(arrow) for \(pointer)") }
                    if frame == 209, s.rho(at: arrow) < 1 - 1e-9 {
                        let shown = s.source(at: arrow)
                        #expect(hypot(shown.x - pointer.x, shown.y - pointer.y) < 0.2)
                    }
                    last = arrow
                }
            }
        }
    }

    /// The computer says whole pixels: what this phone put in between isn't lost, neither to the next touch nor to a click.
    @Test @MainActor func thePointersPartOfAPixelIsKeptWhenTheComputerRoundsIt() {
        let session = YoyoScreenSession(backend: ScreenViewerFirstTests.Backend(controller: .none))
        let picture = YoyoScreenPictureView(session: session)
        picture.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        picture.layoutIfNeeded()
        picture.showVideo(size: CGSize(width: 3840, height: 2160))
        func says(_ x: Double, _ y: Double) { picture.applyCursor(ScreenCursorUpdate(x: (x * 3840).rounded() / 3840, y: (y * 2160).rounded() / 2160, visible: true, shapeId: nil, shape: nil)) }
        says(0.5, 0.5)
        // 40 pushes of 0.3 pixels, the computer's answer after each
        var at = picture.currentPointer!
        for _ in 0..<40 {
            at.x += 0.3 / 3840
            at.y += 0.3 / 2160
            picture.moveCursor(to: at)
            says(at.x, at.y)
            at = picture.currentPointer!
        }
        #expect(abs((at.x - 0.5) * 3840 - 12) < 0.01 && abs((at.y - 0.5) * 2160 - 12) < 0.01, "\(at)")
        // moved by someone else, or put elsewhere by the computer: there
        says(0.52, 0.5)
        #expect(abs(picture.currentPointer!.x - 0.52) < 0.0002)
        says(at.x, at.y)
        #expect(picture.currentPointer!.x == (at.x * 3840).rounded() / 3840)
    }

    /// The loupe draws the pointer elsewhere on the picture; where it is, and so where a click goes, doesn't change.
    @Test @MainActor func drawnWhereTheLoupeShowsItThePointerStaysWhereItIs() {
        let session = YoyoScreenSession(backend: ScreenViewerFirstTests.Backend(controller: .none))
        let picture = YoyoScreenPictureView(session: session)
        picture.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        picture.layoutIfNeeded()
        picture.showVideo(size: CGSize(width: 1792, height: 1158))
        picture.applyCursor(ScreenCursorUpdate(x: 0.12, y: 0.2, visible: true, shapeId: nil, shape: nil))
        picture.moveCursor(to: CGPoint(x: 0.13, y: 0.25))
        let place = picture.pointerTip
        picture.loupe.onLens?(2.4, CGVector(dx: 80, dy: 100))
        #expect(abs(picture.pointerTip.x - place.x - 80) < 1e-6 && abs(picture.pointerTip.y - place.y - 100) < 1e-6)
        #expect(picture.currentPointer == CGPoint(x: 0.13, y: 0.25) && picture.pointer == CGPoint(x: 0.13, y: 0.25))
        picture.loupe.onLens?(1, .zero)
        #expect(picture.pointerTip == place)
    }

    @Test func theDropFollowsThePointerContinuouslyAlongTheEdgesAndThroughTheCorners() {
        for place in Self.dropPlaces {
            let a = place.area
            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: a.minX + a.width * x, y: a.minY + a.height * y) }
            let path = [at(0.5, 0.5), at(0, 0), at(1, 0), at(1, 1), at(0, 1), at(0, 0.5), at(0.5, 0.5), at(0.5, 0), at(0.02, 0.98), at(0.5, 0.5)]
            var last: ScreenDropShape?
            run(place, path, speed: 240) { _, s, p in
                defer { last = s }
                expectWhole(s, on: place, pointer: p, sampled: false)
                guard let last else { return }
                // the pointer's 2 pt a frame, and an edge drawing it over the gap
                let moved = Double(hypot(s.center.x - last.center.x, s.center.y - last.center.y))
                if moved > 2 * 1.6 + 0.02 * Double(place.radius) { Issue.record("jumps \(moved) at \(s.focus)") }
                let turned = simd_reduce_max(simd_abs(s.corners - last.corners))
                if turned > 0.12 { Issue.record("a corner jumps \(turned) at \(s.focus)") }
            }
        }
    }

    @Test func movingAppearingAndGoingTheDropStaysWholeToo() {
        for place in Self.dropPlaces.prefix(2) + Self.dropPlaces.suffix(1) {
            for reduce in [false, true] {
                let a = place.area
                var motion = ScreenDropMotion()
                motion.room = place.room
                // it pops up in a corner, is flung round the others, shakes in the last, and goes
                let stops = [CGPoint(x: a.minX, y: a.minY), CGPoint(x: a.maxX, y: a.minY), CGPoint(x: a.maxX, y: a.maxY),
                             CGPoint(x: a.minX, y: a.midY), CGPoint(x: a.midX, y: a.midY), CGPoint(x: a.minX, y: a.maxY)]
                motion.aim(at: stops[0])
                motion.setVisible(true, reduceMotion: reduce)
                var last: ScreenDropShape?, followed = stops[0]
                for (i, stop) in stops.enumerated() {
                    if i > 0 { motion.aim(at: stop, jump: reduce) }
                    if i == stops.count - 1 { motion.setVisible(false, reduceMotion: reduce) }
                    for k in 0..<60 {
                        motion.step(1.0 / 120, reduceMotion: reduce)
                        let s = motion.shape(radius: place.radius, magnification: place.m, inside: a)
                        let follows = CGPoint(x: motion.x.value, y: motion.y.value), went = hypot(follows.x - followed.x, follows.y - followed.y)
                        followed = follows
                        guard s.radius > 1 else { continue }
                        expectWhole(s, on: place, pointer: s.focus, sampled: k % 6 == 0, still: false)
                        if let last, !reduce {
                            // no faster than what drives it: the pointer's move, the swelling, the wobble
                            let driven = went + hypot(s.tip.x - last.tip.x, s.tip.y - last.tip.y) + abs(s.radius - last.radius) * 1.5 + 6
                            let moved = hypot(s.center.x - last.center.x, s.center.y - last.center.y)
                            #expect(moved < driven * 1.5, "\(moved) in a frame at \(s.focus)")
                        }
                        last = s
                    }
                }
            }
        }
    }

    @Test func theDropNeverFoldsThePicture() {
        let h: CGFloat = 0.01
        let place = Self.dropPlaces[0], a = place.area
        for at in [CGPoint(x: a.midX, y: a.midY), CGPoint(x: 0, y: a.midY), CGPoint(x: a.midX, y: 0), .zero, CGPoint(x: a.maxX, y: a.maxY),
                   CGPoint(x: 20, y: 30), CGPoint(x: a.maxX - 8, y: 60), CGPoint(x: 54, y: 69), CGPoint(x: 80, y: 80)] {
            let d = restingDrop(place, at: at), box = d.frame
            for i in 1..<50 {
                for j in 1..<50 {
                    let p = CGPoint(x: box.minX + box.width * CGFloat(i) / 50, y: box.minY + box.height * CGFloat(j) / 50)
                    guard d.rho(at: p) < 0.995 else { continue }
                    let sx = d.source(at: CGPoint(x: p.x + h, y: p.y)), sx0 = d.source(at: CGPoint(x: p.x - h, y: p.y))
                    let sy = d.source(at: CGPoint(x: p.x, y: p.y + h)), sy0 = d.source(at: CGPoint(x: p.x, y: p.y - h))
                    let det = (sx.x - sx0.x) * (sy.y - sy0.y) - (sx.y - sx0.y) * (sy.x - sy0.x)
                    #expect(det > 0, "folds at \(p) for the pointer at \(at)")
                }
            }
        }
    }

    @Test func aRingMarksThePointerWhereItsImageRunsOffThePicture() {
        let area = CGRect(x: 0, y: 0, width: 420, height: 271)
        func spot(_ x: CGFloat, _ y: CGFloat, lens: CGFloat = 2.5) -> Float {
            YoyoScreenPictureView.spotOpacity(image: CGRect(x: x, y: y, width: 30, height: 50), area: area, lensScale: lens)
        }
        #expect(spot(200, 100) == 0 && spot(0, 0) == 0)
        #expect(spot(419, 100) == 1 && spot(200, 270) == 1 && spot(420, 271) == 1)
        #expect(spot(420, 271, lens: 1) == 0, "only under the loupe")
    }

    @Test func theDropShaderCompiles() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let library = try device.makeLibrary(source: ScreenDropShader.source, options: nil)
        #expect(library.makeFunction(name: "dropFragment") != nil && library.makeFunction(name: "dropVertex") != nil)
    }

    @Test func theDropStretchesAlongAFastMoveWithATailAndWobblesWhenItStops() {
        // at rest: round
        #expect(ScreenDrop.deformation(velocity: .zero) == (0, 0, .zero))
        #expect(ScreenDrop.deformation(velocity: CGVector(dx: CGFloat.nan, dy: 0)) == (0, 0, .zero))
        // the stretch keeps the area
        let a = ScreenDrop.stretch(xx: 0.2, xy: 0.1)
        #expect(abs(simd_determinant(a) - 1) < 1e-12)
        // moving fast to the right: longer across, narrower up and down, the trailing (left) side the longer one
        var motion = ScreenDropMotion()
        motion.aim(at: CGPoint(x: 0, y: 0))
        motion.setVisible(true, animated: false)
        var peak = 0.0
        for i in 1...30 {
            motion.aim(at: CGPoint(x: Double(i) * 30, y: 0))  // 3600 pt/s at 120 Hz
            motion.step(1.0 / 120, reduceMotion: false)
            peak = max(peak, motion.xx.value)
        }
        var shape = motion.shape(radius: 70, magnification: 3)
        let c = shape.center
        #expect(shape.rho(at: CGPoint(x: c.x + 78, y: c.y)) < 1, "longer along the move")
        #expect(shape.rho(at: CGPoint(x: c.x, y: c.y + 62)) > 1, "narrower across it")
        #expect(shape.rho(at: CGPoint(x: c.x - 95, y: c.y)) < 1, "the tail trails behind")
        #expect(shape.rho(at: CGPoint(x: c.x + 95, y: c.y)) > 1, "the front is rounder")
        #expect(peak > 0.1)
        // a dead stop: the stretch overshoots into a squash along the move (and the tail sloshes forward), then settles round
        var squash = 0.0, slosh = 0.0
        for _ in 0..<240 {
            motion.step(1.0 / 120, reduceMotion: false)
            squash = min(squash, motion.xx.value)
            slosh = max(slosh, motion.tailX.value)
        }
        #expect(squash < -0.02, "it wobbles")
        #expect(slosh > 0.01, "it sloshes forward")
        for _ in 0..<600 { motion.step(1.0 / 120, reduceMotion: false) }
        #expect(motion.settled)
        shape = motion.shape(radius: 70, magnification: 3)
        #expect(abs(shape.rho(at: CGPoint(x: shape.center.x, y: shape.center.y + 70)) - 1) < 0.01)
        // Reduce Motion: never deformed
        var calm = ScreenDropMotion()
        calm.aim(at: .zero)
        calm.setVisible(true, animated: false)
        for i in 1...30 {
            calm.aim(at: CGPoint(x: Double(i) * 30, y: 0))
            calm.step(1.0 / 120, reduceMotion: true)
        }
        #expect(calm.xx.value == 0 && calm.tailX.value == 0)
    }

    @Test func theDropSwellsFromAPointAndShrinksAway() {
        var motion = ScreenDropMotion()
        motion.aim(at: CGPoint(x: 50, y: 50))
        #expect(motion.shape(radius: 70, magnification: 3).radius == 0)
        motion.setVisible(true)
        var biggest: CGFloat = 0
        for _ in 0..<120 {
            motion.step(1.0 / 120, reduceMotion: false)
            biggest = max(biggest, motion.shape(radius: 70, magnification: 3).radius)
        }
        #expect(biggest > 72, "it pops a little past its size")
        #expect(biggest <= 70 * ScreenDrop.maxPresence)
        let full = motion.shape(radius: 70, magnification: 3)
        #expect(abs(full.radius - 70) < 0.5 && abs(full.magnification - 3) < 0.01)
        motion.setVisible(false)
        for _ in 0..<240 { motion.step(1.0 / 120, reduceMotion: false) }
        #expect(motion.shape(radius: 70, magnification: 3).radius < 0.5 && motion.settled)
    }

    @Test func theDropPopsInLikeJellyAndFadesInAndOut() {
        // popping up: drawn tall first, then a squash flat, then round (the area stays all along)
        var motion = ScreenDropMotion()
        motion.aim(at: CGPoint(x: 50, y: 50))
        motion.setVisible(true)
        var tallest = 0.0, flattest = 0.0, firstOpacity: Double?
        for i in 0..<120 {
            motion.step(1.0 / 120, reduceMotion: false)
            let shape = motion.shape(radius: 70, magnification: 3)
            if firstOpacity == nil { firstOpacity = shape.opacity }
            let s = motion.xx.value + motion.pop.value
            if i < 40 { tallest = min(tallest, s) } else { flattest = max(flattest, s) }
        }
        #expect(tallest < -0.1, "taller than wide as it pops up")
        #expect(flattest > 0.03, "then a squash")
        #expect(firstOpacity! < 0.5, "it fades in")
        for _ in 0..<240 { motion.step(1.0 / 120, reduceMotion: false) }
        #expect(motion.settled && motion.shape(radius: 70, magnification: 3).opacity == 1)
        // going: it squashes flat as it shrinks and fades out
        motion.setVisible(false)
        var squash = 0.0, faded = false
        for _ in 0..<30 {
            motion.step(1.0 / 120, reduceMotion: false)
            squash = max(squash, motion.pop.value)
            faded = faded || motion.shape(radius: 70, magnification: 3).opacity < 0.5
        }
        #expect(squash > 0.05 && faded)
        // Reduce Motion: no wobble
        var calm = ScreenDropMotion()
        calm.aim(at: .zero)
        calm.setVisible(true, reduceMotion: true)
        for _ in 0..<60 { calm.step(1.0 / 120, reduceMotion: true) }
        #expect(calm.pop.value == 0)
    }

    @Test func aTapIsSpottedTheMomentTheFingersLift() {
        var s = ScreenTapSpotter()
        // one finger, quick and still
        s.down(fingers: 1, at: 10)
        s.moved(3)
        #expect(s.allUp(at: 10.12) == 1)
        // two fingers (the second a moment later)
        s.down(fingers: 1, at: 20)
        s.down(fingers: 2, at: 20.03)
        #expect(s.allUp(at: 20.15) == 2)
        // held: a press (it arms a drag), not a tap
        s.down(fingers: 1, at: 30)
        #expect(s.allUp(at: 30 + ScreenHoldToDrag.delay + 0.01) == nil)
        // moved: a drag
        s.down(fingers: 1, at: 40)
        s.moved(25)
        #expect(s.allUp(at: 40.1) == nil)
        // taken by the system; nonsense distances spoil it too
        s.down(fingers: 1, at: 50)
        s.cancel()
        #expect(s.allUp(at: 50.1) == nil)
        s.down(fingers: 1, at: 60)
        s.moved(.nan)
        #expect(s.allUp(at: 60.1) == nil)
        // each sequence starts afresh
        s.down(fingers: 1, at: 70)
        #expect(s.allUp(at: 70.1) == 1)
        #expect(s.allUp(at: 70.2) == nil)
    }

    @MainActor @Test func theDropReadsTheDecodersPictures() throws {
        // the decoder's usual output (420v / 420f), BGRA, and a format the shader doesn't read (converted first)
        let renderer = try #require(ScreenDropRenderer.shared)
        let formats: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                 kCVPixelFormatType_32BGRA, kCVPixelFormatType_422YpCbCr8]
        for format in formats {
            var buffer: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, format, attributes as CFDictionary, &buffer) == kCVReturnSuccess)
            let made = try #require(buffer)
            let source = try #require(renderer.source(made), "format \(format)")
            #expect(source.planes.count == (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 2 : 1))
            #expect(source.uv == SIMD4(0, 0, 1, 1))
        }
    }

    @Test func videoPicturesConvertToTheRightColors() {
        func rgb(_ y: Float, _ cb: Float, _ cr: Float, full: Bool, matrix: String? = nil) -> SIMD3<Float> {
            let k = ScreenDrop.lumaWeights(matrix: matrix)
            let (rows, offset) = ScreenDrop.yuvToRGB(kr: k.kr, kb: k.kb, fullRange: full)
            let v = SIMD3(y, cb, cr) - offset
            return SIMD3(simd_dot(rows[0], v), simd_dot(rows[1], v), simd_dot(rows[2], v))
        }
        func close(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool { simd_length(a - b) < 0.01 }
        // video range: 16 is black, 235 white; full range: 0 and 255
        #expect(close(rgb(16 / 255, 128 / 255, 128 / 255, full: false), .zero))
        #expect(close(rgb(235 / 255, 128 / 255, 128 / 255, full: false), SIMD3(1, 1, 1)))
        #expect(close(rgb(1, 128 / 255, 128 / 255, full: true), SIMD3(1, 1, 1)))
        // BT.709 red (video range 63, 102, 240)
        #expect(close(rgb(63 / 255, 102 / 255, 240 / 255, full: false), SIMD3(1, 0, 0)))
        // BT.601 red (81, 90, 240)
        #expect(close(rgb(81 / 255, 90 / 255, 240 / 255, full: false, matrix: "ITU_R_601_4"), SIMD3(1, 0, 0)))
    }

    @Test func theLoupesSpringsSettleBounceAndKeepTheirSpeedWhenRetargeted() {
        // a bouncy spring overshoots, then settles on its target
        var s = ScreenSpring(0)
        s.target = 1
        var peak = 0.0
        for _ in 0..<120 { s.step(1.0 / 120, ScreenLoupe.appear); peak = max(peak, s.value) }
        #expect(peak > 1.02, "springy: it overshoots")
        #expect(s.settled(epsilon: 0.01))
        // critically damped: never past the target
        var c = ScreenSpring(1)
        c.target = 0
        var low = 1.0
        for _ in 0..<120 { c.step(1.0 / 120, ScreenLoupe.disappear); low = min(low, c.value) }
        #expect(low > -0.001 && c.settled(epsilon: 0.01))
        // the follow spring is most of the way there within a tenth of a second
        var f = ScreenSpring(0)
        f.target = 100
        for _ in 0..<12 { f.step(1.0 / 120, ScreenLoupe.follow) }
        #expect(f.value > 70)
        // retargeting keeps the velocity (no jump, no stop)
        let v = f.velocity
        f.target = 200
        #expect(f.velocity == v)
        // a long frame stays stable; nonsense is ignored
        var big = ScreenSpring(0)
        big.target = 1
        big.step(0.5, ScreenLoupe.follow)
        #expect(abs(big.value - 1) < 0.1)
        big.step(.nan, ScreenLoupe.follow)
        #expect(big.value.isFinite)
    }

    @MainActor @Test func thePictureSitsOnTopOfATrackpadAndFullScreenFillsTheScreen() {
        // portrait: full width at the top, the surface below it down to the area's bottom
        let tall = CGRect(x: 0, y: 59, width: 390, height: 700)
        let (picture, pad) = ScreenPageLayout.layout(area: tall, aspect: 1.6)
        #expect(picture == CGRect(x: 0, y: 59, width: 390, height: 243))
        let p = pad
        #expect(p?.minY == picture.maxY + ScreenPageLayout.padGap && p?.maxY == tall.maxY)
        #expect(p?.minX == ScreenPageLayout.padGap && p?.width == 390 - 2 * ScreenPageLayout.padGap)
        // full screen (no surface): aspect-fit, centered
        let wide = CGRect(x: 120, y: 0, width: 612, height: 372)
        let (fit, none) = ScreenPageLayout.layout(area: wide, aspect: 1.6, pad: false)
        #expect(none == nil && fit.height == 372 && fit.width == 595 && fit.midX.rounded() == wide.midX.rounded())
        // wide with the surface (an iPad in landscape): the picture narrows, centered, to leave the surface its height
        let (narrow, under) = ScreenPageLayout.layout(area: wide, aspect: 1.6)
        #expect(narrow.minY == 0 && narrow.height == 372 - ScreenPageLayout.minPadHeight - ScreenPageLayout.padGap)
        #expect(narrow.midX.rounded() == wide.midX.rounded() && under?.height == ScreenPageLayout.minPadHeight)
        // not enough room under a full-width picture: it narrows too
        let short = CGRect(x: 0, y: 0, width: 390, height: 243 + 12 + 150)
        #expect(ScreenPageLayout.layout(area: short, aspect: 1.6).pad?.height == ScreenPageLayout.minPadHeight)
        // too little room for both: the picture alone
        let tiny = CGRect(x: 0, y: 0, width: 390, height: ScreenPageLayout.minPadHeight + 12 + 100)
        #expect(ScreenPageLayout.layout(area: tiny, aspect: 1.6).pad == nil)
        #expect(ScreenPageLayout.layout(area: .zero, aspect: 1.6).picture == .zero)
    }

    // MARK: Zoom

    @Test func fittedThePictureFillsItsFrame() {
        let size = CGSize(width: 400, height: 250)
        let z = ScreenZoom()
        #expect(!z.zoomed)
        #expect(z.frame(in: size) == CGRect(origin: .zero, size: size))
        #expect(z.point(at: CGPoint(x: 100, y: 125), in: size) == CGPoint(x: 0.25, y: 0.5))
    }

    @Test func zoomedInThePictureAlwaysCoversItsFrame() {
        let size = CGSize(width: 400, height: 250)
        var z = ScreenZoom(scale: 2, center: CGPoint(x: 0, y: 1))
        z.clampCenter()
        #expect(z.center == CGPoint(x: 0.25, y: 0.75))
        let f = z.frame(in: size)
        #expect(f == CGRect(x: 0, y: -250, width: 800, height: 500))
        // a center past the edge (not clamped) still keeps the picture over the frame
        let loose = ScreenZoom(scale: 2, center: CGPoint(x: 1.2, y: -0.3)).frame(in: size)
        #expect(loose.minX == 400 - 800 && loose.minY == 0)
    }

    @Test func aPinchKeepsTheSpotUnderTheFingers() {
        let size = CGSize(width: 400, height: 250)
        var z = ScreenZoom()
        let at = CGPoint(x: 300, y: 100)
        let anchor = z.point(at: at, in: size)
        z.scale = 3
        z.place(anchor, at: at, in: size)
        let back = z.point(at: at, in: size)
        #expect(abs(back.x - anchor.x) < 1e-9 && abs(back.y - anchor.y) < 1e-9)
    }

    @Test func thePinchsScaleGivesWayPastItsLimits() {
        #expect(ScreenZoom.clampedScale(0.5, rubber: false) == 1)
        #expect(ScreenZoom.clampedScale(9, rubber: false) == ScreenZoom.maxScale)
        let under = ScreenZoom.clampedScale(0.5, rubber: true)
        #expect(under < 1 && under > 0.5)
        let over = ScreenZoom.clampedScale(ScreenZoom.maxScale + 2, rubber: true)
        #expect(over > ScreenZoom.maxScale && over < ScreenZoom.maxScale + 2)
        #expect(ScreenZoom.clampedScale(.nan, rubber: true) == 1)
    }

    @Test func zoomedInWhatShowsFollowsThePointerOnlyNearItsEdges() {
        var z = ScreenZoom(scale: 2, center: CGPoint(x: 0.5, y: 0.5))
        // shows 0.25…0.75; the pointer well inside: nothing moves
        z.follow(CGPoint(x: 0.5, y: 0.6))
        #expect(z.center == CGPoint(x: 0.5, y: 0.5))
        // past the margin on the right: just enough to keep it that far in
        z.follow(CGPoint(x: 0.8, y: 0.5))
        let right = z.center.x + 0.5 / z.scale - ScreenZoom.followMargin / z.scale
        #expect(abs(right - 0.8) < 1e-9 && z.center.y == 0.5)
        // to the corner: as far as the edges let it
        z.follow(CGPoint(x: 1, y: 1))
        #expect(z.center == CGPoint(x: 0.75, y: 0.75))
        // fitted: never moves
        var fitted = ScreenZoom()
        fitted.follow(CGPoint(x: 0.9, y: 0.1))
        #expect(fitted == ScreenZoom())
    }

    // MARK: Gesture card

    @Test func theCardShowsOnceThenNotAgain() {
        var hints = ScreenGestureHints(seen: false)
        let first = hints.take()
        let second = hints.take()
        #expect(first && !second)
        #expect(hints == ScreenGestureHints(seen: true))
    }

    @Test func theCardListsTheTrackpadsGestures() {
        let rows = ScreenGestureRow.rows
        #expect(rows.count == 7)
        #expect(rows.allSatisfy { !$0.gesture.isEmpty && !$0.action.isEmpty && !$0.symbol.isEmpty })
        #expect(rows.first?.symbol == "cursorarrow.motionlines")
        #expect(rows.map(\.symbol).contains("hand.draw") && rows.map(\.symbol).contains("cursorarrow.click.2"))
        #expect(rows.map(\.symbol).contains("character.cursor.ibeam"))
        // nothing zooms any more
        #expect(!rows.map(\.symbol).contains("arrow.up.left.and.arrow.down.right"))
    }

    // MARK: Live playback while a finger is down

    @Test func aFingerDownIsLiveAndItLingersAfterTheLastLifts() {
        var i = ScreenInteractivity()
        let t0 = ContinuousClock.now
        let v18 = i.began()
        #expect(v18)
        let v19 = i.began()
        #expect(!v19, "already live")
        let until = i.ended(at: t0)
        #expect(until == t0 + ScreenInteractivity.linger)
        #expect(i.interactive)
        let v20 = i.expire(at: t0 + .milliseconds(599))
        #expect(!v20)
        // a finger back within the linger: still live, no switch
        let v21 = i.began()
        #expect(!v21)
        let v22 = i.expire(at: t0 + .seconds(5))
        #expect(!v22, "a finger is down")
        _ = i.ended(at: t0 + .seconds(5))
        let v23 = i.expire(at: t0 + .seconds(5) + .milliseconds(600))
        #expect(v23)
        #expect(!i.interactive)
        let v24 = i.ended(at: t0)
        #expect(v24 == nil, "not live: nothing to end")
        _ = i.began()
        let v25 = i.reset()
        let v26 = i.reset()
        #expect(v25 && !i.interactive && !v26)
    }

    @Test func liveShowsEachPictureAtOnceAndKeepsMeasuring() {
        var core = ScreenPlayout<Int>()
        core.evenPace = true
        let mac = 1_761_170_000.0, host = 5_000.0
        for i in 0..<20 {
            let v27 = core.push(i, macTime: mac + Double(i) / 30, arrival: host + Double(i) / 30 + 0.04 + (i % 3 == 0 ? 0.012 : 0))
            #expect(v27 == (i == 0 ? .now : .queued))
            _ = core.next(target: host + Double(i) / 30 + 0.2)
        }
        let depth = core.depth, base = core.base
        #expect(core.hold > 0 && core.paceInterval != nil)
        #expect(abs(core.contentInterval - 1.0 / 30) < 0.002)
        core.interactive = true
        #expect(core.hold == 0 && core.paceInterval == nil)
        // shown on arrival (what waited is dropped), sampled all the same: the Mac speeding up to 60 fps is seen
        _ = core.push(99, macTime: mac + 0.7, arrival: host + 0.74)
        for i in 0..<20 {
            let t = 0.7 + Double(i + 1) / 60
            let v28 = core.push(100 + i, macTime: mac + t, arrival: host + t + 0.04)
            #expect(v28 == .now)
        }
        #expect(core.queued == 0)
        #expect(core.contentInterval < 1.0 / 30 - 0.003)
        #expect(core.base == base)
        core.interactive = false
        // back to smooth: the buffer carries on from what it measured (not the 25 ms start)
        #expect(abs(core.depth - depth) < 0.01 && core.hold > 0 && core.paceInterval != nil)
        let v29 = core.push(200, macTime: mac + 1.1, arrival: host + 1.14)
        #expect(v29 == .queued)
    }

    @Test func theStatsSayLiveAndTheReportSaysLatency() {
        let stats = ScreenStreamStats()
        stats.streamStarted(mode: .smooth, at: 100)
        stats.shown(decodeMs: 2, at: 100.1)
        stats.shown(decodeMs: 2, at: 100.2)
        stats.setInteractive(true)
        let live = stats.take(host: 100.3)
        #expect(live.interactive && live.line.hasSuffix(" · live"))
        #expect(live.playout?.mode == .latency)
        stats.setInteractive(false)
        let smooth = stats.take(host: 100.4)
        #expect(!smooth.interactive && !smooth.line.contains("live") && smooth.playout?.mode == .smooth)
    }

    // MARK: Wire

    @Test func aLiveDragsInputOnTheWire() {
        let down = ScreenInput.pointer(.down, display: 91, at: CGPoint(x: 0.3, y: 0.3), modifiers: [.alt])
        #expect(down.json["type"] as? String == "down" && down.json["display"] as? Int == 91)
        #expect(down.json["modifiers"] as? [String] == ["alt"] && down.json["button"] == nil)
        let move = ScreenInput.pointer(.move, display: nil, at: CGPoint(x: 0.32, y: 0.33), button: .left)
        #expect(move.json["type"] as? String == "move" && move.json["button"] as? String == "left")
        #expect(move.json["x"] as? Double == Double(CGFloat(0.32)))
        let up = ScreenInput.pointer(.up, display: nil, at: CGPoint(x: 0.35, y: 0.35))
        #expect(up.json["type"] as? String == "up" && up.json["button"] == nil && up.json["display"] == nil)
        // a plain move as before: no button
        #expect(ScreenInput(.move, x: 0.5, y: 0.5).json["button"] == nil)
    }

    // MARK: Two-finger scroll

    private let picture = CGSize(width: 400, height: 250)

    @Test func aTwoFingerPanBeginsWithItsFirstMovementChangesAndEndsWithTheVelocityAtLift() {
        var scroll = ScreenTwoFingerScroll()
        // the recognizer needed 10 points up to start: that is the began's delta (content further down)
        let began = scroll.began(translation: CGPoint(x: 0, y: -10), size: picture, reporting: true)
        #expect(began == ScreenScrollStep(delta: CGVector(dx: 0, dy: 10.0 / 250), phase: .began))
        // it started straight up: locked to the vertical axis, the fingers' sideways drift is dropped
        #expect(scroll.axis == .vertical)
        let changed = scroll.changed(translation: CGPoint(x: 8, y: -35), size: picture, reporting: true)
        #expect(changed == ScreenScrollStep(delta: CGVector(dx: 0, dy: 25.0 / 250), phase: .changed))
        #expect(scroll.active)
        // lifted moving up at 1000 pt/s: content goes on further down at 4 pictures a second (no sideways glide)
        let ended = scroll.ended(velocity: CGPoint(x: -200, y: -1000), size: picture)
        #expect(ended == ScreenScrollStep(delta: .zero, phase: .ended, velocity: CGVector(dx: 0, dy: 4)))
        #expect(!scroll.active)
        // nothing more to end
        #expect(scroll.ended(velocity: CGPoint(x: 0, y: 100), size: picture) == nil)
    }

    @Test func aPanKeepsToTheAxisItStartedAlongOrMovesFreelyOnADiagonal() {
        #expect(ScreenTwoFingerScroll.axis(for: CGPoint(x: 3, y: -20)) == .vertical)
        #expect(ScreenTwoFingerScroll.axis(for: CGPoint(x: -20, y: 10)) == .horizontal)
        #expect(ScreenTwoFingerScroll.axis(for: CGPoint(x: 12, y: 14)) == .both)
        var scroll = ScreenTwoFingerScroll()
        // too short to tell: undecided, nothing goes yet (no sideways nudge before the lock)
        #expect(scroll.began(translation: CGPoint(x: 3, y: 4), size: picture, reporting: true) == nil)
        #expect(scroll.axis == nil && !scroll.active)
        // decided sideways: the whole travel so far goes as the began, on the horizontal axis; at lift too
        let next = scroll.changed(translation: CGPoint(x: 30, y: 8), size: picture, reporting: true)
        #expect(scroll.axis == .horizontal && next == ScreenScrollStep(delta: CGVector(dx: -30.0 / 400, dy: 0), phase: .began))
        let more = scroll.changed(translation: CGPoint(x: 50, y: 20), size: picture, reporting: true)
        #expect(more == ScreenScrollStep(delta: CGVector(dx: -20.0 / 400, dy: 0), phase: .changed))
        let ended = scroll.ended(velocity: CGPoint(x: 800, y: 300), size: picture)
        #expect(ended?.velocity == CGVector(dx: -2, dy: 0))
        // a diagonal keeps both
        _ = scroll.began(translation: CGPoint(x: 10, y: 10), size: picture, reporting: true)
        #expect(scroll.axis == .both)
        let diag = scroll.changed(translation: CGPoint(x: 30, y: 20), size: picture, reporting: true)
        #expect(diag?.delta == CGVector(dx: -20.0 / 400, dy: -10.0 / 250))
    }

    @Test func aHardFlickIsCappedKeepingItsDirection() {
        let slow = CGVector(dx: 300, dy: -2000)
        #expect(ScreenTwoFingerScroll.capped(slow) == slow)
        let hard = ScreenTwoFingerScroll.capped(CGVector(dx: 0, dy: 9000))
        #expect(hard == CGVector(dx: 0, dy: ScreenTwoFingerScroll.maxLiftSpeed))
        let diag = ScreenTwoFingerScroll.capped(CGVector(dx: 8000, dy: -6000))
        #expect(abs(hypot(diag.dx, diag.dy) - ScreenTwoFingerScroll.maxLiftSpeed) < 0.001)
        #expect(abs(diag.dx / diag.dy - 8000.0 / -6000.0) < 0.0001)
        #expect(ScreenTwoFingerScroll.capped(CGVector(dx: CGFloat.nan, dy: 10)) == .zero)
    }

    @Test func aCancelledPanEndsWithoutVelocityAndOneThatNeverReportedDoesNotEnd() {
        var scroll = ScreenTwoFingerScroll()
        _ = scroll.began(translation: CGPoint(x: 0, y: 10), size: picture, reporting: true)
        #expect(scroll.ended(velocity: nil, size: picture) == ScreenScrollStep(delta: .zero, phase: .ended))
        // lifted before the axis was decided: nothing was reported, nothing ends
        #expect(scroll.began(translation: CGPoint(x: 0, y: 5), size: picture, reporting: true) == nil)
        #expect(scroll.ended(velocity: CGPoint(x: 0, y: 300), size: picture) == nil)
        // not controlling: followed, not reported; control taken mid-pan: the next move begins the gesture
        #expect(scroll.began(translation: CGPoint(x: 0, y: 5), size: picture, reporting: false) == nil)
        #expect(scroll.changed(translation: CGPoint(x: 0, y: 15), size: picture, reporting: false) == nil)
        #expect(scroll.ended(velocity: CGPoint(x: 0, y: 500), size: picture) == nil)
        _ = scroll.began(translation: .zero, size: picture, reporting: false)
        _ = scroll.changed(translation: CGPoint(x: 0, y: 20), size: picture, reporting: false)
        let first = scroll.changed(translation: CGPoint(x: 0, y: 45), size: picture, reporting: true)
        #expect(first == ScreenScrollStep(delta: CGVector(dx: 0, dy: -25.0 / 250), phase: .began))
        // no picture yet: nothing reported, and no velocity at the end
        #expect(scroll.changed(translation: CGPoint(x: 0, y: 50), size: .zero, reporting: true) == nil)
        #expect(scroll.ended(velocity: CGPoint(x: 0, y: 500), size: .zero) == ScreenScrollStep(delta: .zero, phase: .ended))
    }

    @Test func aScrollsPhaseAndVelocityGoOnTheWireOnlyWhenSet() {
        let ended = ScreenInput(.scroll, display: 2, x: 0.5, y: 0.25, dx: 0, dy: 0, phase: .ended, vx: -12.5, vy: 1800)
        let j = ended.json
        #expect(j["type"] as? String == "scroll" && j["phase"] as? String == "ended")
        #expect(j["dx"] as? Double == 0 && j["dy"] as? Double == 0)
        #expect(j["vx"] as? Double == -12.5 && j["vy"] as? Double == 1800)
        let began = ScreenInput(.scroll, x: 0.5, y: 0.5, dx: 0, dy: 3, phase: .began).json
        #expect(began["phase"] as? String == "began" && began["vx"] == nil && began["vy"] == nil)
        // a plain scroll as before
        let plain = ScreenInput(.scroll, x: 0.5, y: 0.5, dx: 0, dy: 3).json
        #expect(plain.keys.sorted() == ["dx", "dy", "type", "x", "y"])
    }
}
