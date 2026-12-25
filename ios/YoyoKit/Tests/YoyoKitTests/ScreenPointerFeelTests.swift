import CoreGraphics
import Foundation
import Testing
@testable import YoyoScreen

/// How the pointer feels under the loupe: a finger on the trackpad and the drop's own motion, frame by frame, as
/// `YoyoTrackpadView` puts them together (`ScreenTrackpad.curve`, `ScreenDropMotion.pointer(from:arrowBy:)`).
@Suite("Pointer feel under the loupe")
struct ScreenPointerFeelTests {
    /// A display drawn as a picture: portrait and landscape phones, an iPad, big displays, and one zoomed in (`area`: the
    /// part of the picture that shows).
    struct Place: CustomStringConvertible {
        var name: String, area: CGRect, picture: CGSize, display: CGFloat
        var m: CGFloat { ScreenLoupe.magnification(picture: picture, displayWidth: display) }
        var radius: CGFloat { ScreenDrop.radius(picture: picture) }
        /// Display points per picture point.
        var factor: Double { Double(display / picture.width) }
        var description: String { name }
        init(_ name: String, _ w: CGFloat, _ h: CGFloat, display: CGFloat, zoom: CGFloat = 1) {
            self.name = name
            area = CGRect(x: 0, y: 0, width: w, height: h)
            picture = CGSize(width: w * zoom, height: h * zoom)
            self.display = display
        }
    }
    static let portrait = Place("portrait", 420, 271, display: 1728), landscape = Place("landscape", 680, 440, display: 1728)
    static let places = [portrait, landscape, Place("small phone", 384, 248, display: 2056), Place("iPad", 1194, 772, display: 1728),
                         Place("4K", 420, 236, display: 3840), Place("zoomed", 420, 271, display: 1728, zoom: 2.5)]

    /// A finger on the trackpad, told 120 times a second (a slow one less often: what counts is its way).
    struct Hand {
        let place: Place
        var motion = ScreenDropMotion(), pointer: CGPoint, arrow: CGPoint
        init(_ place: Place, at p: CGPoint) {
            self.place = place
            (pointer, arrow) = (p, p)
            touch()
        }
        mutating func touch() {
            motion.room = .init(radius: place.radius, magnification: place.m, area: place.area)
            motion.aim(at: pointer)
            motion.setVisible(true)
        }
        /// The last finger lifted long ago: the drop is gone.
        mutating func lift() { motion.setVisible(false); rest(1) }
        mutating func rest(_ seconds: Double) { for _ in 0..<Int(seconds * 120) { frame(.zero, speed: 0) } }
        /// One frame: the finger went `by` at `speed`.
        mutating func frame(_ by: CGVector, speed: Double, _ dt: Double = 1.0 / 120) {
            if by != .zero {
                let gain = ScreenTrackpad.curve(speed: speed, magnification: place.m), way = CGVector(dx: by.dx * gain, dy: by.dy * gain)
                pointer = motion.pointer(from: pointer, arrowBy: way) ?? CGPoint(x: pointer.x + way.dx, y: pointer.y + way.dy)
                motion.aim(at: pointer)
            }
            motion.step(dt, reduceMotion: false)
            arrow = shape.tip
        }
        var shape: ScreenDropShape { motion.shape(radius: place.radius, magnification: place.m, inside: place.area) }
        /// The finger goes `way` at `speed`; `each`: how far (picture points) the arrow and the pointer went in the frame, for
        /// each point the finger went, before and after it.
        mutating func go(_ way: CGVector, speed: Double, _ each: (Hand, Double, Double) -> Void = { _, _, _ in }) {
            let rate = min(max(speed * 0.8, 12), 120), length = Double(hypot(way.dx, way.dy)), n = max(Int((length / speed * rate).rounded()), 1)
            let by = CGVector(dx: way.dx / CGFloat(n), dy: way.dy / CGFloat(n)), step = length / Double(n)
            for _ in 0..<n {
                let (p, a) = (pointer, arrow)
                frame(by, speed: speed, 1 / rate)
                each(self, Double(hypot(arrow.x - a.x, arrow.y - a.y)) / step, Double(hypot(pointer.x - p.x, pointer.y - p.y)) / step)
            }
        }
    }

