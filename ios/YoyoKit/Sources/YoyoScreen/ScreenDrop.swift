import CoreGraphics
import Foundation
import YoyoClipboard
import YoyoCore
import simd

/// The liquid-glass lens over the pointer (`ScreenDropView`, drawn in Metal), after iOS 26's text loupe: a clear
/// glass disc whose middle magnifies the picture evenly (`ScreenLoupe.magnification`) out to `flatRadius`, then a
/// rounded bevel (`bevel`) that refracts like a glass edge: it pulls in the picture from around the drop and squeezes
/// it towards the rim (`profile`), splitting its colours into a thin rainbow (`dispersion`). A slight milky lift, a thin
/// light line round the rim (brightest top left and bottom right) and a faint shadow make the glass read as a thing
/// lying on the screen. It moves on springs (`ScreenDropMotion`): it swells from a point on a touch, fading in, drawn
/// up tall, then bouncing through a squash into round (`pop`), follows the pointer with a little give, stretches along
/// a fast move with a tail behind it, wobbles and sloshes forward when it stops, and squashes flat as it shrinks and
/// fades away, a moment after the fingers lift (`ScreenLoupeLinger`).
///
/// The arrow is the user's hand, so only the hand moves it. Where it is drawn, and with it what shows round it, follows
/// from the pointer's place and where the drop came up (`ScreenDropLean`), and from nothing that swings
/// (the pop, the stretch, the tail, the drop trailing behind, an edge drawing it). All of that moves and bends only the
/// glass, round the arrow; the glass gives way to it, never the other way (`ScreenDropMotion.keep`).
///
/// A touch that doesn't move the pointer doesn't move the arrow: the drop comes up with it exactly on the pointer, in
/// the drop's middle out in the open, off it near an edge, where the drop has to stay on the picture. Dragged towards an
/// edge, the arrow falls behind the pointer, inwards, more and more, until the drop has the room to show all of the edge
/// (`inset`). As long as the drop stays, so does the arrow, fingers or not; when it goes, the arrow goes back to the
/// pointer with it, without overshoot (`ScreenDropMotion.stay`).
///
/// So the pointer's way and the arrow's aren't the same length: at an edge the arrow goes `magnification` times as far,
/// over the picture under a glass that stands, further in less far. The finger moves the arrow, as fast wherever it is,
/// and the pointer goes to what the arrow is then on (`ScreenDropMotion.pointer(from:arrowBy:)`): finely at an edge, a
/// little further than the arrow in between. While the drop shows there is one place of the arrow for each of the
/// pointer's, so the same way back ends where it began. The drop always stays whole
/// on the picture: near an edge it first stops short of it (`hold`). Once it can show the edge (`snapDistance`), the edge
/// draws it in (`ScreenDropSnap`): on one spring, the same for every edge, it goes to lie along the edge and its side
/// there flattens, so that all that is there shows; it stays there, following the pointer along the edge, until the
/// pointer is some way further off again. A corner is its two edges, each drawing it on its own; there the drop's own
/// corner squares off, so what is in the picture's corner shows too. Next to an edge a corner also tightens as much as
/// holds the arrow (`corner`). All that it shows is on the picture: where its rim lies along the picture's edge it bends
/// nothing (`ScreenDropShape.reach`), so a menu bar reads straight.
@available(iOS 26.0, *)
enum ScreenDrop {
    /// Its radius is this much of the loupe's diameter.
    static let sizeScale: CGFloat = 1
    /// The rounded glass edge: this much of the radius, outside `flatRadius`.
    static let bevel = 0.16
    /// Within this fraction of the radius the picture is magnified evenly (no warping around the pointer); the bevel
    /// refracts the rest.
    static var flatRadius: Double { 1 - bevel }
    /// What shows on the very rim is the picture this far (in radii) beyond the drop's edge: the bevel squeezes the
    /// picture round the drop into itself, whatever the magnification (`refraction(magnification:)`).
    static let rimReach = 0.2
    /// How much further violet bends than red in the bevel (relative to the refraction): the rainbow along the rim.
    static let dispersion = 0.2
    /// The bevel's profile: a quarter circle cut just short of vertical (so the squeeze at the rim stays finite).
    private static let bevelCut = 0.97
    /// Drawn to an edge, it keeps this far (points) from it: room for the light on its rim. The same in a corner.
    static let margin = 2.0
    /// Not drawn to an edge, it stops this far (in radii) before it: the way it then has to go there.
    static let standoff = 0.12
    /// How softly it comes to that stop: over this much of its radius before.
    static let holdSoftness = 0.25
    /// Its corner by the pointer is this much tighter than the one whose outline would just touch the pointer.
    static let cornerTightness = 0.45
    /// Within this many radii of an edge the arrow starts to fall behind the pointer, inwards (on a small picture from its
    /// middle on). Further off it is on it.
    static let insetStart = 2.0
    /// How softly (radii) that starts.
    static let insetSoftness = 0.1
    /// The edge comes into view (the arrow goes over from its way across the picture to that over the picture under a glass
    /// that stands) with the pointer `inViewShare / (magnification - inViewBend)` radii from it: 0.39 magnified 2.45
    /// times, 0.61 at 1.6. The sooner, the more the arrow has to fall behind on the way there.
    static let inViewShare = 0.92
    static let inViewBend = 0.1
    /// This many radii before and after that its pace changes from the one to the other.
    static let inViewSoftness = 0.06
    /// On the way across the picture the arrow goes at least this much of the pointer's: the less, the further the pointer
    /// goes for the finger's way (`ScreenDropMotion.pointer(from:arrowBy:)`). On a small picture the edge then comes into
    /// view a little later.
    static let leastPace = 0.43
    /// The same from a drop that came up right by an edge, where the pointer is to go finely.
    static let nudgePace = 0.58
    /// An edge has nothing of the drop from this many radii off, wherever its spring is.
    static let gripEnd = 1.3
    /// It is let go this many radii further from the edge than it was drawn to it: a trembling hand doesn't make it flap.
    static let snapHysteresis = 0.2
    /// To an edge and off it again, and so into a corner: brisk, and as good as no overshoot from rest. A flick shows in
    /// the drop's own wobble (`deform`), not in the way it lands.
    static let snap = ScreenSpring.Parameters(response: 0.32, dampingRatio: 0.88)
    /// Reduce Motion: there and off again shortly, without bounce or stretch.
    static let reducedSnap = ScreenSpring.Parameters(response: 0.16, dampingRatio: 1)
    /// How much it stretches towards the edge halfway there (log), like water pulled over to it; on the way off too.
    static let snapStretch = 0.06
    /// The radius (in radii) of its two corners at the edge it lies along: flat between them.
    static let cornerAtEdge = 0.56
    /// In a corner of the picture its other two corners at the edges are this much rounder again: a drop, not a box.
    static let cornerRelief = 0.45
    /// The radius (in radii) of the drop's corner in the picture's corner, both edges in view.
    static let cornerInView = 0.08
    /// Following a fast move, the arrow goes ahead of the drop up to this far from its middle, then takes it along.
    static let pointerLead = 0.92
    /// The magnification round the arrow, as the drop appears: as fast as the drop swells, but it doesn't overshoot. Going,
    /// it goes back with the drop (`ScreenLoupe.disappear`).
    static let glide = ScreenSpring.Parameters(response: 0.24, dampingRatio: 1)
    /// Within this way (points) of where the drop came up the arrow goes with the pointer, along each axis: a hand that
    /// trembles brings nothing of the inset.
    static let tremble = 4.0
    /// Over this much of the way after that (points) the arrow's pace changes to the one it goes on at.
    static let leanStart = 6.0
    /// Away from the edge by which the drop came up the arrow goes this much faster than the pointer, until it is where it
    /// would have been coming from the open.
    static let leanBack = 1.25
    /// How softly (radii) it comes to that.
    static let leanSoftness = 0.1
    /// The most it stretches along a fast move (log: e^0.25 ≈ 1.28× longer, 0.78× narrower; the area stays).
    static let maxStretch = 0.25
    /// The longest its tail gets behind a fast move (the trailing side is this much longer than the leading one).
    static let maxTail = 0.28
    /// The speed (points per second) at which it is stretched the most.
    static let stretchSpeed = 2400.0
    /// How far it may deform at all (overshoots included): the drawing's box has room for this much.
    static let maxDeformation = 0.4
    /// It may swell this much past its size when it pops in.
    static let maxPresence = 1.2
    /// The stretch follows the speed on a bouncy spring: a sudden stop overshoots into a squash, then wobbles out.
    static let deform = ScreenSpring.Parameters(response: 0.30, dampingRatio: 0.38)
    /// The jelly wobble of popping in and out: a vertical log-stretch (negative: tall) on a bouncy spring, kicked tall
    /// as it appears (`popIn`, its speed) and flat as it goes (`popOut`).
    static let pop = ScreenSpring.Parameters(response: 0.6, dampingRatio: 0.32)
    static let popIn = -2.2
    static let popOut = 2.2
    /// Its opacity follows how far it has swelled, full from this much on (it fades in and out with the pop).
    static let opaquePresence = 0.55
    /// The tail sloshes forward on a stop and settles.
    static let tail = ScreenSpring.Parameters(response: 0.34, dampingRatio: 0.48)
    /// Reduce Motion: appearing and going are a short scale without bounce.
    static let reducedPresence = ScreenSpring.Parameters(response: 0.16, dampingRatio: 1)
    /// The drawing's box is this many radii across, around the drop's center (room for the stretch, the tail, the
    /// pop's overshoot and the shadow: `maxPresence · e^maxDeformation · (1 + maxDeformation) · 1.2` < 3).
    static let box: CGFloat = 6

