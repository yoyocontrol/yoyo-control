#if os(macOS)
import Foundation

// The voice line's wire (docs/LOCAL-API.md「voice line」; the line itself is VoiceLine.swift). After the 101 the raw
// connection carries frames both ways: `[u8 type][u32 BE length][payload]`.
//
// - 1 JSON. Down: `rate` / `mark` / `clear`. Up: `ready`, `marked`, `recording`, `gone`, `error`.
// - 2 PCM s16le mono. Down: the voice (into the microphone and the watchers' mix). Up: the app's sound.
// - 3 PCM s16le mono, down only: into the watchers' mix only.
// Unknown types are skipped (a newer client's frame).

enum VoiceLineFrame {
    static let json: UInt8 = 1
    static let voice: UInt8 = 2
    static let watch: UInt8 = 3
    /// A longer frame ends the line (4 MiB: 87 s of 24 kHz PCM; a client sends far smaller ones).
    static let maxPayload = 4 << 20

    static func encode(type: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        let n = UInt32(payload.count)
        out.append(contentsOf: [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
        out.append(payload)
        return out
    }

    static func json(_ object: [String: Any]) -> Data {
        encode(type: json, (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8))
    }

    struct TooLarge: Error { let length: Int }

    /// Frames out of a byte stream, as the bytes come.
    struct Reader {
        private var buffer = Data()

        mutating func feed(_ data: Data) { buffer.append(data) }

        /// The next whole frame, nil until one is there; throws on a frame longer than `maxPayload`.
        mutating func next() throws -> (type: UInt8, payload: Data)? {
            guard buffer.count >= 5 else { return nil }
            let s = buffer.startIndex
            let length = Int(buffer[s + 1]) << 24 | Int(buffer[s + 2]) << 16 | Int(buffer[s + 3]) << 8 | Int(buffer[s + 4])
            guard length <= VoiceLineFrame.maxPayload else { throw TooLarge(length: length) }
            guard buffer.count >= 5 + length else { return nil }
            let type = buffer[s]
            let payload = Data(buffer[(s + 5)..<(s + 5 + length)])
            buffer = Data(buffer[(s + 5 + length)...])
            return (type, payload)
        }
    }
}

/// `GET /voice-line`'s query: `app=<bundle id>`, `pid=<n>` (instead of `app`: a process and its children / helpers,
/// for a program that is not an app), `mic=1`, `hear=<Hz>`.
struct VoiceLineRequest: Equatable {
    var app: String?
    var pid: pid_t?
    var mic = false
    /// The up PCM's rate (8000…48000, a multiple of 50: 20 ms frames of whole samples).
    var hear = 16_000

    /// Whether the line hears something (and so watches its recording state).
    var hears: Bool { app != nil || pid != nil }

    static let rates = 8_000...48_000

    static func parse(_ query: [String: String]) throws -> VoiceLineRequest {
        var r = VoiceLineRequest()
        if let app = query["app"] {
            let trimmed = app.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.count <= 255,
                  trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else {
                throw HTTPError(400, "app must be a bundle id")
            }
            r.app = trimmed
        }
        if let raw = query["pid"] {
            guard let pid = Int32(raw), pid > 0 else { throw HTTPError(400, "pid must be a positive integer") }
            guard r.app == nil else { throw HTTPError(400, "app and pid don't go together") }
            r.pid = pid
        }
        switch query["mic"]?.lowercased() {
        case nil, "", "0", "false": r.mic = false
        case "1", "true": r.mic = true
        default: throw HTTPError(400, "mic must be 1 or 0")
        }
        if let raw = query["hear"], !raw.isEmpty {
            guard let hz = Int(raw), rates.contains(hz), hz % 50 == 0 else {
                throw HTTPError(400, "hear must be 8000…48000 Hz, a multiple of 50")
            }
            r.hear = hz
        }
        return r
    }

    /// The request asks for the upgrade (`Connection: Upgrade`, `Upgrade: yoyo-voice-line`).
    static func asksUpgrade(_ headers: [String: String]) -> Bool {
        let connection = (headers["connection"] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return connection.contains("upgrade") && headers["upgrade"]?.trimmingCharacters(in: .whitespaces).lowercased() == protocolName
    }

    static let protocolName = "yoyo-voice-line"
}

/// A down JSON message.
enum VoiceLineCommand: Equatable {
    case rate(Int)
    /// `id` as the client sent it (a number or a string), echoed in `marked`.
    case mark(VoiceLineMarkID)
    case clear
    /// Not understood: `error` names it, the line goes on.
    case invalid(String)
    /// A `t` this side doesn't know (a newer client's): skipped.
    case unknown

    static func parse(_ payload: Data) -> VoiceLineCommand {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any], let t = o["t"] as? String else {
            return .invalid("a JSON frame must be an object with t")
        }
        switch t {
        case "rate":
            guard let hz = (o["hz"] as? NSNumber)?.doubleValue, hz.rounded() == hz, VoiceLineRequest.rates.contains(Int(hz)) else {
                return .invalid("rate: hz must be 8000…48000")
            }
            return .rate(Int(hz))
        case "mark":
            if let s = o["id"] as? String { return .mark(.string(s)) }
            if let n = o["id"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return .mark(.number(n.doubleValue)) }
            return .invalid("mark: id must be a number or a string")
        case "clear":
            return .clear
        default:
            return .unknown
        }
    }
}

enum VoiceLineMarkID: Equatable {
    case number(Double)
    case string(String)

    var json: Any {
        switch self {
        case .number(let d): d.rounded() == d && abs(d) < 1e15 ? Int64(d) as Any : d as Any
        case .string(let s): s
        }
    }
}

/// PCM s16le ⇄ Float32.
enum VoiceLinePCM {
    static func floats(fromS16 data: Data) -> [Float] {
        let n = data.count / 2
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            for i in 0..<n { out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        return out
    }

    static func s16(_ samples: [Float]) -> Data {
        var out = Data(count: samples.count * 2)
        out.withUnsafeMutableBytes { raw in
            for (i, v) in samples.enumerated() {
                let c = max(-1, min(1, v))
                raw.storeBytes(of: Int16((c * 32767).rounded()).littleEndian, toByteOffset: i * 2, as: Int16.self)
            }
        }
        return out
    }
}
#endif
