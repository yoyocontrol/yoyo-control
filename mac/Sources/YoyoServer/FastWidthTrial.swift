#if os(macOS)
import Foundation

/// A stream below 1080p's area that could go past it (`VideoEncoder.fastWidth`), measuring which size encodes faster
/// with its own pictures (docs: `VideoEncoder.prefersAbove1080p`, whose start-up probe can catch the encoder's early,
/// faster speed). Pure: the loop feeds it each new picture's encode time and width, and does what it answers.
///
/// - Watching at the narrow width: every `samples` new (non-key) pictures, their median; at or above `slowMs`, try the
///   wide width.
/// - Trying: the first `settle` pictures at the wide width are skipped (a new session); then `samples` more. Faster by
///   `keepRatio` or better: keep it, and streams from now on start there. Otherwise go back, and stop measuring.
struct FastWidthTrial: Equatable {
    enum Action: Equatable {
        /// Go to this width (the next picture is a key frame at the new size).
        case resize(Int)
        /// Done: whether the wide width was faster (`VideoEncoder.learnAbove1080p`); the narrow / wide medians.
        case learned(prefersWide: Bool, narrowMs: Double, wideMs: Double)
    }

    static let slowMs = 13.0
    static let samples = 60
    static let settle = 10
    static let keepRatio = 0.8

    let narrow: Int
    let wide: Int
    private(set) var narrowMedian: Double?
    private(set) var done = false
    private var times: [Double] = []
    private var skipped = 0

    init(narrow: Int, wide: Int) {
        self.narrow = narrow
        self.wide = wide
    }

    /// One new picture went out (`isKey`: a key frame, not counted; `width`: its width).
    mutating func note(encodeMs: Double, width: Int, isKey: Bool) -> Action? {
        guard !done, !isKey else { return nil }
        if let before = narrowMedian {
            guard width == wide else { return nil }  // still the old size's pictures
            if skipped < Self.settle { skipped += 1; return nil }
            times.append(encodeMs)
            guard times.count >= Self.samples else { return nil }
            let after = Self.median(times)
            done = true
            if after <= before * Self.keepRatio { return .learned(prefersWide: true, narrowMs: before, wideMs: after) }
            return .learned(prefersWide: false, narrowMs: before, wideMs: after)
        }
        guard width == narrow else { return nil }
        times.append(encodeMs)
        guard times.count >= Self.samples else { return nil }
        let m = Self.median(times)
        times.removeAll()
        guard m >= Self.slowMs else { return nil }
        narrowMedian = m
        return .resize(wide)
    }

    static func median(_ a: [Double]) -> Double {
        let s = a.sorted()
        return s[s.count / 2]
    }
}
#endif