    /// The larger of the two, rounded off where they are within `k` of each other.
    static func softMax(_ a: Double, _ b: Double, _ k: Double) -> Double {
        guard k > 1e-9 else { return max(a, b) }
        let d = max(k - abs(a - b), 0)
        return max(a, b) + d * d / (4 * k)
    }

    static func softMin(_ a: Double, _ b: Double, _ k: Double) -> Double { -softMax(-a, -b, k) }

    static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Along one axis: where the middle of a drop reaching `before` and `after` it is for an arrow at `f` between the
    /// picture's edges `lo` and `hi` (points), neither edge drawing it: on the arrow, but no closer to an edge than
    /// keeps it `standoff` points off.
    static func hold(_ f: Double, lo: Double, hi: Double, before: Double, after: Double, standoff: Double) -> Double {
        // a picture it only just fits on: as far off as there is room
        let gap = max(min(standoff, (hi - lo - before - after) / 2), 0)
        let a = lo + gap + before, b = hi - gap - after
        guard a < b else { return (lo + before + hi - after) / 2 }
        let k = min(holdSoftness * (before + after) / 2, (b - a) / 2)
        return min(max(softMin(softMax(f, a, k), b, k), a), b)
    }

    /// Along one axis, in radii: how far from an edge the arrow is drawn, dragged there from the middle, for a pointer `d`
    /// from it (no further than from the opposite one, `length` away), magnified `m` times, `margin`: the drop's from the
    /// edge it lies along. Out in the open `d` itself. At the edge `margin + m · d`: a drop lying there then shows the
    /// picture from its very edge, still, and the arrow goes over it. In between straight on, at one pace. Only ever
    /// rising with `d`, and smooth.
    static func inset(_ d: Double, length: Double, magnification m: Double, margin: Double) -> Double {
        let start = min(insetStart, length / 2), v = inView(magnification: m, length: length, margin: margin)
        guard start > v else { return margin + (1 - margin / max(start, 1e-9)) * d }
        let pace = (start - margin - m * v) / (start - v)
        // (nothing to soften where the two edges' ways meet in the middle)
        let own = softMax(d, start - pace * (start - d), min(insetSoftness, length / 2 - start) * max(1 - pace, 0))
        return softMin(margin + m * d, own, max(m - pace, 0) * min(inViewSoftness, v, start - v))
    }

    /// Along one axis, in radii: how far from an edge the pointer is as the edge comes into view.
    static func inView(magnification m: Double, length: Double, margin: Double) -> Double {
        let m = max(m, 1), least = (min(insetStart, length / 2) * (1 - leastPace) - margin) / (m - leastPace)
        return max(min(inViewShare / (m - inViewBend), least), 0)
    }

    /// Along one axis, in radii: the same as `inset`, for a drop that came up with the pointer `from` the edge and the
    /// arrow `at` from it (the pointer's place, or up to `inset` further in), nearer to this edge than to the other.
    static func inset(_ d: Double, from d0: Double, at b0: Double, radius r: Double, length: Double, magnification m: Double, margin: Double) -> Double {
        // that much of its way starts out one to one, then changes its pace over some more
        func start(_ still: Double, _ change: Double, _ pace: Double, _ way: Double) -> Double {
            let u = max(way - still, 0)
            return min(way, still) + pace * u + (1 - pace) * (u < change ? u - u * u / (2 * max(change, 1e-9)) : change / 2)
        }
        if d >= d0 {
            // away from the edge: back to where it is coming from the open, before the middle
            let open = d <= length / 2 ? inset(d, length: length, magnification: m, margin: margin) : length - inset(length - d, length: length, magnification: m, margin: margin)
            let behind = inset(d0, length: length, magnification: m, margin: margin) - b0
            let still = tremble / r, way = d - d0
            // (softly, but not so early that a trembling hand would have it)
            let k = min(leanSoftness, max(behind - still, 0) + 0.1 * max(way - still, 0))
            return softMin(open, b0 + start(still, leanStart / r, leanBack, way), k)
        }
        // towards it: on to where the edge is in view; what is left at the edge itself is less from close by
        let rest = max(min(margin, 0.1 * b0), b0 - m * d0)
        var still = min(tremble / r, d0 / 4), change = min(leanStart / r, d0 / 4)
        let room = rest + m * d0 - b0, takes = 2 * (m - 1) * (still + change / 2)
        if takes > room { still *= max(room, 0) / takes; change *= max(room, 0) / takes }
        let u = d0 - still - change / 2, b = b0 - still - change / 2, share = min(2 * d0 / length, 1)
        let least = nudgePace + (leastPace - nudgePace) * share * share
        let v = max(min(inView(magnification: m, length: length, margin: margin), (b - rest - least * u) / (m - least)), 0)
        guard u > v else { return rest + (b0 - rest) * d / d0 }
        let pace = (b - rest - m * v) / (u - v)
        return softMin(rest + m * d, b0 - start(still, change, pace, d0 - d), max(m - pace, 0) * min(inViewSoftness, v, u - v))
    }

    /// Along one axis: how far (in radii) from an edge the pointer is when the drop is drawn there: from here on, lying
    /// there, the drop shows the edge itself (but for a hair, `inViewSoftness`).
    static func snapDistance(magnification m: Double, length: Double, margin: Double) -> Double {
        let v = inView(magnification: m, length: length, margin: margin)
        return v - min(inViewSoftness, v) / 2
    }

    /// Where it is let go again.
    static func releaseDistance(magnification m: Double, length: Double, margin: Double) -> Double {
        min(snapDistance(magnification: m, length: length, margin: margin) + snapHysteresis, 0.48 * length)
    }

    /// The radius at rest of a drop of `radius` points on `area`: smaller on a picture it doesn't fit on.
    static func resting(radius: CGFloat, on area: CGRect) -> Double {
        max(min(Double(radius), Double(min(area.width, area.height)) / 2 - margin), 0.01)
    }

    /// Where the arrow is drawn, dragged there from the open, for the pointer at `p` of `area`, `radius`:
    /// `resting(radius:on:)`.
    static func arrow(for p: CGPoint, in area: CGRect, radius r: Double, magnification m: Double) -> CGPoint {
        CGPoint(x: arrow(p.x, from: area.minX, to: area.maxX, radius: r, magnification: m), y: arrow(p.y, from: area.minY, to: area.maxY, radius: r, magnification: m))
    }

    /// The same along one axis, the picture's edges at `lo` and `hi`.
    static func arrow(_ f: CGFloat, from lo: CGFloat, to hi: CGFloat, radius r: Double, magnification m: Double) -> CGFloat {
        let low = f - lo <= hi - f, d = max(Double(low ? f - lo : hi - f), 0)
        let i = CGFloat(inset(d / r, length: Double(hi - lo) / r, magnification: m, margin: margin / r) * r)
        return low ? lo + i : hi - i
    }

    /// How much of an edge's pull there is at `distance` from it (radii): all of it wherever the drop may rest there,
    /// none far off, so that a drop flung away isn't held back while its spring lets go.
    static func grip(at distance: Double, release: Double, length: Double) -> Double {
        let far = min(gripEnd, length / 2)
        return 1 - smoothstep(min(release, far - 0.01), far, distance)
    }

