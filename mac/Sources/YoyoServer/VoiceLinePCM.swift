#if os(macOS)
import Foundation

// The voice line's sample plumbing (VoiceLine.swift), free of Core Audio so it can be tested: a streaming resampler,
// a lock-free-to-read ring of floats, the real-time playout of what a client sends, and the bus that mixes lines'
// voices into the `/audio` capture's encoder (AudioCapture.swift).

/// Mono Float32 from one rate to another, chunk by chunk (state carried across chunks). Down: each output sample is
/// the mean of the input it spans (a box filter: enough for speech going to 16 kHz); up: linear interpolation.
struct StreamResampler {
    let from: Double
    let to: Double
    private var pending: [Float] = []
    /// Where the next output sample is, in `pending`'s input samples.
    private var pos: Double = 0

    init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }

    var isIdentity: Bool { from == to }

    mutating func process(_ input: [Float]) -> [Float] {
        if isIdentity { return input }
        pending.append(contentsOf: input)
        let step = from / to
        var out: [Float] = []
        out.reserveCapacity(Int(Double(input.count) / step) + 2)
        if step < 1 {
            while true {
                let i = Int(pos)
                guard i + 1 < pending.count else { break }
                let f = Float(pos - Double(i))
                out.append(pending[i] + (pending[i + 1] - pending[i]) * f)
                pos += step
            }
        } else {
            while true {
                let a = Int(pos), b = Int(pos + step)
                guard b <= pending.count else { break }
                var sum: Float = 0
                for k in a..<b { sum += pending[k] }
                out.append(sum / Float(b - a))
                pos += step
            }
        }
        let drop = min(Int(pos), pending.count)
        if drop > 0 {
            pending.removeFirst(drop)
            pos -= Double(drop)
        }
        return out
    }
}

/// A fixed ring of mono floats: the writer drops the oldest when it is full, the reader takes what is there. One lock,
/// no allocation after `init` (a Core Audio IO thread may read it).
final class FloatRing: @unchecked Sendable {
    let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private var lockStorage = os_unfair_lock_s()
    private var start = 0
    private var count_ = 0
    private(set) var droppedSamples = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        buffer = .allocate(capacity: self.capacity)
        buffer.initialize(repeating: 0, count: self.capacity)
    }

    deinit { buffer.deallocate() }

    var count: Int {
        os_unfair_lock_lock(&lockStorage)
        defer { os_unfair_lock_unlock(&lockStorage) }
        return count_
    }

    func write(_ samples: [Float]) {
        os_unfair_lock_lock(&lockStorage)
        defer { os_unfair_lock_unlock(&lockStorage) }
        for v in samples {
            if count_ == capacity {
                start = (start + 1) % capacity
                count_ -= 1
                droppedSamples += 1
            }
            buffer[(start + count_) % capacity] = v
            count_ += 1
        }
    }

    /// Up to `n` samples added into (`add`) or written over `out`; the rest of `n` untouched (add) or zero. Returns how
    /// many came from the ring.
    @discardableResult
    func read(into out: UnsafeMutablePointer<Float>, _ n: Int, add: Bool = false, gain: Float = 1) -> Int {
        os_unfair_lock_lock(&lockStorage)
        defer { os_unfair_lock_unlock(&lockStorage) }
        let k = min(n, count_)
        for i in 0..<k {
            let v = buffer[(start + i) % capacity] * gain
            if add { out[i] += v } else { out[i] = v }
        }
        if !add { for i in k..<max(k, n) { out[i] = 0 } }
        start = (start + k) % capacity
        count_ -= k
        return k
    }

    func removeAll() {
        os_unfair_lock_lock(&lockStorage)
        start = 0
        count_ = 0
        os_unfair_lock_unlock(&lockStorage)
    }
}

/// What a client sent, played in real time: resampled to 48 kHz on the way in, taken by the clock on the way out
/// (`take`, every 10 ms by the line's feed thread). The clock starts with the first sample after the queue ran dry, so a
/// client that sends faster than real time is played at real time and one that sends in real time is played as it
/// comes. Counters for marks: `enqueued` / `played` (48 kHz samples). Not thread-safe (the line locks around it).
struct VoicePlayout {
    static let rate = 48_000.0
    /// More than this queued (a runaway client) loses what comes after.
    static let maxQueuedSeconds = 600.0

    private var samples: [Float] = []
    private var head = 0
    private(set) var enqueued: Int64 = 0
    private(set) var played: Int64 = 0
    private(set) var droppedSamples: Int64 = 0
    private var resampler: StreamResampler
    private var startedAt: TimeInterval?
    private var sent = 0

    init(sourceRate: Int) {
        resampler = StreamResampler(from: Double(sourceRate), to: Self.rate)
    }

    var queued: Int { samples.count - head }

    /// The rate of what comes next (the resampler starts afresh: a rate change is at a boundary anyway).
    mutating func setSourceRate(_ hz: Int) {
        guard Double(hz) != resampler.from else { return }
        resampler = StreamResampler(from: Double(hz), to: Self.rate)
    }

