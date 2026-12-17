import XCTest
import CoreVideo
@testable import YoyoServer

/// A key frame asked for below `lightKeyBelow` is coded at a coarser quantizer (VideoEncoder.lightKeyQP): smaller, so
/// a slow path carries it sooner; the pictures after it are coded as before.
final class LightKeyTests: XCTestCase {
    /// A screen-like picture: light background, text-like dark marks.
    private func screen(_ enc: VideoEncoder) throws -> CVPixelBuffer {
        let b = try XCTUnwrap(enc.makeInputBuffer(width: 1792, height: 1158))
        CVPixelBufferLockBaseAddress(b, [])
        let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(b)
        var x: UInt32 = 7
        for y in 0..<1158 {
            for i in 0..<(1792 * 4) {
                x = x &* 1_664_525 &+ 1_013_904_223
                let text = (y / 9) % 3 == 0 && (i / 4 / 6) % 9 != 0
                base[y * row + i] = text && x >> 30 == 0 ? 30 : 235
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    private func firstKey(lightBelow: Int, codec: VideoCodec) throws -> (key: Int, next: Bool) {
        let enc = VideoEncoder(codec: codec, bitrate: 3_500_000, expectedFrameRate: 60, ltr: true)
        enc.lightKeyBelow = lightBelow
        enc.warmUp(width: 1792, height: 1158)
        let b = try screen(enc)
        var r = enc.encodeFrame(b, time: StreamClock.now(), forceKey: true)
        if case .dropped = r { r = enc.encodeFrame(b, time: StreamClock.now(), forceKey: true) }
        guard case let .unit(u) = r, u.isKey else { throw XCTSkip("\(codec): no key") }
        Thread.sleep(forTimeInterval: 1.0 / 60)
        let next = enc.encodeFrame(b, time: StreamClock.now())
        if case .failed = next { return (u.data.count, false) }
        return (u.data.count, true)
    }

    func testAKeyAtALowRateIsLighterAndTheStreamGoesOn() throws {
        for codec in [VideoCodec.hevc, .h264] where VideoEncoder.isAvailable(codec) {
            let full = try firstKey(lightBelow: 0, codec: codec)
            let light = try firstKey(lightBelow: 8_000_000, codec: codec)
            print("\(codec): key \(full.key) → \(light.key) bytes")
            XCTAssertLessThan(Double(light.key), 0.8 * Double(full.key), "\(codec)")
            XCTAssertTrue(light.next, "\(codec): the picture after it encodes")
        }
    }
}