    /// The radius (1: the drop's own, round) of a corner of its outline, for a pointer `a` and `b` (in radii) from the
    /// outline's two sides that meet there. The corner whose arc passes through the pointer has the radius
    /// a + b + √(2ab); it is kept `cornerTightness` of that, so round until the pointer is near the outline.
    static func corner(_ a: Double, _ b: Double) -> Double {
        max(softMin(1, cornerTightness * through(a, b), 0.3), 0)
    }

    private static func through(_ a: Double, _ b: Double) -> Double {
        let a = max(a, 0), b = max(b, 0)
        return a + b + (2 * a * b).squareRoot()
    }

    /// The roundest a corner may be to have the arrow under the glass at all (1: any, up to `pointerLead` from the middle).
    static func roundest(_ a: Double, _ b: Double) -> Double { min(0.9 * through(a, b), 1) }

    /// Its radius over a picture of `picture` points.
    static func radius(picture: CGSize) -> CGFloat {
        ScreenLoupe.diameter(picture: picture) * sizeScale / 2
    }

    /// How far the bevel at `x` (0 = where it starts, at `flatRadius`; 1 = the rim) has pulled the picture outwards,
    /// as a fraction of `refraction`: 0 → 1, level where it starts (no crease against the flat middle), steepest at
    /// the rim (the glass's edge turns down there).
    static func profile(_ x: Double) -> Double {
        let x = min(max(x, 0), 1), k = bevelCut
        return (1 - (1 - k * k * x * x).squareRoot()) / (1 - (1 - k * k).squareRoot())
    }

    /// Where the bevel has pulled the picture `y` of the way (the inverse of `profile`).
    static func profilePosition(_ y: Double) -> Double {
        let k = bevelCut, root = 1 - min(max(y, 0), 1) * (1 - (1 - k * k).squareRoot())
        return (1 - root * root).squareRoot() / k
    }

    /// How far (in radii) the bevel pushes the picture out at the rim, past the evenly magnified picture, for a middle
    /// magnified `m` times: from `1/m` (where the flat middle would put it) out to `1 + rimReach`.
    static func refraction(magnification m: Double) -> Double {
        1 + rimReach - 1 / max(m, 1)
    }

    /// Where `rho` (0 = the middle, 1 = the edge) lies in the bevel: 0 up to `flat`, 1 at the edge.
    static func bevelPosition(_ rho: Double, flat: Double = flatRadius) -> Double {
        min(max((rho - flat) / (1 - flat), 0), 1)
    }

    /// The deformation it heads for while moving at `velocity` (points per second): a stretch along the move (the
    /// traceless log-stretch tensor's two components) and a tail pointing back (its amount along the unit direction).
    static func deformation(velocity v: CGVector) -> (xx: Double, xy: Double, tail: CGVector) {
        let speed = hypot(Double(v.dx), Double(v.dy))
        guard speed.isFinite, speed > 1 else { return (0, 0, .zero) }
        // quick to show a little on a slow move, full at `stretchSpeed`
        let u = pow(min(speed / stretchSpeed, 1), 0.75)
        let (cx, cy) = (Double(v.dx) / speed, Double(v.dy) / speed)
        let s = maxStretch * u
        // cos 2θ = cx² − cy², sin 2θ = 2 cx cy
        return (s * (cx * cx - cy * cy), s * 2 * cx * cy, CGVector(dx: -cx * maxTail * u, dy: -cy * maxTail * u))
    }

    /// The stretch (area-preserving) of the log-stretch tensor [[xx, xy], [xy, −xx]]: exp of it.
    static func stretch(xx: Double, xy: Double) -> simd_double2x2 {
        let s = hypot(xx, xy)
        guard s > 1e-9, s.isFinite else { return matrix_identity_double2x2 }
        let (c, k) = (cosh(s), sinh(s) / s)
        return simd_double2x2(rows: [SIMD2(c + k * xx, k * xy), SIMD2(k * xy, c - k * xx)])
    }

    /// Y′CbCr (as sampled, 0…1) → R′G′B′: `rgb = rows · (yuv − offset)`, the range expansion folded in. `matrix`:
    /// the luma weights (Kr, Kb) of BT.709 (the default), BT.601 or BT.2020.
    static func yuvToRGB(kr: Double, kb: Double, fullRange: Bool) -> (rows: [SIMD3<Float>], offset: SIMD3<Float>) {
        let kg = 1 - kr - kb
        let ys = fullRange ? 1.0 : 255.0 / 219
        let cs = fullRange ? 1.0 : 255.0 / 224
        let rows = [SIMD3(ys, 0, cs * 2 * (1 - kr)),
                    SIMD3(ys, -cs * 2 * kb * (1 - kb) / kg, -cs * 2 * kr * (1 - kr) / kg),
                    SIMD3(ys, cs * 2 * (1 - kb), 0)].map { SIMD3<Float>($0) }
        return (rows, SIMD3<Float>(Float(fullRange ? 0 : 16.0 / 255), 128 / 255, 128 / 255))
    }

    /// The luma weights for a buffer's `kCVImageBufferYCbCrMatrixKey` value (BT.709 when unknown).
    static func lumaWeights(matrix: String?) -> (kr: Double, kb: Double) {
        switch matrix {
        case "ITU_R_601_4", "SMPTE_240M_1995": (0.299, 0.114)
        case "ITU_R_2020": (0.2627, 0.0593)
        default: (0.2126, 0.0722)
        }
    }
}

/// The drop's shape and place right now (canvas points), as the shader draws it.
@available(iOS 26.0, *)
struct ScreenDropShape: Equatable, Sendable {
    /// Its middle.
    var center: CGPoint
    /// The pointer on the picture.
    var focus: CGPoint
    /// Where the arrow is drawn: the drop shows `focus` there, and magnifies the picture around it (`ScreenDrop.arrow`).
    var tip: CGPoint
    /// Its radius at rest, times how far it has swelled.
    var radius: CGFloat
    /// How much its middle magnifies now.
    var magnification: CGFloat
    /// How far the rim refracts now (`ScreenDrop.refraction(magnification:)`, grown in with the drop).
    var refraction: Double
    /// How far it has swelled (0…1): its light and shadow come in with it.
    var presence: Double
    /// How opaque it is (it fades in and out as it pops: `ScreenDrop.opaquePresence`).
    var opacity: Double
    /// Points → its unit space before the tail: the stretch's inverse over the radius (|e| = 1 on the edge).
    var inverse: simd_double2x2
    /// The tail's direction in the unit space (unit, or zero) and how much longer the trailing side is.
    var tailDirection: SIMD2<Double>
    var tail: Double
    /// Its corners' radii in the unit space (1: round): top left, top right, bottom left, bottom right.
    var corners = SIMD4<Double>(repeating: 1)
    /// Where the bevel starts (`ScreenDrop.flatRadius`; further out so that an arrow near the rim is on what it points at).
    var flat = ScreenDrop.flatRadius
    /// The picture as it shows (zoomed in: the part on screen): nothing from beyond it shows; nil: no edge.
    var area: CGRect?
    /// How far the nearest edge of each axis has drawn it (0: not at all, 1: it lies along it).
    var pull = SIMD2<Double>.zero

    /// `p` in the unit space, the tail taken out.
    func unit(at p: CGPoint) -> SIMD2<Double> {
        var e = inverse * SIMD2(Double(p.x - center.x), Double(p.y - center.y))
        let along = simd_dot(e, tailDirection)
        if along > 0 { e -= tailDirection * along * (tail / (1 + tail)) }
        return e
    }

    func corner(toward e: SIMD2<Double>) -> Double { corners[(e.x > 0 ? 1 : 0) + (e.y > 0 ? 2 : 0)] }

    /// 0 in the middle, 1 on the outline (same as the shader).
    func rho(at p: CGPoint) -> Double {
        guard radius > 0 else { return .infinity }
        let e = unit(at: p), r = corner(toward: e)
        let q = simd_abs(e) - (1 - r)
        return 1 - r + min(max(q.x, q.y), 0) + simd_length(simd_max(q, .zero))
    }