    mutating func enqueue(_ pcm: [Float]) {
        let out = resampler.process(pcm)
        let room = Int(Self.maxQueuedSeconds * Self.rate) - queued
        let kept = min(out.count, max(0, room))
        if kept < out.count { droppedSamples += Int64(out.count - kept) }
        samples.append(contentsOf: out[0..<kept])
        // (dropped samples count as enqueued and played: a mark after them still answers)
        enqueued += Int64(out.count)
        played += Int64(out.count - kept)
    }

    /// What is due at `now` (seconds on a monotonic clock): [] while nothing is queued.
    mutating func take(now: TimeInterval) -> [Float] {
        let available = queued
        guard available > 0 else {
            startedAt = nil
            return []
        }
        if startedAt == nil {
            startedAt = now - 0.01
            sent = 0
        }
        let due = Int(((now - startedAt!) * Self.rate).rounded()) - sent
        let n = min(available, due)
        guard n > 0 else { return [] }
        let out = Array(samples[head..<(head + n)])
        head += n
        sent += n
        played += Int64(n)
        if head > 1 << 16 {
            samples.removeFirst(head)
            head = 0
        }
        return out
    }

    /// Drops what is queued: everything sent counts as played.
    mutating func clear() {
        samples.removeAll(keepingCapacity: true)
        head = 0
        played = enqueued
        startedAt = nil
        resampler = StreamResampler(from: resampler.from, to: Self.rate)
    }
}

/// The voice lines' sound in what `/audio` watchers hear (and Link sessions' sound: the same capture). The global tap
/// leaves this process out, so the voice is never played to be heard: the capture's encode thread adds each source's
/// samples to its PCM before encoding (`mix`). While no capture runs (nobody watching), pushes are dropped.
///
/// Each source (a line's voice, its watchers-only sound) has a short FIFO at the capture's rate: it starts playing
/// once `prime` is buffered (the feed thread pushes every 10 ms, the encoder takes 20 ms at a time, on another clock),
/// stops when it runs dry, and keeps at most `cap` (the oldest goes: two clocks drift apart).
final class VoiceMixBus: @unchecked Sendable {
    static let shared = VoiceMixBus()
    static let prime: Double = 0.04
    static let cap: Double = 0.25

    private final class Source {
        let ring: FloatRing
        var resampler: StreamResampler
        var playing = false
        init(rate: Double) {
            ring = FloatRing(capacity: Int(VoiceMixBus.cap * rate))
            resampler = StreamResampler(from: VoicePlayout.rate, to: rate)
        }
    }

    private let lock = NSLock()
    private var owner: ObjectIdentifier?
    private var rate: Double?
    private var ids = Set<Int>()
    private var sources: [Int: Source] = [:]
    private var nextID = 1
    private var scratch: [Float] = []

    /// A capture is running: pushes go somewhere.
    var listening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rate != nil
    }

    func newSource() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        ids.insert(id)
        if let rate { sources[id] = Source(rate: rate) }
        return id
    }

    func removeSource(_ id: Int) {
        lock.lock()
        ids.remove(id)
        sources[id] = nil
        lock.unlock()
    }

    /// A capture started (its tap's rate: what `mix` is asked for).
    func attach(_ capture: ObjectIdentifier, rate: Double) {
        lock.lock()
        owner = capture
        self.rate = rate
        sources = Dictionary(uniqueKeysWithValues: ids.map { ($0, Source(rate: rate)) })
        lock.unlock()
    }

    func detach(_ capture: ObjectIdentifier) {
        lock.lock()
        if owner == capture {
            owner = nil
            rate = nil
            sources = [:]
        }
        lock.unlock()
    }

    /// 48 kHz mono samples of source `id`, as they are played.
    func push(_ id: Int, _ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let s = sources[id] else { return }
        s.ring.write(s.resampler.process(samples))
    }

    /// What source `id` holds is dropped (the line's `clear`).
    func clear(_ id: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let s = sources[id] else { return }
        s.ring.removeAll()
        s.playing = false
    }

    /// Adds every playing source's next `frames` samples to both channels (the capture's encode thread, before
    /// encoding). Returns whether anything was added.
    @discardableResult
    func mix(left: inout [Float], right: inout [Float], frames: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let rate, !sources.isEmpty else { return false }
        if scratch.count < frames { scratch = [Float](repeating: 0, count: frames) }
        var any = false
        for s in sources.values {
            if !s.playing {
                guard Double(s.ring.count) >= Self.prime * rate else { continue }
                s.playing = true
            }
            let got = scratch.withUnsafeMutableBufferPointer { s.ring.read(into: $0.baseAddress!, frames) }
            if got == 0 {
                s.playing = false
                continue
            }
            any = true
            for i in 0..<got {
                left[i] = max(-1, min(1, left[i] + scratch[i]))
                right[i] = max(-1, min(1, right[i] + scratch[i]))
            }
            // ran dry: buffer up again before the next sound (the end of a sentence, or the feed fell behind)
            if got < frames { s.playing = false }
        }
        return any
    }
}
#endif
