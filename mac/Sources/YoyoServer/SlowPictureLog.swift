#if os(macOS)
import Darwin
import Foundation

/// One log line per picture whose encode took over `thresholdMs` (at most one per `minInterval`, the ones in between
/// counted), with what might explain it: where the time went inside the encoder (`VideoEncoder.Timing`), the picture,
/// and the Mac's state (load, memory pressure, heat). The stats line only has the window's maximum.
struct SlowPictureLog {
    static let thresholdMs = 100.0
    static let minInterval: TimeInterval = 5
    private var lastAt = -Double.infinity
    private var skipped = 0

    mutating func note(label: String, encodeMs: Double, timing: VideoEncoder.Timing, isKey: Bool, kind: String, width: Int,
                       bytes: Int, sinceLastMs: Double?, bitrate: Int, at now: TimeInterval) {
        guard now - lastAt >= Self.minInterval else { skipped += 1; return }
        lastAt = now
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        var line = "\(label) slow picture: \(f(encodeMs)) ms (submit \(f(timing.submitMs)) wait \(f(timing.waitMs)) "
            + "pack \(f(timing.packMs))\(timing.flushed ? " flushed" : "")\(timing.newSession ? " new session" : ""))"
            + "; \(kind)\(isKey ? " key" : "") \(width)px \(bytes / 1024) KB at \(bitrate / 1000) kbps"
            + (sinceLastMs.map { ", \(f($0)) ms after the last" } ?? "")
            + "; load \(f(load[0])) memory \(Self.memoryPressure) thermal \(Self.thermal)"
        if skipped > 0 { line += "; \(skipped) more since the last line" }
        skipped = 0
        log(line)
    }

    /// `kern.memorystatus_vm_pressure_level`: normal / warn / critical.
    static var memoryPressure: String {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return "?" }
        switch level {
        case 1: return "normal"
        case 2: return "warn"
        case 4: return "critical"
        default: return "\(level)"
        }
    }

    static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "?"
        }
    }
}
#endif