    /// The outline, as `n` points around the middle (relative to it).
    func outline(_ n: Int = 72) -> [SIMD2<Double>] {
        let forward = inverse.inverse
        return (0..<n).map { i in
            let angle = Double(i) * 2 * .pi / Double(n)
            let u = SIMD2(cos(angle), sin(angle)), r = corner(toward: u), v = simd_abs(u)
            var t = 1 / max(v.x, v.y)
            if t * min(v.x, v.y) > 1 - r {
                // in the corner: where the ray meets its arc
                let c = SIMD2(repeating: 1 - r), h = simd_dot(v, c)
                t = h + max(h * h - simd_dot(c, c) + r * r, 0).squareRoot()
            }
            var e = u * t
            let along = simd_dot(e, tailDirection)
            if along > 0 { e += tailDirection * along * tail }
            return forward * e
        }
    }

    /// How far the outline goes from the middle: left / up (`min`, negative) and right / down.
    var extents: (min: SIMD2<Double>, max: SIMD2<Double>) {
        outline().reduce((.zero, .zero)) { (simd_min($0.0, $1), simd_max($0.1, $1)) }
    }

    /// The outline's box (canvas points).
    var frame: CGRect {
        let e = extents
        return CGRect(x: Double(center.x) + e.min.x, y: Double(center.y) + e.min.y, width: e.max.x - e.min.x, height: e.max.y - e.min.y)
    }

    /// How far (points) the bevel pushes the picture out at the rim, along `ray` (from the middle to the rim): the
    /// refraction, but no further than the picture shows there (nothing at all along the picture's edge).
    func reach(_ ray: SIMD2<Double>) -> SIMD2<Double> {
        let out = ray * refraction
        guard let area else { return out }
        let rim = even(at: SIMD2(Double(center.x), Double(center.y)) + ray)
        var t = 1.0
        if out.x > 1e-9 { t = min(t, (Double(area.maxX) - rim.x) / out.x) }
        if out.x < -1e-9 { t = min(t, (Double(area.minX) - rim.x) / out.x) }
        if out.y > 1e-9 { t = min(t, (Double(area.maxY) - rim.y) / out.y) }
        if out.y < -1e-9 { t = min(t, (Double(area.minY) - rim.y) / out.y) }
        return out * max(t, 0)
    }

    /// The picture's point that the even magnification puts at `p`: `focus` at `tip`.
    private func even(at p: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2(Double(focus.x), Double(focus.y)) + (p - SIMD2(Double(tip.x), Double(tip.y))) / Double(magnification)
    }

    /// The picture's point that shows at `p`: inside the flat middle, pulled towards the pointer by the magnification;
    /// in the bevel, pushed out along the ray from the middle as well (same as the shader, before dispersion).
    func source(at p: CGPoint) -> CGPoint {
        let rho = rho(at: p)
        guard rho < 1 else { return p }
        var s = even(at: SIMD2(Double(p.x), Double(p.y)))
        let x = ScreenDrop.bevelPosition(rho, flat: flat)
        if x > 0, rho > 1e-9 {
            s += reach(SIMD2(Double(p.x - center.x), Double(p.y - center.y)) / rho) * ScreenDrop.profile(x)
        }
        return CGPoint(x: s.x, y: s.y)
    }

}

/// Which edges of the picture draw the drop, and how far each has it: an axis's two edges each have a spring from 0 (not
/// at all) to 1 (it lies along it), so what is drawn goes on from where it is and as fast as it goes, whenever it turns
/// back, and a corner is just both axes. The pointer itself decides (not the drop, which trails behind it), with a
/// further way out than in (`ScreenDrop.snapHysteresis`).
@available(iOS 26.0, *)
struct ScreenDropSnap: Equatable, Sendable {
    /// Left and right, top and bottom.
    private(set) var x = (lo: ScreenSpring(0), hi: ScreenSpring(0))
    private(set) var y = (lo: ScreenSpring(0), hi: ScreenSpring(0))

    static func == (a: Self, b: Self) -> Bool { a.x == b.x && a.y == b.y }

    /// The edges that draw it now: −1 left / top, 1 right / bottom, 0 none.
    var side: SIMD2<Int> { SIMD2(Self.side(x), Self.side(y)) }
    private static func side(_ s: (lo: ScreenSpring, hi: ScreenSpring)) -> Int { s.lo.target > 0 ? -1 : s.hi.target > 0 ? 1 : 0 }

    /// The pointer is at `point` of `room`; `jump`: it appears there, so what draws it has it already.
    mutating func aim(at point: CGPoint, in room: ScreenDropMotion.Room?, jump: Bool) {
        guard let room, room.radius > 0, room.area.width > 0, room.area.height > 0 else { self = Self(); return }
        let m = Double(room.magnification), a = room.area, r = ScreenDrop.resting(radius: room.radius, on: a)
        let from = SIMD2(Double(point.x - a.minX), Double(point.y - a.minY)) / r, size = SIMD2(Double(a.width), Double(a.height)) / r
        let near = simd_max(simd_min(from, size - from), .zero)
        let held = jump ? SIMD2(0, 0) : side
        func next(_ i: Int) -> Int {
            let edge = from[i] < size[i] / 2 ? -1 : 1
            let limit = held[i] == edge ? ScreenDrop.releaseDistance(magnification: m, length: size[i], margin: ScreenDrop.margin / r)
                : ScreenDrop.snapDistance(magnification: m, length: size[i], margin: ScreenDrop.margin / r)
            return near[i] <= limit ? edge : 0
        }
        func head(_ s: inout (lo: ScreenSpring, hi: ScreenSpring), _ side: Int) {
            s.lo.target = side < 0 ? 1 : 0
            s.hi.target = side > 0 ? 1 : 0
            if jump { s = (ScreenSpring(s.lo.target), ScreenSpring(s.hi.target)) }
        }
        head(&x, next(0))
        head(&y, next(1))
    }

    mutating func step(_ dt: Double, _ p: ScreenSpring.Parameters) {
        x.lo.step(dt, p); x.hi.step(dt, p); y.lo.step(dt, p); y.hi.step(dt, p)
    }

    var settled: Bool { x.lo.settled() && x.hi.settled() && y.lo.settled() && y.hi.settled() }
}

/// Where the arrow is drawn for the pointer's place, along each axis on its own, as long as the drop shows. It goes by where
/// the drop came up alone: by nothing the pointer did since, and no time in it. The arrow starts out where it was drawn
/// (on the pointer, or, the drop still going from the touch before, as far off it as was left), and away from there joins
/// the way it has from the open (`ScreenDrop.arrow`), or falls behind towards the edge it came up by, so that this comes
/// into view (`ScreenDrop.inset`). It only ever goes the pointer's way, so there is a place of the pointer for each of
/// the arrow's, too.
@available(iOS 26.0, *)
struct ScreenDropLean: Equatable, Sendable {
    private struct Start: Equatable, Sendable { var pointer: Double, arrow: Double }
    /// Where the drop came up; nil: with the arrow where it is from the open.
    private var x: Start?
    private var y: Start?

    /// The drop comes up with the pointer at `p` and the arrow drawn at `arrow`.
    mutating func begin(at p: CGPoint, arrow: CGPoint, in room: ScreenDropMotion.Room?) {
        (x, y) = (nil, nil)
        guard let room, room.holds else { return }
        func start(_ p: CGFloat, _ arrow: CGFloat, _ own: CGFloat) -> Start? { abs(own - arrow) < 0.01 ? nil : Start(pointer: Double(p), arrow: Double(arrow)) }
        let own = self.arrow(for: p, in: room)
        (x, y) = (start(p.x, arrow.x, own.x), start(p.y, arrow.y, own.y))
    }

    /// Where the arrow is drawn for the pointer at `p`.
    func arrow(for p: CGPoint, in room: ScreenDropMotion.Room) -> CGPoint {
        let a = room.area, r = ScreenDrop.resting(radius: room.radius, on: a), m = Double(room.magnification)
        return CGPoint(x: Self.arrow(Double(p.x), x, Double(a.minX), Double(a.maxX), r, m), y: Self.arrow(Double(p.y), y, Double(a.minY), Double(a.maxY), r, m))
    }

