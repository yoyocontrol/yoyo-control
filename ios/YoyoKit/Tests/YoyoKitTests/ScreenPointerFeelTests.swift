import CoreGraphics
import Foundation
import Testing
import simd
@testable import YoyoScreen

/// How the pointer feels under the loupe: a finger on the trackpad and the drop's own motion, frame by frame, as
/// `YoyoTrackpadView` puts them together (`ScreenTrackpad.curve`, `ScreenTrackpad.arrowShare`,
/// `ScreenDropMotion.pointer(from:by:arrow:)`).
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
        /// How far a slow finger takes the pointer over what the glass shows, for each point it goes: as far as itself; under
        /// a glass that magnifies little (below 1 / 0.55), what the plain curve gives.
        var slowGlassPace: Double { min(1, 0.55 * Double(m)) }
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
        var motion = ScreenDropMotion(), pointer: CGPoint, arrow: CGPoint, reduce = false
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
        mutating func rest(_ seconds: Double) {
            for _ in 0..<Int(seconds * 120) { motion.step(1.0 / 120, reduceMotion: reduce) }
            arrow = shape.tip
        }
        /// One frame: the finger went `by` at `speed`.
        mutating func frame(_ by: CGVector, speed: Double, _ dt: Double = 1.0 / 120) {
            if by != .zero {
                let gain = ScreenTrackpad.curve(speed: speed, magnification: place.m), way = CGVector(dx: by.dx * gain, dy: by.dy * gain)
                pointer = motion.pointer(from: pointer, by: way, arrow: ScreenTrackpad.arrowShare(speed: speed)) ?? CGPoint(x: pointer.x + way.dx, y: pointer.y + way.dy)
                motion.aim(at: pointer, jump: reduce)
            }
            motion.step(dt, reduceMotion: reduce)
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
    /// From the middle of `place`, how far it is to an edge or into a corner.
    static func out(_ place: Place, _ w: CGVector) -> CGVector { CGVector(dx: w.dx * place.area.width / 2, dy: w.dy * place.area.height / 2) }
    static func middle(_ place: Place) -> CGPoint { CGPoint(x: place.area.midX, y: place.area.midY) }

    /// Phones upright and on their side, a 16:9 picture on each, displays 1728, 2560 and 3840 wide.
    static let screens = [1728.0, 2560, 3840].flatMap { [Place("upright, \(Int($0))", 384, 216, display: $0), Place("on its side, \(Int($0))", 699, 393, display: $0)] }

    /// Display points the pointer goes for one of the finger, on the way from the middle to the edge at `w`: (its distance
    /// from the edge in the drop's radii, that).
    static func paces(_ place: Place, _ w: CGVector, speed: Double) -> [(at: Double, pace: Double)] {
        let step = 1 / Double(ScreenTrackpad.curve(speed: speed, magnification: place.m)), a = place.area
        var hand = Hand(place, at: middle(place)), all: [(Double, Double)] = []
        while true {
            let was = hand.pointer
            hand.frame(CGVector(dx: w.dx * step, dy: w.dy * step), speed: speed)
            let p = hand.pointer, left = min(p.x - a.minX, a.maxX - p.x, p.y - a.minY, a.maxY - p.y)
            guard left > 0 else { return all }
            all.append((Double((w.dx != 0 ? min(p.x - a.minX, a.maxX - p.x) : min(p.y - a.minY, a.maxY - p.y)) / place.radius), Double(hypot(p.x - was.x, p.y - was.y)) / step * place.factor))
        }
    }

    /// In display points: 2 for one of the finger's (`ScreenLoupe.targetScale`), 1.36 where the glass magnifies only 1.6
    /// times (1728 wide on a phone on its side).
    @Test func aSlowFingerTakesThePointerAsFarEverywhereOnEveryDisplay() {
        for place in Self.screens {
            let all = Self.ways.prefix(4).flatMap { Self.paces(place, $0, speed: 20).map(\.pace) }
            #expect(all.count > 400 && all.max()! < all.min()! * 1.001, "\(place): \(all.min()!)…\(all.max()!)")
            #expect(abs(all[0] - place.slowGlassPace / Double(place.m) * place.factor) < 0.001, "\(place): \(all[0])")
            #expect(abs(all[0] - (place.m == ScreenLoupe.minMagnification ? 1.3596 : 2)) < 0.001, "\(place): \(all[0])")
        }
    }

    /// From the middle to every edge and into every corner, and back: over what the glass shows, the pointer goes as far as
    /// the finger, frame by frame.
    @Test(arguments: screens + places) func aSlowFingerTakesThePointerAsFarInTheGlassAsItGoesItself(_ place: Place) {
        let a = place.area, m = Double(place.m)
        #expect(place.m * ScreenTrackpad.preciseGain < 1 || place.slowGlassPace == 1)
        for w in Self.ways {
            for speed in [5.0, 20, 25] {
                var hand = Hand(place, at: Self.middle(place)), frames = 0
                let out = Self.out(place, w), finger = m / place.slowGlassPace
                func check(_ hand: Hand, _: Double, _ pointer: Double) {
                    // (the frame that comes to the edge ends there)
                    let p = hand.pointer
                    guard w.dx == 0 || (p.x > a.minX && p.x < a.maxX), w.dy == 0 || (p.y > a.minY && p.y < a.maxY) else { return }
                    frames += 1
                    if abs(pointer * m - place.slowGlassPace) > 0.001 { Issue.record("\(pointer * m) at \(p), \(w), \(speed), \(place)") }
                }
                hand.go(CGVector(dx: out.dx * 0.999 * finger, dy: out.dy * 0.999 * finger), speed: speed, check)
                hand.go(CGVector(dx: -out.dx * 0.999 * finger, dy: -out.dy * 0.999 * finger), speed: speed, check)
                #expect(frames > 100)
                #expect(hypot(hand.pointer.x - a.midX, hand.pointer.y - a.midY) < 0.02)
            }
        }
    }

    /// The curve under every magnification there is, and those around where it stops being finer than the plain one.
    @Test func theCurveRisesEvenlyFromTheFingersOwnWayToThePlainCurve() {
        for m in [1, 1.01, 1.2, 1.6, 1.8, 1 / 0.55, 1.83, 2, 2.25, 3, 4, 5, 6] as [CGFloat] {
            for speed in [0.0, 5, 20, 25] {
                #expect(abs(ScreenTrackpad.curve(speed: speed, magnification: m) * m - min(1, 0.55 * m)) < 1e-9, "\(m), \(speed)")
            }
            let speeds = stride(from: 0.0, through: 1600, by: 0.1), gains = speeds.map { ScreenTrackpad.curve(speed: $0, magnification: m) }
            #expect(zip(gains, gains.dropFirst()).allSatisfy { $0 <= $1 && $1 - $0 < 0.002 }, "\(m)")
            #expect(zip(speeds, gains).allSatisfy { $1 <= ScreenTrackpad.curve(speed: $0) && ($0 < 150 || $1 == ScreenTrackpad.curve(speed: $0)) }, "\(m)")
            #expect(abs(ScreenTrackpad.curve(speed: 149.999, magnification: m) - 1) < 1e-4, "\(m)")
        }
        // the curve from the normal speed on, as it always was
        for (speed, gain) in [(150.0, 1), (300, 1.57916), (600, 2.21014), (1000, 2.52998), (1400, 2.6), (3000, 2.6)] {
            #expect(abs(ScreenTrackpad.curve(speed: speed, magnification: 2.25) - gain) < 1e-4, "\(speed)")
        }
    }

    @Test(arguments: screens + places) func upAndDownIsAsSidewaysAtEverySpeed(_ place: Place) {
        for speed in [20.0, 40, 60, 100, 150, 600] {
            let sideways = Self.paces(place, CGVector(dx: -1, dy: 0), speed: speed), up = Self.paces(place, CGVector(dx: 0, dy: -1), speed: speed)
            for (at, pace) in up {
                // the same distance from the edge
                guard let same = sideways.min(by: { abs($0.at - at) < abs($1.at - at) }), abs(same.at - at) < 0.05 else { continue }
                // (faster, up and down has no room to come to it as softly in the middle)
                #expect(abs(pace / same.pace - 1) < (speed <= 60 ? 0.2 : 0.35), "\(pace) up, \(same.pace) sideways, \(at) from the edge at \(speed)")
            }
        }
    }

    @Test func aFasterFingerNeverTakesThePointerLessFarAndNeitherItNorTheArrowRunsAway() {
        for place in Self.screens + Self.places {
            for w in [CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1)] {
                var last: [Double]?
                for speed in [20.0, 30, 40, 50, 65, 80, 100, 125, 150, 300, 1400] {
                    // in the middle, half way, as good as at the edge
                    let out = Self.out(place, w), gain = ScreenTrackpad.curve(speed: speed, magnification: place.m), m = Self.middle(place)
                    let now = [0.0, 0.3, 0.5, 0.7, 0.97].map { part -> Double in
                        var hand = Hand(place, at: m)
                        hand.pointer = CGPoint(x: m.x + out.dx * part, y: m.y + out.dy * part)
                        hand.motion.aim(at: hand.pointer)
                        hand.rest(0.1)
                        let (p, a) = (hand.pointer, hand.arrow), step = 0.5 / gain
                        hand.frame(CGVector(dx: w.dx * step, dy: w.dy * step), speed: speed)
                        let pointer = Double(hypot(hand.pointer.x - p.x, hand.pointer.y - p.y) / 0.5), arrow = Double(hypot(hand.arrow.x - a.x, hand.arrow.y - a.y) / 0.5)
                        // for what the finger's speed asks: the pointer no less than half of it at a slow one's…
                        #expect(pointer > 0.99 / (1 + ScreenTrackpad.arrowShare(speed: speed) * Double(place.m - 1)) && pointer < 1.6, "pointer \(pointer), \(part) out at \(speed), \(place)")
                        #expect(speed < 150 || (arrow > 0.45 && arrow < 1.7), "arrow \(arrow), \(part) out at \(speed), \(place)")
                        return pointer * Double(gain)
                    }
                    if let last { #expect(zip(last, now).allSatisfy { $1 > $0 * 0.99 }, "\(last) → \(now) at \(speed), \(place)") }
                    last = now
                }
            }
        }
    }

    /// The same at every speed between a slow finger and the normal one, in steps of 1 pt/s, with the drop lying at an edge or
    /// in a corner, where the arrow goes the farthest for each of the pointer's points.
    @Test(arguments: screens + places) func atAnEdgeAndInACornerEveryBitFasterTakesBothAtLeastAsFar(_ place: Place) {
        for w in Self.ways {
            let out = Self.out(place, w), m = Self.middle(place)
            var hand = Hand(place, at: m)
            hand.pointer = CGPoint(x: m.x + out.dx * 0.97, y: m.y + out.dy * 0.97)
            hand.motion.aim(at: hand.pointer)
            hand.rest(1)
            var most = (pointer: 0.0, arrow: 0.0)
            for speed in stride(from: 20.0, through: 200, by: 1) {
                var now = hand
                let step = 0.2 / Double(hypot(w.dx, w.dy))
                // (the arrow is where it goes at once: no waiting for its spring)
                now.reduce = true
                now.frame(CGVector(dx: w.dx * step, dy: w.dy * step), speed: speed)
                let pointer = Double(hypot(now.pointer.x - hand.pointer.x, now.pointer.y - hand.pointer.y)) / 0.2
                let arrow = Double(hypot(now.arrow.x - hand.arrow.x, now.arrow.y - hand.arrow.y)) / 0.2
                #expect(pointer > most.pointer * 0.998 && arrow > most.arrow * 0.998, "\(pointer), \(arrow) after \(most) at \(speed), \(w), \(place)")
                most = (max(most.pointer, pointer), max(most.arrow, arrow))
            }
        }
    }

    @Test func theArrowsShareOnlyGrowsFromNoneForASlowFingerToHalfAtTheNormalSpeed() {
        for speed in [0.0, 10, 20, 25, -5, .nan] { #expect(ScreenTrackpad.arrowShare(speed: speed) == 0) }
        for speed in [150.0, 151, 300, 1400, 5000] { #expect(ScreenTrackpad.arrowShare(speed: speed) == 0.5) }
        let shares = stride(from: 25.0, through: 150, by: 0.5).map { ScreenTrackpad.arrowShare(speed: $0) }
        #expect(zip(shares, shares.dropFirst()).allSatisfy { $0 < $1 && $1 - $0 < 0.01 })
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
                #expect(w.dx != 0 ? hand.pointer.x > a.maxX - 1e-6 : hand.pointer.y < a.minY + 1e-6, "\(hand.pointer) at \(speed)")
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
                hand.go(CGVector(dx: out.dx * 1.6 / gain, dy: out.dy * 1.6 / gain), speed: speed) { hand, _, _ in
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
                        hand.go(way, speed: 20) { hand, _, pointer in
                            // evenly from there on, too
                            let a = place.area, p = hand.pointer
                            if p.x > a.minX, p.y > a.minY, abs(pointer * Double(place.m) - place.slowGlassPace) > 0.01 { Issue.record("\(pointer) after \(frames), \(w), \(place)") }
                        }
                    }
                    #expect(hypot(hand.pointer.x - p.x, hand.pointer.y - p.y) < 0.02)
                }
            }
        }
    }

    /// Zoomed in, the picture goes under the arrow once it is near the edge of what shows (`ScreenZoom.follow`).
    @Test func zoomedInThePictureGoesOnUnderTheArrowEvenly() {
        for (canvas, share) in [CGSize(width: 420, height: 271), CGSize(width: 680, height: 440)].flatMap({ c in [0, 0.2, 0.5].map { (c, $0) } }) {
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
                        let f = zoom.frame(in: canvas), was = p, q = motion.pointer(from: place(p), by: w, arrow: share)!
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
                    #expect(steps.count > 100 && steps.max()! - steps.min()! < 1e-6 && steps[0] > 0.999 && steps[0] < 1.7, "\(steps.count): \(steps.min() ?? 0)…\(steps.max() ?? 0) for \(w)")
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

    // MARK: Two states

    /// What the drop is along each axis: a whole round one with the arrow in its middle, or lying flush along an edge; nil:
    /// neither.
    static func states(_ s: ScreenDropShape, _ place: Place) -> [Int]? {
        let a = place.area, f = s.frame
        func along(_ pull: Double, _ lo: CGFloat, _ hi: CGFloat, _ off: CGFloat) -> Int? {
            if pull < 0.01, abs(off) < 0.6, lo > -0.01, hi > -0.01 { return 0 }
            if pull > 0.99, min(abs(lo), abs(hi)) < 0.6 { return abs(lo) < abs(hi) ? -1 : 1 }
            return nil
        }
        guard let x = along(s.pull.x, f.minX - a.minX, a.maxX - f.maxX, s.center.x - s.tip.x),
              let y = along(s.pull.y, f.minY - a.minY, a.maxY - f.maxY, s.center.y - s.tip.y) else { return nil }
        if x == 0, y == 0, s.corners.min() < 0.99 { return nil }
        return [x, y]
    }

    @Test(arguments: screens + places) func whereverTheFingerStopsTheDropSoonIsRoundOrLiesAtTheEdge(_ place: Place) {
        for w in Self.ways {
            for (speed, reduce) in [(20.0, false), (150, true), (900, false)] {
                do {
                    // stopped at 12 places on the way out, and at the same on the way back
                    for back in [false, true] {
                        var hand = Hand(place, at: Self.middle(place))
                        hand.reduce = reduce
                        let gain = ScreenTrackpad.curve(speed: speed, magnification: place.m), out = Self.out(place, w)
                        if back { hand.go(CGVector(dx: out.dx * 1.6 / gain, dy: out.dy * 1.6 / gain), speed: speed) }
                        for i in 0..<12 {
                            let k = (back ? -1 : 1.4) / 12 / gain
                            hand.go(CGVector(dx: out.dx * k, dy: out.dy * k), speed: speed)
                            var rests = hand
                            rests.rest(0.5)
                            let states = Self.states(rests.shape, place)
                            #expect(states != nil, "\(rests.shape.frame), pull \(rests.shape.pull) at \(rests.pointer), \(w), \(i), back \(back), \(speed)")
                            // and nothing goes on after that
                            let was = rests.shape
                            rests.rest(0.5)
                            #expect(Self.states(rests.shape, place) == states && hypot(rests.shape.center.x - was.center.x, rests.shape.center.y - was.center.y) < 0.6)
                        }
                        // both were there on the way
                        let end = Self.states({ hand.rest(0.5); return hand.shape }(), place)
                        #expect(end == (back ? [0, 0] : [Int(w.dx), Int(w.dy)]), "\(String(describing: end))")
                    }
                }
            }
        }
    }

    /// Lying at an edge, the finger goes about in the drop: along the edge and off it and back, slowly and not so slowly.
    @Test(arguments: screens + places) func lyingAtAnEdgeItsOutlineThereStaysAsItIsWhateverTheFingerDoes(_ place: Place) {
        let a = place.area
        for w in Self.ways {
            for speed in [15.0, 60, 150] {
                var hand = Hand(place, at: Self.middle(place))
                let gain = ScreenTrackpad.curve(speed: speed, magnification: place.m), out = Self.out(place, w), r = place.radius
                hand.go(CGVector(dx: out.dx * 1.6 / gain, dy: out.dy * 1.6 / gain), speed: speed)
                hand.rest(1.5)
                let lies = hand.shape, corners = lies.corners, frame = lies.frame, flat = lies.flat
                // off the edges it lies at, as far as it stays there, and along them
                let off = CGVector(dx: -w.dx * r * 0.3 / place.m, dy: -w.dy * r * 0.3 / place.m), along = CGVector(dx: w.dx == 0 ? r * 0.3 / place.m : 0, dy: w.dy == 0 ? r * 0.3 / place.m : 0)
                for way in [off, along, CGVector(dx: -off.dx, dy: -off.dy), CGVector(dx: -along.dx, dy: -along.dy), off, CGVector(dx: -off.dx, dy: -off.dy)] {
                    hand.go(CGVector(dx: way.dx / gain, dy: way.dy / gain), speed: speed) { hand, _, _ in
                        let s = hand.shape, f = s.frame
                        #expect(simd_reduce_max(simd_abs(s.corners - corners)) < 1e-6 && abs(s.radius - lies.radius) < 1e-6 && s.tail < 1e-4 && abs(s.flat - flat) < 1e-6, "\(s.corners), \(corners), \(s.radius), \(s.tail), \(s.flat), was \(flat) at \(hand.pointer), \(speed)")
                        #expect(abs(f.width - frame.width) < 0.01 && abs(f.height - frame.height) < 0.01)
                        if w.dx != 0 { #expect(abs(f.minX - frame.minX) < 0.01, "\(f) at \(hand.pointer)") }
                        if w.dy != 0 { #expect(abs(f.minY - frame.minY) < 0.01, "\(f) at \(hand.pointer)") }
                        // the edge itself shows, still
                        let m = s.magnification
                        if w.dx < 0 { #expect(abs(s.focus.x - (s.tip.x - f.minX) / m - a.minX) < 0.01) }
                        if w.dy > 0 { #expect(abs(s.focus.y + (f.maxY - s.tip.y) / m - a.maxY) < 0.01) }
                    }
                }
            }
        }
    }

    // MARK: Small pushes

    @Test(arguments: screens) func manySmallPushesGoAsFarAsOneLongOne(_ place: Place) {
        let a = place.area
        for from in [CGPoint(x: a.midX, y: a.midY), CGPoint(x: 3, y: a.midY), CGPoint(x: a.midX, y: 3), CGPoint(x: 2, y: 2)] {
            for w in [CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1)] {
                var one = Hand(place, at: from), many = one
                one.go(CGVector(dx: w.dx * 30, dy: w.dy * 30), speed: 20)
                for _ in 0..<60 {
                    many.go(CGVector(dx: w.dx * 0.5, dy: w.dy * 0.5), speed: 20)
                    many.lift()
                    many.touch()
                }
                #expect(hypot(one.pointer.x - many.pointer.x, one.pointer.y - many.pointer.y) * CGFloat(place.factor) < 0.01, "\(one.pointer), \(many.pointer)")
                #expect(hypot(one.pointer.x - from.x, one.pointer.y - from.y) * CGFloat(place.factor) > 15)
            }
        }
    }
}