    static let ways = [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1)].map { CGVector(dx: Double($0.0), dy: Double($0.1)) }
    /// From the middle of `place`, how far the arrow goes to an edge or into a corner: `ScreenDrop.margin` short of it.
    static func out(_ place: Place, _ w: CGVector) -> CGVector {
        CGVector(dx: w.dx * (place.area.width / 2 - ScreenDrop.margin), dy: w.dy * (place.area.height / 2 - ScreenDrop.margin))
    }
    static func middle(_ place: Place) -> CGPoint { CGPoint(x: place.area.midX, y: place.area.midY) }

    // The arrow's speed for one of the finger, from the middle to an edge or a corner, before this was so (the finger moved
    // the pointer alone): portrait 0.30…2.06, landscape 0.30…1.60.
    @Test(arguments: places) func theArrowGoesAsFastForTheFingerInTheMiddleAtAnEdgeAndInACorner(_ place: Place) {
        for w in Self.ways {
            for speed in [20.0, 60, 150, 600] {
                let gain = Double(ScreenTrackpad.curve(speed: speed, magnification: place.m)), out = Self.out(place, w)
                let way = CGVector(dx: out.dx / gain, dy: out.dy / gain)
                var hand = Hand(place, at: Self.middle(place)), arrows: [Double] = [], pointers: [Double] = []
                hand.go(way, speed: speed) { arrows.append($1 / gain); pointers.append($2 / gain) }
                #expect(arrows.min()! > 0.99 && arrows.max()! < 1.01, "\(arrows.min()!)…\(arrows.max()!) at \(speed), \(w)")
                // the pointer: finely at the edge, not much further than the finger in between, no jump from one to the other
                #expect(abs(pointers.last! - 1 / Double(place.m)) < 0.01 && pointers.max()! < 1 / ScreenDrop.leastPace + 0.01, "\(pointers.last!), \(pointers.max()!)")
                let change = zip(pointers, pointers.dropFirst()).map { abs($0 - $1) }.max()!
                if speed == 20 { #expect(change < 0.45, "\(change), \(w)") }
                // and the same way back, evenly too, to where it began
                arrows = []
                hand.go(CGVector(dx: -way.dx, dy: -way.dy), speed: speed) { arrows.append($1 / gain) ; _ = $2 }
                #expect(arrows.min()! > 0.99 && arrows.max()! < 1.01)
                #expect(hypot(hand.pointer.x - place.area.midX, hand.pointer.y - place.area.midY) < 0.01, "back at \(hand.pointer)")
            }
        }
    }

    @Test(arguments: places) func alongAnEdgeAndFromATouchNearOneItGoesEvenlyToo(_ place: Place) {
        let a = place.area
        for (x, y) in [(0.0, 0.0), (12, 40), (30, 30), (60, 8), (100, 100)] {
            var hand = Hand(place, at: CGPoint(x: a.minX + x, y: a.minY + y))
            for w in [CGVector(dx: 60, dy: 0), CGVector(dx: 0, dy: 50), CGVector(dx: -40, dy: -30), CGVector(dx: 30, dy: 70), CGVector(dx: -30, dy: 0)] {
                hand.go(w, speed: 150) { hand, arrow, _ in
                    // (as far as there is an edge in the way)
                    let p = hand.pointer
                    guard p.x > a.minX, p.y > a.minY, p.x < a.maxX, p.y < a.maxY else { return }
                    if abs(arrow - 1) > 0.01 { Issue.record("\(arrow) at \(p), touched at \(x), \(y)") }
                }
            }
        }
    }

    @Test(arguments: places) func slowlyThePointerGoesInFinerStepsThanItDid(_ place: Place) {
        // display points for a phone point of a slow finger; it was 0.55 of the picture everywhere
        let before = 0.55 * place.factor
        for w in Self.ways {
            let gain = Double(ScreenTrackpad.curve(speed: 20, magnification: place.m)), out = Self.out(place, w)
            var hand = Hand(place, at: Self.middle(place)), steps: [Double] = []
            // (each axis by itself: the pointer's direction isn't quite the finger's)
            hand.go(CGVector(dx: out.dx / gain, dy: out.dy / gain), speed: 20) { steps.append($2 * place.factor); _ = $1 }
            #expect(steps.max()! < 0.92 * before, "\(steps.max()!), it was \(before)")
            #expect(steps.last! < 0.35 * before && steps.last! < 0.6, "\(steps.last!) at the edge, it was \(before)")
        }
        // from a touch, to nudge it a little: under a display point
        var hand = Hand(place, at: CGPoint(x: place.area.midX - 40, y: place.area.midY + 30))
        hand.go(CGVector(dx: 4, dy: 0), speed: 20) { if $2 * place.factor > 0.9 { Issue.record("\($2 * place.factor)") }; _ = $1 }
    }

    @Test(arguments: places) func aFlickStillCrossesTheScreen(_ place: Place) {
        let a = place.area
        for (from, w) in [(CGPoint(x: a.minX, y: a.midY), CGVector(dx: 1, dy: 0)), (CGPoint(x: a.midX, y: a.maxY), CGVector(dx: 0, dy: -1))] {
            let length = w.dx != 0 ? a.width : a.height
            for speed in [300.0, 1400] {
                // no more of the finger's way than it took over the plain picture
                var hand = Hand(place, at: from)
                let needs = length / ScreenTrackpad.curve(speed: speed)
                hand.go(CGVector(dx: w.dx * needs, dy: w.dy * needs), speed: speed)
                #expect(w.dx != 0 ? hand.pointer.x == a.maxX : hand.pointer.y == a.minY, "\(hand.pointer) at \(speed)")
            }
        }
        // from the normal speed on, the curve is what it was; below, it only ever rises, without a jump
        for speed in stride(from: 150.0, to: 2000, by: 50) { #expect(ScreenTrackpad.curve(speed: speed, magnification: place.m) == ScreenTrackpad.curve(speed: speed)) }
        let gains = stride(from: 0.0, through: 200, by: 1).map { ScreenTrackpad.curve(speed: $0, magnification: place.m) }
        #expect(zip(gains, gains.dropFirst()).allSatisfy { $0 <= $1 && $1 - $0 < 0.012 })
        #expect(ScreenTrackpad.curve(speed: 20, magnification: 1) == ScreenTrackpad.preciseGain)
        #expect(ScreenTrackpad.curve(speed: .nan, magnification: 2) == ScreenTrackpad.curve(speed: 0, magnification: 2))
        #expect(ScreenTrackpad.curve(speed: 20, magnification: .nan) == ScreenTrackpad.preciseGain)
    }

    @Test(arguments: places) func thePointerReachesTheLastPixelAndTheArrowIsAlwaysOnIt(_ place: Place) {
        let a = place.area
        for w in Self.ways {
            for speed in [20.0, 150, 3000] {
                var hand = Hand(place, at: Self.middle(place))
                let gain = Double(ScreenTrackpad.curve(speed: speed, magnification: place.m)), out = Self.out(place, w)
                hand.go(CGVector(dx: out.dx * 1.1 / gain, dy: out.dy * 1.1 / gain), speed: speed) { hand, _, _ in
                    let s = hand.shape, rho = s.rho(at: s.tip), under = s.source(at: s.tip)
                    if s.focus != hand.pointer { Issue.record("shows \(s.focus) for \(hand.pointer)") }
                    if rho > 1 + 1e-4 { Issue.record("outside at \(hand.pointer)") }
                    if rho < 1 - 1e-9, hypot(under.x - hand.pointer.x, under.y - hand.pointer.y) * s.magnification > 0.75 { Issue.record("on \(under), not \(hand.pointer)") }
                }
                #expect(w.dx == 0 ? hand.pointer.x == a.midX : hand.pointer.x == (w.dx < 0 ? a.minX : a.maxX))
                #expect(w.dy == 0 ? hand.pointer.y == a.midY : hand.pointer.y == (w.dy < 0 ? a.minY : a.maxY))
            }
        }
    }

    @Test(arguments: places) func aFingerAtRestLetsItBeAndThereAndBackEndsWhereItBegan(_ place: Place) {
        let a = place.area
        // wherever the touch came down: near the edges, in the corners, in between; within what the arrow can do there
        for (x, y) in [(0.5, 0.5), (0.3, 0.4), (0.12, 0.5), (0.05, 0.08), (0.9, 0.93), (0.5, 0.2), (0.8, 0.5)] {
            let start = CGPoint(x: a.minX + a.width * x, y: a.minY + a.height * y)
            var hand = Hand(place, at: start)
            let paths = [CGVector(dx: 30, dy: 10), CGVector(dx: -8, dy: 25), CGVector(dx: 0, dy: -20), CGVector(dx: 45, dy: 0), CGVector(dx: -12, dy: -6)]
                .map { CGVector(dx: x > 0.6 ? -$0.dx : $0.dx, dy: y > 0.6 ? -$0.dy : $0.dy) }
            // over and over, in one touch, and with the drop gone and come again in between
            for round in 0..<12 {
                for w in paths { hand.go(w, speed: 90) }
                let rests = hand
                hand.rest(0.5)
                #expect(hand.pointer == rests.pointer && hypot(hand.arrow.x - rests.arrow.x, hand.arrow.y - rests.arrow.y) < 1e-9, "it drifts")
                for w in paths.reversed() { hand.go(CGVector(dx: -w.dx, dy: -w.dy), speed: 90) }
                #expect(hypot(hand.pointer.x - start.x, hand.pointer.y - start.y) < 0.02, "\(hand.pointer), not \(start), round \(round)")
                if round % 3 == 2 { hand.lift(); hand.touch() }
            }
        }
    }

    @Test func aDropThatComesUpWhileTheLastOneGoesTakesTheArrowOnFromThere() {
        for place in Self.places {
            for frames in [1, 6, 12, 25] {
                for w in Self.ways {
                    var hand = Hand(place, at: Self.middle(place))
                    let out = Self.out(place, w)
                    hand.go(CGVector(dx: out.dx * 0.9, dy: out.dy * 0.9), speed: 150)
                    hand.motion.setVisible(false)
                    for _ in 0..<frames { hand.frame(.zero, speed: 0) }
                    let at = hand.arrow
                    hand.motion.setVisible(true)
                    #expect(hypot(hand.shape.tip.x - at.x, hand.shape.tip.y - at.y) < 0.02, "\(at) → \(hand.shape.tip)")
                    let p = hand.pointer
                    for way in [CGVector(dx: -w.dx * 30, dy: -w.dy * 30), CGVector(dx: w.dx * 30, dy: w.dy * 30)] {
                        hand.go(way, speed: 150) { _, arrow, _ in if abs(arrow - 1) > 0.01 { Issue.record("\(arrow) after \(frames), \(w), \(place)") } }
                    }
                    #expect(hypot(hand.pointer.x - p.x, hand.pointer.y - p.y) < 0.02)
                }
            }
        }
    }

    /// Zoomed in, the picture goes under the arrow once it is near the edge of what shows (`ScreenZoom.follow`).
    @Test func zoomedInThePictureGoesOnUnderTheArrowEvenly() {
        for canvas in [CGSize(width: 420, height: 271), CGSize(width: 680, height: 440)] {
            for w in Self.ways {
                var zoom = ScreenZoom(scale: 2.5), motion = ScreenDropMotion(), p = CGPoint(x: 0.5, y: 0.5)
                let r = ScreenDrop.radius(picture: zoom.frame(in: canvas).size), m = ScreenLoupe.magnification(picture: zoom.frame(in: canvas).size, displayWidth: 1728)
                func place(_ q: CGPoint) -> CGPoint { let f = zoom.frame(in: canvas); return CGPoint(x: f.minX + q.x * f.width, y: f.minY + q.y * f.height) }
                func aim() {
                    motion.room = .init(radius: r, magnification: m, area: CGRect(origin: .zero, size: canvas), picture: zoom.frame(in: canvas))
                    motion.aim(at: place(p))
                }
                aim()
                motion.setVisible(true, animated: false)
                // the finger goes `n` points; how far the pointer goes on the picture for each, and the picture under it
                func go(_ w: CGVector, _ n: Int) -> [(pointer: SIMD2<Double>, picture: SIMD2<Double>)] {
                    (0..<n).map { _ in
                        let f = zoom.frame(in: canvas), was = p, q = motion.pointer(from: place(p), arrowBy: w)!
                        p = ScreenTrackpad.clamp(CGPoint(x: (q.x - f.minX) / f.width, y: (q.y - f.minY) / f.height))
                        zoom.follow(p)
                        aim()
                        let shape = motion.shape(radius: r, magnification: m, inside: CGRect(origin: .zero, size: canvas))
                        #expect(hypot(shape.focus.x - place(p).x, shape.focus.y - place(p).y) < 1e-6)
                        let now = zoom.frame(in: canvas)
                        return (SIMD2(Double(abs(p.x - was.x) * f.width), Double(abs(p.y - was.y) * f.height)), SIMD2(Double(abs(now.minX - f.minX)), Double(abs(now.minY - f.minY))))
                    }
                }
                // out until the picture has gone all the way: evenly, and not much faster than the finger
                let on = go(w, 700)
                for i in 0..<2 where (i == 0 ? w.dx : w.dy) != 0 {
                    let steps = on.filter { $0.picture[i] > 0 && abs($0.picture[i] - $0.pointer[i]) < 1e-6 }.map { $0.pointer[i] }.dropLast()
                    #expect(steps.count > 100 && steps.max()! - steps.min()! < 1e-6 && steps[0] > 1 && steps[0] < 1.7, "\(steps.count): \(steps.min() ?? 0)…\(steps.max() ?? 0) for \(w)")
                }
                // there and back, over and over: the same place each time
                let back = CGVector(dx: -w.dx, dy: -w.dy)
                (p, zoom) = (CGPoint(x: 0.5, y: 0.5), ScreenZoom(scale: 2.5))
                aim()
                _ = go(w, Int(max(canvas.width, canvas.height) / 2))
                _ = go(back, 60)
                let here = p
                for _ in 0..<5 { _ = go(w, 60); _ = go(back, 60) }
                #expect(hypot(p.x - here.x, p.y - here.y) < 1e-6, "\(here) → \(p)")
                // and all the way to the last pixel
                _ = go(w, 2500)
                #expect((w.dx == 0 || p.x == (w.dx > 0 ? 1 : 0)) && (w.dy == 0 || p.y == (w.dy > 0 ? 1 : 0)), "\(p) for \(w)")
            }
        }
    }
}