    /// Where the pointer goes from `p` for the arrow to go `way` (as near as it gets there). Zoomed in, the picture goes
    /// under an arrow that stands once the pointer is as near the edge of what shows as `ScreenZoom.follow` lets it come:
    /// as far as the pointer goes for the finger's way from there across to the other side, on the whole. The pointer is
    /// then that much further on than what shows now.
    func pointer(from p: CGPoint, arrowBy way: CGVector, in room: ScreenDropMotion.Room) -> CGPoint {
        let area = room.area, all = room.picture ?? area, r = ScreenDrop.resting(radius: room.radius, on: area), m = Double(room.magnification)
        func along(_ p: Double, _ way: Double, _ start: Start?, _ lo: Double, _ hi: Double, _ hidden: (before: Double, after: Double)) -> Double {
            guard way != 0 else { return p }
            func arrow(_ f: Double) -> Double { Self.arrow(f, start, lo, hi, r, m) }
            func pointer(_ q: Double) -> Double {
                if q <= arrow(lo) { return lo }
                if q >= arrow(hi) { return hi }
                var (a, b) = (lo, hi)
                for _ in 0..<44 { let f = (a + b) / 2; if arrow(f) < q { a = f } else { b = f } }
                return (a + b) / 2
            }
            let to = arrow(p) + way, side = way > 0 ? 1.0 : -1, left = way > 0 ? hidden.after : hidden.before
            let first = lo + Double(ScreenZoom.followMargin) * (hi - lo), last = hi - (first - lo)
            let line = way > 0 ? max(last, min(p, hi)) : min(first, max(p, lo)), over = (to - arrow(line)) * side
            guard left > 0.01, over > 0 else { return pointer(to) }
            let pace = (last - first) / max(arrow(last) - arrow(first), 1), goes = min(over * pace, left)
            return pointer(arrow(line) + (over - goes / pace) * side) + goes * side
        }
        return CGPoint(x: along(Double(p.x), Double(way.dx), x, Double(area.minX), Double(area.maxX), (Double(area.minX - all.minX), Double(all.maxX - area.maxX))),
                       y: along(Double(p.y), Double(way.dy), y, Double(area.minY), Double(area.maxY), (Double(area.minY - all.minY), Double(all.maxY - area.maxY))))
    }

    private static func arrow(_ f: Double, _ start: Start?, _ lo: Double, _ hi: Double, _ r: Double, _ m: Double) -> Double {
        let f = min(max(f, lo), hi)
        guard let start else { return Double(ScreenDrop.arrow(CGFloat(f), from: CGFloat(lo), to: CGFloat(hi), radius: r, magnification: m)) }
        let from = min(max(start.pointer, lo), hi), at = min(max(start.arrow, lo), hi), low = from - lo <= hi - from
        let i = r * ScreenDrop.inset((low ? f - lo : hi - f) / r, from: (low ? from - lo : hi - from) / r, at: (low ? at - lo : hi - at) / r,
                                     radius: r, length: (hi - lo) / r, magnification: m, margin: ScreenDrop.margin / r)
        return low ? lo + i : hi - i
    }
}

/// The springs behind the drop: its place (`ScreenLoupe.follow`), how far it has swelled (`appear` / `disappear`) and
/// magnifies (`glide`),
/// its stretch (`ScreenDrop.deform`, from the place's velocity), its tail (`ScreenDrop.tail`) and how far the picture's
/// edges have drawn it (`ScreenDropSnap`).
@available(iOS 26.0, *)
struct ScreenDropMotion: Equatable, Sendable {
    var x = ScreenSpring(0)
    var y = ScreenSpring(0)
    /// 0 = gone, 1 = full size.
    var presence = ScreenSpring(0)
    /// How far the magnification round the arrow has come: as `presence`, but never past it and back.
    var glide = ScreenSpring(0)
    /// How much of its way off the pointer (`lean`) the arrow still has: all of it as long as the drop shows,
    /// then it goes back to the pointer, with the drop, without overshoot.
    private(set) var stay = ScreenSpring(0)
    private var lean = ScreenDropLean()
    var xx = ScreenSpring(0)
    var xy = ScreenSpring(0)
    var tailX = ScreenSpring(0)
    var tailY = ScreenSpring(0)
    /// The pop's wobble (`ScreenDrop.pop`): added to `xx`.
    var pop = ScreenSpring(0)
    /// Shown, or on its way in (false: shrinking away or gone).
    private(set) var visible = false
    /// The edges that draw it.
    private(set) var snap = ScreenDropSnap()
    /// Reduce Motion: no stretch on the way to an edge either.
    private var calm = false
    /// The drop's radius and magnification and the picture as it shows, which it stays on (set before `aim`; nil: no edges).
    struct Room: Equatable, Sendable {
        var radius: CGFloat, magnification: CGFloat, area: CGRect
        /// Zoomed in: all of the picture, what doesn't show too (nil: `area` is).
        var picture: CGRect?
        /// There is something in it to keep to.
        var holds: Bool { radius > 0 && !area.isNull && area.width > 0 && area.height > 0 }
    }
    var room: Room?

    /// Along each axis: how much the nearest edge has of the drop now, the pointer at `f` (the drop's, not the finger's).
    private func pull(_ f: CGPoint, radius: Double, magnification m: Double, area: CGRect) -> (side: SIMD2<Double>, amount: SIMD2<Double>) {
        let from = SIMD2(Double(f.x - area.minX), Double(f.y - area.minY)) / radius, size = SIMD2(Double(area.width), Double(area.height)) / radius
        let near = simd_max(simd_min(from, size - from), .zero)
        var side = SIMD2(-1.0, -1.0), amount = SIMD2(0.0, 0.0)
        for i in 0..<2 {
            if size[i] - from[i] < from[i] { side[i] = 1 }
            let springs = i == 0 ? snap.x : snap.y, s = side[i] < 0 ? springs.lo.value : springs.hi.value
            guard s != 0 else { continue }
            let release = ScreenDrop.releaseDistance(magnification: m, length: size[i], margin: ScreenDrop.margin / radius)
            amount[i] = max(s, 0) * ScreenDrop.grip(at: near[i], release: release, length: size[i])
        }
        return (side, amount)
    }

    /// Where the arrow is drawn for the pointer at `p` of `room`.
    private func arrow(for p: CGPoint, in room: Room) -> CGPoint {
        let share = CGFloat(min(max(stay.value, 0), 1))
        guard share > 0, room.holds else { return p }
        let own = lean.arrow(for: p, in: room)
        return CGPoint(x: p.x + (own.x - p.x) * share, y: p.y + (own.y - p.y) * share)
    }

    /// Where the pointer goes from `p` for the arrow to go `way` over the picture (as far as the picture goes); nil: no
    /// drop shows, the arrow is on the pointer.
    func pointer(from p: CGPoint, arrowBy way: CGVector) -> CGPoint? {
        guard visible, let room, room.holds else { return nil }
        return lean.pointer(from: p, arrowBy: way, in: room)
    }

