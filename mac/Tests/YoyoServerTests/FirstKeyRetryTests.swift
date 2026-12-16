import XCTest
import CoreVideo
@testable import YoyoServer

/// VideoToolbox's low-latency rate control skips the first real picture of a session warmed at a low rate (the stream
/// loop then encodes it again at once: VideoStreamLoop's forced-key retry). Measured on an M1 Pro, 2026-12-16: warmed
/// at 3.5 Mbps (HEVC and H.264), the key 140 ms later was dropped every time; warmed at 8 Mbps or more, never; the
/// immediate second try always gave the key.
final class FirstKeyRetryTests: XCTestCase {
    /// A screen-like picture: light background, sparse dark marks.
    private func screen(_ enc: VideoEncoder) throws -> CVPixelBuffer {
        let b = try XCTUnwrap(enc.makeInputBuffer(width: 1792, height: 1158))
        CVPixelBufferLockBaseAddress(b, [])
        let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        var x: UInt32 = 7
        for i in 0..<CVPixelBufferGetDataSize(b) {
            x = x &* 1_664_525 &+ 1_013_904_223
            base[i] = (i / 4 % 97 < 2 && (i / 7168) % 5 == 0) ? UInt8(x >> 24) : 230
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    func testAKeySkippedAfterALowRateWarmUpComesOnTheImmediateRetry() throws {
        for codec in [VideoCodec.hevc, .h264] where VideoEncoder.isAvailable(codec) {
            let enc = VideoEncoder(codec: codec, bitrate: 3_500_000, expectedFrameRate: 60, ltr: true)
            enc.warmUp(width: 1792, height: 1158)
            Thread.sleep(forTimeInterval: 0.14)
            let b = try screen(enc)
            var r = enc.encodeFrame(b, time: StreamClock.now(), forceKey: true, options: VideoEncodeOptions())
            if case .dropped = r {
                r = enc.encodeFrame(b, time: StreamClock.now(), forceKey: true)
            }
            guard case let .unit(u) = r else { return XCTFail("\(codec): no key on the retry") }
            XCTAssertTrue(u.isKey, "\(codec)")
        }
    }
}