    /// The drop's own velocity: the pointer's, less what an edge holds back.
    private var velocity: CGVector {
        guard let room, room.holds else { return CGVector(dx: x.velocity, dy: y.velocity) }
        let a = room.area, r = ScreenDrop.resting(radius: room.radius, on: a), m = Double(room.magnification)
        func at(_ dx: Double, _ dy: Double) -> CGPoint {
            let q = arrow(for: CGPoint(x: x.value + dx, y: y.value + dy), in: room)
            func held(_ f: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> Double {
                ScreenDrop.hold(Double(f), lo: Double(lo), hi: Double(hi), before: r, after: r, standoff: ScreenDrop.standoff * r)
            }
            return CGPoint(x: held(q.x, a.minX, a.maxX), y: held(q.y, a.minY, a.maxY))
        }
        let (before, after) = (at(-0.5, -0.5), at(0.5, 0.5))
        let share = SIMD2(min(max(Double(after.x - before.x), 0), 1), min(max(Double(after.y - before.y), 0), 1))
        let free = SIMD2(1.0, 1.0) - simd_clamp(pull(CGPoint(x: x.value, y: y.value), radius: r, magnification: m, area: a).amount, .zero, .one)
        return CGVector(dx: x.velocity * share.x * free.x, dy: y.velocity * share.y * free.y)
    }

    /// Head for `point`; appearing from nothing (or `jump`): start there.
    mutating func aim(at point: CGPoint, jump: Bool = false) {
        let appearing = !visible && presence.value < 0.05
        if jump || appearing {
            x = ScreenSpring(Double(point.x))
            y = ScreenSpring(Double(point.y))
        } else {
            x.target = Double(point.x)
            y.target = Double(point.y)
        }
        snap.aim(at: point, in: room, jump: appearing)
    }

    mutating func setVisible(_ on: Bool, animated: Bool = true, reduceMotion: Bool = false) {
        if on, !visible {
            begin()
        }
        visible = on
        stay.target = on ? 1 : 0
        presence.target = on ? 1 : 0
        glide.target = on ? 1 : 0
        if !animated { presence = ScreenSpring(on ? 1 : 0); glide = presence; stay = presence }
        if !on, !animated {
            xx = ScreenSpring(0); xy = ScreenSpring(0); tailX = ScreenSpring(0); tailY = ScreenSpring(0); pop = ScreenSpring(0)
        }
        // the jelly kick: tall when it pops up from nothing, flat as it goes
        guard animated, !reduceMotion else { return }
        if on, presence.value < 0.3 { pop.velocity = ScreenDrop.popIn } else if !on { pop.velocity += ScreenDrop.popOut }
    }

    /// The drop comes up: the arrow goes on from where it is drawn.
    private mutating func begin() {
        let p = CGPoint(x: x.target, y: y.target)
        lean.begin(at: p, arrow: room.map { arrow(for: p, in: $0) } ?? p, in: room)
        stay = ScreenSpring(1)
    }

    /// Called to show, but there is nothing to draw it with yet: it comes up from wherever the pointer is by then.
    mutating func wait() {
        guard visible, presence.value <= 0 else { return }
        stay = ScreenSpring(0)
        begin()
    }

    mutating func step(_ dt: Double, reduceMotion: Bool) {
        calm = reduceMotion
        x.step(dt, ScreenLoupe.follow)
        y.step(dt, ScreenLoupe.follow)
        presence.step(dt, reduceMotion ? ScreenDrop.reducedPresence : visible ? ScreenLoupe.appear : ScreenLoupe.disappear)
        glide.step(dt, reduceMotion ? ScreenDrop.reducedPresence : visible ? ScreenDrop.glide : ScreenLoupe.disappear)
        stay.step(dt, reduceMotion ? ScreenDrop.reducedPresence : ScreenLoupe.disappear)
        let d = reduceMotion ? (xx: 0.0, xy: 0.0, tail: CGVector.zero)
            : ScreenDrop.deformation(velocity: velocity)
        xx.target = d.xx
        xy.target = d.xy
        tailX.target = Double(d.tail.dx)
        tailY.target = Double(d.tail.dy)
        for i in [\ScreenDropMotion.xx, \.xy] { self[keyPath: i].step(dt, ScreenDrop.deform) }
        for i in [\ScreenDropMotion.tailX, \.tailY] { self[keyPath: i].step(dt, ScreenDrop.tail) }
        pop.step(dt, ScreenDrop.pop)
        snap.step(dt, reduceMotion ? ScreenDrop.reducedSnap : ScreenDrop.snap)
        if reduceMotion {
            xx = ScreenSpring(0); xy = ScreenSpring(0); tailX = ScreenSpring(0); tailY = ScreenSpring(0); pop = ScreenSpring(0)
        }
    }

    /// Nothing moves any more.
    var settled: Bool {
        x.settled(epsilon: 0.05) && y.settled(epsilon: 0.05) && presence.settled() && glide.settled() && stay.settled()
            && xx.settled(epsilon: 0.0005) && xy.settled(epsilon: 0.0005)
            && tailX.settled(epsilon: 0.0005) && tailY.settled(epsilon: 0.0005) && pop.settled(epsilon: 0.0005) && snap.settled
    }

    /// The shape for a drop of `radius` whose middle magnifies `magnification` once full, whole inside `area` (the
    /// picture as it shows; nil: anywhere).
    func shape(radius: CGFloat, magnification m: CGFloat, inside area: CGRect? = nil) -> ScreenDropShape {
        let area = area.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
        let p = min(max(presence.value, 0), ScreenDrop.maxPresence), size = min(p, 1), g = min(max(glide.value, 0), 1)
        let rest = area.map { ScreenDrop.resting(radius: radius, on: $0) } ?? Double(radius)
        func on(_ q: CGPoint) -> CGPoint { area.map { CGPoint(x: min(max(q.x, $0.minX), $0.maxX), y: min(max(q.y, $0.minY), $0.maxY)) } ?? q }
        func arrow(_ q: CGPoint) -> CGPoint { area.map { self.arrow(for: q, in: Room(radius: radius, magnification: m, area: $0)) } ?? q }

        // the glass, for the pointer as the drop follows it: laid out at its full size (past it, as it pops), round the
        // arrow's place there, then as big as it is by now, round that same place
        let aims = on(CGPoint(x: x.target, y: y.target)), follows = on(CGPoint(x: x.value, y: y.value)), held = arrow(follows)
        var s = laidOut(radius: radius * CGFloat(max(p, 1)), rest: rest, magnification: m, pointer: follows, arrow: held, inside: area)
        let limit = max(ScreenDrop.pointerLead, min(s.rho(at: held), 1))
        s.center = CGPoint(x: held.x + (s.center.x - held.x) * CGFloat(size), y: held.y + (s.center.y - held.y) * CGFloat(size))
        s.radius *= CGFloat(size)
        s.inverse = size > 0 ? s.inverse * (1 / size) : matrix_identity_double2x2
        s.magnification = 1 + (m - 1) * CGFloat(g)
        s.refraction = ScreenDrop.refraction(magnification: Double(s.magnification)) * size
        s.presence = size
        s.opacity = min(size / ScreenDrop.opaquePresence, 1)

        // the arrow itself, and what shows: the pointer's place alone, no spring of the glass in it
        s.focus = aims
        s.tip = arrow(aims)
        if s.radius > 0 { keep(&s, limit: limit) }
        return s
    }

    /// Moves the glass, not the arrow, as far as it takes to have the arrow under it (up to `limit` from its middle), all
    /// of it on the picture: `ScreenDrop.margin` from its edges, or as near as the arrow is itself, and no nearer than
    /// what shows there is still on the picture.
    private func keep(_ s: inout ScreenDropShape, limit: Double) {
        let tip = s.tip, focus = s.focus, more = Double(s.magnification) - 1
        func gap(_ tip: CGFloat, _ focus: CGFloat, from edge: CGFloat) -> Double {
            let arrow = abs(Double(tip - edge)), pointer = abs(Double(focus - edge))
            return max(min(ScreenDrop.margin, arrow), arrow - pointer - more * pointer)
        }
        if s.rho(at: tip) > limit + 1e-9 {
            let trail = CGVector(dx: tip.x - s.center.x, dy: tip.y - s.center.y)
            func at(_ t: Double) -> CGPoint { CGPoint(x: tip.x - trail.dx * CGFloat(t), y: tip.y - trail.dy * CGFloat(t)) }
            var (a, b) = (0.0, 1.0)
            for _ in 0..<24 { let t = (a + b) / 2; s.center = at(t); if s.rho(at: tip) > limit { b = t } else { a = t } }
            s.center = at(a)
        }
        if let area = s.area {
            func inside() {
                let e = s.extents
                func along(_ c: CGFloat, _ tip: CGFloat, _ focus: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ before: Double, _ after: Double) -> CGFloat {
                    let (a, b) = (Double(lo) + gap(tip, focus, from: lo) - before, Double(hi) - gap(tip, focus, from: hi) - after)
                    return CGFloat(a < b ? min(max(Double(c), a), b) : (a + b) / 2)
                }
                s.center = CGPoint(x: along(s.center.x, tip.x, focus.x, area.minX, area.maxX, e.min.x, e.max.x), y: along(s.center.y, tip.y, focus.y, area.minY, area.maxY, e.min.y, e.max.y))
            }
            // an edge in the way: its corner there makes room, and it stands as straight as that takes (`slant`: how much
            // of its slant and its tail it keeps; without any, its box is the picture's way round and holds the arrow)
            let made = s
            func fits(slant: Double) -> Bool {
                s = made
                if slant < 1 {
                    s.inverse[0][1] *= slant
                    s.inverse[1][0] *= slant
                    s.tail *= slant
                }
                inside()
                let e = s.unit(at: tip), round = ScreenDrop.roundest(1 - abs(e.x), 1 - abs(e.y)), k = (e.x > 0 ? 1 : 0) + (e.y > 0 ? 2 : 0)
                if round < s.corners[k] {
                    s.corners[k] = round
                    inside()
                }
                return s.rho(at: tip) <= 1 + 1e-6
            }
            if !fits(slant: 1) {
                var (a, b) = (0.0, 1.0)
                for _ in 0..<12 { let t = (a + b) / 2; if fits(slant: t) { a = t } else { b = t } }
                _ = fits(slant: a)
            }
        }
        // near the rim: the bevel starts beyond the arrow, or bends so little there that it doesn't show
        let rho = s.rho(at: tip)
        guard rho > s.flat, rho < 1 else { return }
        let bent = simd_length(s.reach(SIMD2(Double(tip.x - s.center.x), Double(tip.y - s.center.y)) / rho)) * Double(s.magnification)
        guard bent > 0.1 else { return }
        let x = ScreenDrop.profilePosition(0.1 / bent)
        s.flat = min(max(s.flat, (rho - x) / (1 - x)), 0.995)
    }

    /// The glass of `radius` (`rest`: at rest), all of it, for a pointer at `focus` whose arrow is drawn at `tip`.
    private func laidOut(radius: CGFloat, rest: Double, magnification mag: CGFloat, pointer focus: CGPoint, arrow tip: CGPoint, inside area: CGRect?) -> ScreenDropShape {
        // the deformation is kept within what the drawing's box has room for
        func clamped(_ a: Double, _ b: Double) -> (Double, Double) {
            let n = hypot(a, b), limit = ScreenDrop.maxDeformation
            return n > limit && n.isFinite ? (a * limit / n, b * limit / n) : (n.isFinite ? (a, b) : (0, 0))
        }
        var side = SIMD2(-1.0, -1.0), pull = SIMD2(0.0, 0.0)
        if let area, radius > 0 { (side, pull) = self.pull(focus, radius: rest, magnification: Double(mag), area: area) }
        let lies = simd_clamp(pull, .zero, .one), over = calm ? .zero : lies * (1 - lies) * 4 * ScreenDrop.snapStretch
        let (sxx, sxy) = clamped(xx.value + pop.value + over.x - over.y, xy.value)
        let (tx, ty) = clamped(tailX.value, tailY.value)

        // its middle on the arrow; `shear`, `tail`: how much of the slant and of the tail's two parts it keeps
        func made(_ r: CGFloat, shear: Double, tail keep: SIMD2<Double>) -> ScreenDropShape {
            let inverse = r > 0 ? ScreenDrop.stretch(xx: -sxx, xy: -sxy * shear) * (1 / Double(r)) : matrix_identity_double2x2
            let t = SIMD2(tx, ty) * keep, tail = simd_length(t)
            var direction = SIMD2<Double>.zero
            if tail > 1e-6 {
                let u = inverse * (t / tail)
                direction = simd_length(u) > 0 ? simd_normalize(u) : .zero
            }
            return ScreenDropShape(center: tip, focus: focus, tip: tip, radius: r, magnification: mag,
                                   refraction: ScreenDrop.refraction(magnification: Double(mag)),
                                   presence: 1, opacity: 1, inverse: inverse,
                                   tailDirection: direction, tail: tail, area: area)
        }
        var shape = made(radius, shear: 1, tail: .one)
        guard let area, shape.radius > 0 else { return shape }

        // stopping short of the edges, and from there on its way to those that draw it
        let lo = SIMD2(Double(area.minX), Double(area.minY)), hi = SIMD2(Double(area.maxX), Double(area.maxY))
        func hold(_ s: ScreenDropShape) -> CGPoint {
            let e = s.extents
            func along(_ f: Double, _ i: Int) -> Double {
                let before = -e.min[i], after = e.max[i], least = lo[i] + ScreenDrop.margin + before, most = hi[i] - ScreenDrop.margin - after
                let off = ScreenDrop.hold(f, lo: lo[i], hi: hi[i], before: before, after: after, standoff: ScreenDrop.standoff * Double(s.radius))
                guard pull[i] > 0, least < most else { return off }
                return min(max(off + ((side[i] < 0 ? least : most) - off) * pull[i], least), most)
            }
            return CGPoint(x: along(Double(tip.x), 0), y: along(Double(tip.y), 1))
        }
        // held at an edge it lies along it: no slant, no tail into it (its corners can be tight there)
        let at = hold(shape), r = Double(shape.radius)
        let free = SIMD2(1 - ScreenDrop.smoothstep(0.1, 0.7, abs(Double(at.x - tip.x)) / r),
                         1 - ScreenDrop.smoothstep(0.1, 0.7, abs(Double(at.y - tip.y)) / r)) * (1 - lies)
        if free != .one { shape = made(shape.radius, shear: free.x * free.y, tail: free) }
        // a picture it doesn't fit on: smaller
        let e = shape.extents
        let fit = min((Double(area.width) - 2 * ScreenDrop.margin) / (e.max.x - e.min.x),
                      (Double(area.height) - 2 * ScreenDrop.margin) / (e.max.y - e.min.y))
        if fit < 1 { shape = made(shape.radius * CGFloat(max(fit, 0.01)), shear: free.x * free.y, tail: free) }
        shape.center = hold(shape)
        // the corners follow the arrow's place in it, its place their extent: settled after a round or two
        for _ in 0..<2 {
            let seen = inView(shape, side: side), f = shape.unit(at: tip)
            func corner(_ x: Double, _ y: Double) -> Double {
                // its two sides that lie along the picture's edges: flat there, square where both do
                let sx = x == side.x ? lies.x : 0, sy = y == side.y ? lies.y : 0
                let edge = ScreenDrop.cornerAtEdge, relief = ScreenDrop.cornerRelief
                let lying = 1 - (1 - edge) * (sx * (1 - relief * (lies.y - sy)) + sy * (1 - relief * (lies.x - sx)))
                    + (ScreenDrop.cornerInView + 1 - 2 * edge) * sx * sy
                // tight enough for the arrow, as an edge comes into view
                let hx = x == side.x ? seen.x : 0, hy = y == side.y ? seen.y : 0
                return min(lying, 1 + (ScreenDrop.corner(1 - x * f.x, 1 - y * f.y) - 1) * max(hx, hy))
            }
            shape.corners = SIMD4(corner(-1, -1), corner(1, -1), corner(-1, 1), corner(1, 1))
            shape.center = hold(shape)
        }
        shape.pull = lies
        return shape
    }

    /// How far the edges at `side` of the picture (the nearest ones; −1: left / top) have come into view in `s` (0…1).
    private func inView(_ s: ScreenDropShape, side: SIMD2<Double>) -> SIMD2<Double> {
        guard let area = s.area else { return .zero }
        let e = s.extents, m = Double(s.magnification)
        func along(_ c: CGFloat, _ focus: CGFloat, _ tip: CGFloat, _ lo: CGFloat, _ hi: CGFloat, _ near: SIMD2<Double>, _ side: Double) -> Double {
            // what shows at the drop's side there, how far it is from the edge
            let rim = Double(focus) + (Double(c - tip) + (side < 0 ? near.x : near.y)) / m
            let off = max(side < 0 ? rim - Double(lo) : Double(hi) - rim, 0)
            return 1 - ScreenDrop.smoothstep(0, 0.9, off * m / max(side < 0 ? -near.x : near.y, 1e-6))
        }
        return SIMD2(along(s.center.x, s.focus.x, s.tip.x, area.minX, area.maxX, SIMD2(e.min.x, e.max.x), side.x),
                     along(s.center.y, s.focus.y, s.tip.y, area.minY, area.maxY, SIMD2(e.min.y, e.max.y), side.y))
    }
}

#if DEBUG
/// `-YoyoLoupePath YES`: a fixed course for the pointer (normalized) so the drop's motion can be filmed in the
/// simulator without touches: a slow drift, flings that stop dead, a circle, a lift and a new touch, a small jerk.
@available(iOS 26.0, *)
enum ScreenDropCourse {
    static let duration = 10.0
    static let edgesDuration = 9.5

    /// `-YoyoLoupePath edges`: from the middle into the top-left corner, along the top, down the right side, back from
    /// the bottom-right corner to the middle, resting a moment in each corner; then a lift.
    static func edges(_ t: Double) -> (point: CGPoint, down: Bool) {
        let stops = [(0.5, 0.5), (0, 0), (1, 0), (1, 1), (0.5, 0.5)].map { CGPoint(x: $0.0, y: $0.1) }
        let move = 1.6, rest = 0.5
        let u = max(t - rest, 0) / (move + rest)
        let i = min(Int(u), stops.count - 2)
        let s = min(max((u - Double(i)) * (move + rest) / move, 0), 1), e = s * s * (3 - 2 * s)
        let (a, b) = (stops[i], stops[i + 1])
        return (CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e), t < 9)
    }

    /// `-YoyoLoupePath slow`: from the middle, slowly to each edge and into each corner and back, then a few touches and
    /// lifts near the top-left corner (where the pointer is drawn away from its place).
    static let slowDuration = Double(slowStops.count) * (slowMove + slowRest) * 2 + 6
    private static let slowMove = 2.4, slowRest = 0.4
    private static let slowStops = [(0, 0.5), (0.5, 0), (1, 0.5), (0.5, 1), (0, 0), (1, 0), (1, 1), (0, 1)].map { CGPoint(x: $0.0, y: $0.1) }

    static func slow(_ t: Double) -> (point: CGPoint, down: Bool) {
        let middle = CGPoint(x: 0.5, y: 0.5), leg = slowMove + slowRest
        let i = Int(max(t, 0) / leg)
        guard i / 2 < slowStops.count else {
            let left = t - Double(slowStops.count) * leg * 2
            return (CGPoint(x: 0.128, y: 0.254), left < 5.5 && Int(left / 0.75) % 2 == 1)
        }
        let s = min((max(t, 0) - Double(i) * leg) / slowMove, 1), e = i % 2 == 0 ? s : 1 - s
        let to = slowStops[i / 2]
        return (CGPoint(x: middle.x + (to.x - middle.x) * e, y: middle.y + (to.y - middle.y) * e), true)
    }

    /// The ways to and off an edge, each a list of (seconds to get there, seconds to rest there, x, y), from the middle.
    typealias Leg = (move: Double, rest: Double, x: Double, y: Double)
    /// `-YoyoLoupePath fling`: a flick at each edge and into each corner, and back.
    static let fling: [Leg] = [(0, 0.5), (0.5, 0), (1, 0.5), (0.5, 1), (0, 0), (1, 0), (1, 1), (0, 1)]
        .flatMap { [(0.14, 0.7, $0.0, $0.1), (0.25, 0.5, 0.5, 0.5)] }
    /// `-YoyoLoupePath slide`: onto an edge, along it into a corner and on along the next edge, all the way round, off
    /// again; then into two corners and back out of them along the same edge.
    static let slide: [Leg] = [
        (0.8, 0.3, 0.5, 0.08), (1.3, 0.4, 0.05, 0.08), (1.1, 0.4, 0.05, 0.92), (2.2, 0.4, 0.95, 0.92), (1.1, 0.4, 0.95, 0.08), (1.3, 0.3, 0.5, 0.08),
        (0.8, 0.4, 0.5, 0.5), (0.6, 0.3, 0.04, 0.5), (0.7, 0.3, 0.04, 0.06), (0.7, 0.3, 0.04, 0.5), (0.7, 0.3, 0.04, 0.94), (0.7, 0.3, 0.04, 0.5), (0.6, 0.5, 0.5, 0.5),
    ]
    /// `-YoyoLoupePath turn`: at each edge, turning back while it is still being drawn there, twice, and turning again
    /// while it comes off; then a hand trembling where it is drawn to the left edge.
    static let turn: [Leg] = [(-1.0, 0.0), (0, -1), (1, 0), (0, 1)].flatMap { (x: Double, y: Double) -> [Leg] in
        // from the open (0.2 of the picture's width / height off the middle) to 0.4
        func at(_ d: Double) -> (Double, Double) { (0.5 + x * d, 0.5 + y * d) }
        return [(0.35, 0), (0.18, 0.36), (0.18, 0.1), (0.18, 0.36), (0.12, 0.2), (0.12, 0.38), (0.15, 0.12), (0.3, 0.4)]
            .map { (move: $0.0, rest: 0, x: at($0.1).0, y: at($0.1).1) } + [(0.01, 0.5, at(0.4).0, at(0.4).1), (0.4, 0.4, 0.5, 0.5)]
    } + [(1, 0.2, 0.17, 0.5)] + (0..<24).map { (0.07, 0, $0 % 2 == 0 ? 0.145 : 0.17, 0.5) } + [(0.6, 0.6, 0.5, 0.5)]

    /// `-YoyoLoupePath steady`: what the arrow does while the hand hardly moves. Five touches in one place below the
    /// middle; slowly to the left edge, a rest, and off it again, the same at the bottom edge; onto the top edge, along it
    /// into the corner and out again.
    static let steady: [Leg] = [
        (3, 0.6, 0.02, 0.5), (3, 0.6, 0.5, 0.5), (2.4, 0.6, 0.5, 0.97), (2.4, 0.6, 0.5, 0.5),
        (1.5, 0.3, 0.5, 0.08), (2.4, 0.6, 0.03, 0.08), (2.4, 0.3, 0.5, 0.08), (1.5, 0.6, 0.5, 0.5),
    ]
    static let steadyTouches = 7.0
    static func steady(_ t: Double) -> (point: CGPoint, down: Bool) {
        guard t < steadyTouches else { return along(steady, t - steadyTouches) }
        return (CGPoint(x: 0.46, y: 0.66), t.truncatingRemainder(dividingBy: steadyTouches / 5) > 0.5)
    }

    /// `-YoyoLoupePath hand`: a finger's way over the trackpad (phone points from where it came down), always at
    /// `handSpeed`, resting at each turn: from the middle to the left edge, up along it into the corner, and the same way
    /// back; from the middle straight into the corner and back.
    static let handSpeed = 150.0
    static let handStops = [(0, 0), (-196, 0), (-196, -124), (-196, 0), (0, 0), (-196, -124), (0, 0)].map { CGPoint(x: $0.0, y: $0.1) }
    private static let handRest = 0.7, handUp = 0.8
    static let handDuration = zip(handStops, handStops.dropFirst()).reduce(handRest + handUp) { $0 + Double(hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)) / handSpeed + handRest }

    static func hand(_ t: Double) -> (finger: CGPoint, down: Bool) {
        var left = t - handRest
        for (a, b) in zip(handStops, handStops.dropFirst()) {
            let way = Double(hypot(b.x - a.x, b.y - a.y)), u = min(max(left * handSpeed / way, 0), 1)
            if left < way / handSpeed + handRest { return (CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u), true) }
            left -= way / handSpeed + handRest
        }
        return (.zero, false)
    }

    static func duration(_ legs: [Leg]) -> Double { legs.reduce(0.6) { $0 + $1.move + $1.rest } }

    static func along(_ legs: [Leg], _ t: Double) -> (point: CGPoint, down: Bool) {
        var from = CGPoint(x: 0.5, y: 0.5), left = t - 0.6
        for leg in legs where left > 0 {
            let u = min(left / leg.move, 1), e = u * u * (3 - 2 * u)
            let to = CGPoint(x: leg.x, y: leg.y)
            if left < leg.move { return (CGPoint(x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e), true) }
            from = to
            left -= leg.move + leg.rest
        }
        return (from, true)
    }

    /// Where the pointer is `t` seconds into the course, and whether a finger is down.
    static func at(_ t: Double) -> (point: CGPoint, down: Bool) {
        func ease(_ a: CGPoint, _ b: CGPoint, _ u: Double) -> CGPoint {
            let u = min(max(u, 0), 1), s = u * u * (3 - 2 * u)
            return CGPoint(x: a.x + (b.x - a.x) * s, y: a.y + (b.y - a.y) * s)
        }
        let a = CGPoint(x: 0.2, y: 0.3), b = CGPoint(x: 0.5, y: 0.35), c = CGPoint(x: 0.82, y: 0.62)
        let d = CGPoint(x: 0.2, y: 0.6), o = CGPoint(x: 0.5, y: 0.5), e = CGPoint(x: 0.3, y: 0.3)
        let ring = CGPoint(x: o.x + 0.18, y: o.y)
        switch t {
        case ..<2: return (ease(a, b, t / 2), true)
        case ..<2.2: return (ease(b, c, (t - 2) / 0.2), true)
        case ..<3.2: return (c, true)
        case ..<3.45: return (ease(c, d, (t - 3.2) / 0.25), true)
        case ..<4.3: return (d, true)
        case ..<4.6: return (ease(d, ring, (t - 4.3) / 0.3), true)
        case ..<6.6:
            let angle = (t - 4.6) * .pi
            return (CGPoint(x: o.x + 0.18 * cos(angle), y: o.y + 0.25 * sin(angle)), true)
        case ..<7.3: return (ring, true)
        case ..<7.9: return (e, false)
        case ..<8.6: return (e, true)
        case ..<8.7: return (ease(e, CGPoint(x: 0.38, y: 0.3), (t - 8.6) / 0.1), true)
        default: return (CGPoint(x: 0.38, y: 0.3), true)
        }
    }
}
#endif
