#if os(macOS)
import AppKit
import CoreAudio
import Foundation

// `GET /voice-line` (docs/LOCAL-API.md「voice line」): a program on this Mac speaks and listens inside another app's
// voice call (a chat app's call, a meeting, a browser's voice assistant). One connection is one line; after the
// `101 Switching Protocols` it carries frames both ways (VoiceLineWire.swift). The unix socket only.
//
// - Hearing (`app=` / `pid=`): a process tap of the app's audio clients alone (its processes, their children, the
//   helpers they are responsible for; looked at again every 0.5 s), mixed to mono, at `hear` Hz in 20 ms frames, in
//   real time: silence is filled in while the app plays nothing (macOS runs a tap's IO only while something plays).
// - Recording state: whether any of those processes runs input (`kAudioProcessPropertyIsRunningInput`), from which
//   device, and whether that is the voice microphone — a call picked up / ended, an app that kept another microphone.
// - Speaking (type 2): queued, played in real time (VoicePlayout): fed into the voice microphone (`mic=1`, VoiceMic:
//   Yoyo Mic's feed, 10 ms at a time) and mixed into what `/audio` watchers hear (VoiceMixBus). Type 3: the watchers
//   only. `mark` is answered when what came before it was played; `clear` drops what is queued.
// - `mic=1`: the default input is the voice microphone while the line is open (DefaultInputLoan; put back on close,
//   and at the next start after a crash). One such line at a time.

/// The open lines of this process, the `mic=1` slot, and where the default input's loan is written down.
final class VoiceLines: @unchecked Sendable {
    static let shared = VoiceLines()
    static let stateFileName = "voice-line-input.json"

    private let lock = NSLock()
    private var micTaken = false
    private var lines: [ObjectIdentifier: VoiceLine] = [:]
    private var stateDirectory: String?

    /// The service starts (its state directory: the socket's): a loan a crashed process left is given back.
    func configure(stateDirectory: String) {
        lock.lock()
        self.stateDirectory = stateDirectory
        lock.unlock()
        if let back = loan.giveBack() { log("voice line: the default input is \(Self.deviceName(back)) again (left by an earlier run)") }
    }

    var loan: DefaultInputLoan {
        lock.lock()
        defer { lock.unlock() }
        return DefaultInputLoan(file: (stateDirectory ?? NSTemporaryDirectory()) + "/" + Self.stateFileName)
    }

    func claimMic() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !micTaken else { return false }
        micTaken = true
        return true
    }

    func releaseMic() {
        lock.lock()
        micTaken = false
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return lines.count
    }

    func add(_ line: VoiceLine) {
        lock.lock()
        lines[ObjectIdentifier(line)] = line
        lock.unlock()
    }

    func remove(_ line: VoiceLine) {
        lock.lock()
        lines[ObjectIdentifier(line)] = nil
        lock.unlock()
    }

    /// Ends every line (a Core Audio restart: their taps and the microphone's id are gone; the service stopping).
    func endAll(reason: String) {
        lock.lock()
        let all = Array(lines.values)
        lock.unlock()
        guard !all.isEmpty else { return }
        log("voice line: ending \(all.count) line(s): \(reason)")
        for line in all { line.end() }
    }

    /// The process is exiting: the default input goes back now (the lines' threads die with the process).
    func restoreForExit() {
        lock.lock()
        let taken = micTaken
        lock.unlock()
        if taken, let back = loan.giveBack() { log("voice line: the default input is \(Self.deviceName(back)) again") }
    }

    static func deviceName(_ uid: String) -> String {
        VoiceHAL.device(uid: uid).map { VoiceHAL.string($0, kAudioObjectPropertyName) }.flatMap { $0.isEmpty ? nil : $0 } ?? uid
    }
}

/// One line (one connection).
final class VoiceLine: @unchecked Sendable {
    let request: VoiceLineRequest
    private let transport: FDTransport
    private let mic: VoiceMic?
    /// The voice microphone's UID (`recording.ours`), whether this line took it or not.
    private let micUID: String
    private let ears: VoiceLineEars?
    private var roots: Set<pid_t>
    private let openedAt = Date()

    private let lock = NSLock()
    private var alive = true
    private var voice: VoicePlayout
    private var watch: VoicePlayout
    private var marks: [(voice: Int64, watch: Int64, id: VoiceLineMarkID)] = []
    private let voiceSource: Int
    private let watchSource: Int
    private let threads = DispatchGroup()

    private let outCond = NSCondition()
    private var outbox: [(data: Data, pcm: Bool)] = []
    private var outClosed = false
    private var droppedUp = 0
    /// Up PCM frames queued for a slow reader before the oldest go (2 s).
    static let maxQueuedUp = 100
    /// The down PCM's rate until a `rate` message says otherwise.
    static let defaultDownRate = 16_000

    // stats (the pump's / the feed's own threads)
    private var playedVoice: Int64 = 0
    private var hearPeak: Float = 0
    private var voicePeak: Float = 0

    init(request: VoiceLineRequest, transport: FDTransport, mic: VoiceMic?, roots: Set<pid_t>) {
        self.request = request
        self.transport = transport
        self.mic = mic
        self.roots = roots
        micUID = mic?.uid ?? VoiceMic.configuredUID()
        ears = request.hears ? VoiceLineEars() : nil
        voice = VoicePlayout(sourceRate: Self.defaultDownRate)
        watch = VoicePlayout(sourceRate: Self.defaultDownRate)
        voiceSource = VoiceMixBus.shared.newSource()
        watchSource = VoiceMixBus.shared.newSource()
    }

    private var isAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return alive
    }

    // MARK: Sending

    private func enqueue(_ data: Data, pcm: Bool) {
        outCond.lock()
        defer { outCond.unlock() }
        guard !outClosed else { return }
        if pcm, outbox.lazy.filter(\.pcm).count >= Self.maxQueuedUp, let i = outbox.firstIndex(where: \.pcm) {
            outbox.remove(at: i)
            droppedUp += 1
        }
        outbox.append((data, pcm))
        outCond.signal()
    }

    private func send(_ object: [String: Any]) { enqueue(VoiceLineFrame.json(object), pcm: false) }

    private func writerLoop() {
        while true {
            outCond.lock()
            while outbox.isEmpty && !outClosed { outCond.wait() }
            if outClosed && outbox.isEmpty {
                outCond.unlock()
                return
            }
            let batch = outbox
            outbox.removeAll(keepingCapacity: true)
            outCond.unlock()
            var bytes = Data()
            for item in batch { bytes.append(item.data) }
            if !transport.send(bytes) {
                end()  // the reader sees the hang-up and closes the line
                return
            }
        }
    }

    // MARK: The line

    /// Serves the upgraded connection until either side ends it (`initial`: bytes that came with the request).
    func run(initial: Data) {
        VoiceLines.shared.add(self)
        defer { VoiceLines.shared.remove(self) }
        var no = timeval(tv_sec: 0, tv_usec: 0)  // reads block: the line lives until a side closes
        setsockopt(transport.fd, SOL_SOCKET, SO_RCVTIMEO, &no, socklen_t(MemoryLayout<timeval>.size))
        var five = timeval(tv_sec: 5, tv_usec: 0)  // a client that stops reading for 5 s is gone
        setsockopt(transport.fd, SOL_SOCKET, SO_SNDTIMEO, &five, socklen_t(MemoryLayout<timeval>.size))

        var app: Any = NSNull()
        if request.hears {
            // the bundle id as the app has it (the query's is matched ignoring case)
            let id = roots.sorted().lazy.compactMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }.first ?? request.app
            app = ["id": id ?? NSNull(), "pids": roots.sorted().map { Int($0) }] as [String: Any]
        }
        send(["t": "ready", "app": app, "mic": mic?.json ?? NSNull()])
        log("voice line: open" + (request.app.map { " app=\($0)" } ?? "") + (request.pid.map { " pid=\($0)" } ?? "")
            + (request.hears ? " (\(roots.count) process(es), hear \(request.hear) Hz)" : "")
            + (mic.map { ", speaking into \($0.name)\($0.fed ? " (fed)" : " (played into a loopback)")" } ?? ""))

        start("yoyo-voice-line-write", qos: .userInitiated) { [self] in writerLoop() }
        start("yoyo-voice-line-feed", qos: .userInteractive) { [self] in feedLoop() }
        start("yoyo-voice-line-pump", qos: .userInteractive) { [self] in pumpLoop() }

        var reader = VoiceLineFrame.Reader()
        reader.feed(initial)
        reading: while true {
            do {
                while let frame = try reader.next() { handle(frame.type, frame.payload) }
            } catch {
                send(["t": "error", "error": "a frame longer than \(VoiceLineFrame.maxPayload) bytes"])
                break reading
            }
            let chunk = transport.receive(max: 65_536)
            if chunk.isEmpty { break }
            reader.feed(chunk)
        }
        close()
    }

    private func start(_ name: String, qos: QualityOfService, _ body: @escaping () -> Void) {
        threads.enter()
        let t = Thread { [threads] in
            body()
            threads.leave()
        }
        t.name = name
        t.qualityOfService = qos
        t.start()
    }

    /// Ends the line from this side (any thread): the reader sees the hang-up and closes it.
    func end() {
        shutdown(transport.fd, SHUT_RDWR)
    }

    private func close() {
        lock.lock()
        guard alive else { lock.unlock(); return }
        alive = false
        lock.unlock()
        outCond.lock()
        outClosed = true
        outbox.removeAll()
        outCond.broadcast()
        outCond.unlock()
        shutdown(transport.fd, SHUT_RDWR)
        // the pump and the feed stop before what they use goes
        _ = threads.wait(timeout: .now() + 2)
        ears?.stop()
        if let mic {
            mic.stop()
            if let back = VoiceLines.shared.loan.giveBack() { log("voice line: the default input is \(VoiceLines.deviceName(back)) again") }
            VoiceLines.shared.releaseMic()
        }
        VoiceMixBus.shared.removeSource(voiceSource)
        VoiceMixBus.shared.removeSource(watchSource)
        log("voice line: closed after \(Int(Date().timeIntervalSince(openedAt))) s"
            + String(format: " (%.1f s of voice played", Double(playedVoice) / VoicePlayout.rate)
            + (droppedUp > 0 ? ", \(droppedUp) up frames dropped for a slow reader)" : ")"))
    }

    private func handle(_ type: UInt8, _ payload: Data) {
        switch type {
        case VoiceLineFrame.voice, VoiceLineFrame.watch:
            let samples = VoiceLinePCM.floats(fromS16: payload)
            lock.lock()
            if type == VoiceLineFrame.voice { voice.enqueue(samples) } else { watch.enqueue(samples) }
            lock.unlock()
        case VoiceLineFrame.json:
            switch VoiceLineCommand.parse(payload) {
            case .rate(let hz):
                lock.lock()
                voice.setSourceRate(hz)
                watch.setSourceRate(hz)
                lock.unlock()
            case .mark(let id):
                lock.lock()
                marks.append((voice.enqueued, watch.enqueued, id))
                lock.unlock()
            case .clear:
                lock.lock()
                voice.clear()
                watch.clear()
                lock.unlock()
                mic?.flush()
                VoiceMixBus.shared.clear(voiceSource)
                VoiceMixBus.shared.clear(watchSource)
            case .invalid(let why):
                send(["t": "error", "error": why])
            case .unknown:
                break
            }
        default:
            break  // a newer client's frame
        }
    }

    // MARK: Speaking: every 10 ms

    /// What is due goes into the microphone and the watchers' mix; marks behind it are answered.
    private func feedLoop() {
        var next = ProcessInfo.processInfo.systemUptime
        while isAlive {
            next += 0.01
            let wait = next - ProcessInfo.processInfo.systemUptime
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) } else if wait < -0.2 { next = ProcessInfo.processInfo.systemUptime }
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let v = voice.take(now: now), w = watch.take(now: now)
            var done: [VoiceLineMarkID] = []
            while let m = marks.first, voice.played >= m.voice, watch.played >= m.watch {
                done.append(m.id)
                marks.removeFirst()
            }
            lock.unlock()
            if !v.isEmpty {
                playedVoice += Int64(v.count)
                for s in v { voicePeak = max(voicePeak, abs(s)) }
                mic?.feed(v)
            }
            if VoiceMixBus.shared.listening {
                VoiceMixBus.shared.push(voiceSource, v)
                VoiceMixBus.shared.push(watchSource, w)
            }
            for id in done { send(["t": "marked", "id": id.json]) }
        }
    }

    // MARK: Hearing: every 20 ms

    private func pumpLoop() {
        guard let ears else { return }
        let frameSamples = request.hear / 50
        var up = StreamResampler(from: ears.rate, to: Double(request.hear))
        var pending: [Float] = []
        var left: [Float] = [], right: [Float] = []
        var recording: VoiceLineRecording?
        var gone = false
        var tapError: String?
        var retryAt: TimeInterval = 0
        var next = ProcessInfo.processInfo.systemUptime
        var lastLog = next
        var tick = 0
        while isAlive {
            next += 0.02
            let wait = next - ProcessInfo.processInfo.systemUptime
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) } else if wait < -0.5 { next = ProcessInfo.processInfo.systemUptime }
            let now = ProcessInfo.processInfo.systemUptime
            if tick % 25 == 0 {
                // the app's processes and audio clients, again: a helper that started, one that left
                if let app = request.app {
                    roots = VoiceLineProcesses.roots(bundleId: app)
                } else if let pid = request.pid {
                    roots = VoiceLineProcesses.alive(pid) ? [pid] : []
                }
                if roots.isEmpty != gone {
                    gone = roots.isEmpty
                    if gone {
                        send(["t": "gone"])
                        log("voice line: the app has no processes any more")
                    }
                }
                let clients = VoiceLineProcesses.objects(of: roots)
                let objects = clients.map(\.object)
                if objects != (ears.tapped ?? []) {
                    if objects.isEmpty {
                        ears.stop()
                    } else if now >= retryAt {
                        do {
                            try ears.start(objects: objects)
                            tapError = nil
                            log("voice line: hearing \(objects.count) audio client(s) (pids \(Set(clients.map(\.pid)).sorted()))")
                        } catch let e as HTTPError {
                            retryAt = now + 5
                            if tapError != e.message {
                                tapError = e.message
                                send(["t": "error", "error": e.message])
                                log("voice line: \(e.message)")
                            }
                        } catch {}
                    }
                }
                let state = VoiceLineRecording.read(objects: objects, micUID: micUID)
                if state != recording {
                    recording = state
                    send(state.json)
                    log("voice line: recording " + (state.on ? "on (\(state.device ?? "?")\(state.ours ? ", the voice microphone" : ""))" : "off"))
                }
            }
            tick += 1
            if up.from != ears.rate { up = StreamResampler(from: ears.rate, to: Double(request.hear)) }
            let chunk = Int(ears.rate * 0.02)
            if left.count != chunk {
                left = [Float](repeating: 0, count: chunk)
                right = left
            }
            let ring = ears.ring
            ring.fillSilence(nowHost: mach_absolute_time())
            while ring.read(left: &left, right: &right, frames: chunk) {
                var mono = [Float](repeating: 0, count: chunk)
                for i in 0..<chunk {
                    mono[i] = (left[i] + right[i]) * 0.5
                    hearPeak = max(hearPeak, abs(mono[i]))
                }
                pending.append(contentsOf: up.process(mono))
            }
            while pending.count >= frameSamples {
                enqueue(VoiceLineFrame.encode(type: VoiceLineFrame.voice, VoiceLinePCM.s16(Array(pending[0..<frameSamples]))), pcm: true)
                pending.removeFirst(frameSamples)
            }
            if now - lastLog >= 10 {
                lastLog = now
                log("voice line: hearing \(ears.tapped?.count ?? 0) client(s), peak \(String(format: "%.1f", audioDBFS(hearPeak))) dBFS;"
                    + " voice \(String(format: "%.1f", Double(playedVoice) / VoicePlayout.rate)) s played, peak \(String(format: "%.1f", audioDBFS(voicePeak))) dBFS")
                hearPeak = 0
                voicePeak = 0
            }
        }
    }
}

extension Router {
    /// `GET /voice-line` (see the top of VoiceLine.swift). Errors before the upgrade: 400 a bad query, 426 not an
    /// upgrade, 404 unknown app / process (and over the link), 409 the microphone is taken, 503 no voice microphone / no
    /// process taps.
    static func voiceLine(_ req: HTTPRequest, _ conn: Connection) throws {
        guard req.remote == nil, let transport = conn.transport as? FDTransport else {
            throw HTTPError(404, "no such endpoint \(req.path)")
        }
        let request = try VoiceLineRequest.parse(req.query)
        guard VoiceLineRequest.asksUpgrade(req.headers) else {
            throw HTTPError(426, "send Connection: Upgrade and Upgrade: \(VoiceLineRequest.protocolName)")
        }
        var roots = Set<pid_t>()
        if request.hears {
            guard #available(macOS 14.2, *) else { throw HTTPError(503, "hearing an app needs macOS 14.2 or later (Core Audio process taps)") }
            if let app = request.app {
                roots = VoiceLineProcesses.roots(bundleId: app)
                guard !roots.isEmpty else { throw HTTPError(404, "no running app \(app)") }
            } else if let pid = request.pid {
                guard VoiceLineProcesses.alive(pid) else { throw HTTPError(404, "no process \(pid)") }
                roots = [pid]
            }
        }
        var mic: VoiceMic?
        if request.mic {
            guard let found = VoiceMic.find() else {
                throw HTTPError(503, "no voice microphone: install Yoyo Mic (mac/YoyoMic), or name one in \(VoiceMic.environmentKey)")
            }
            guard VoiceLines.shared.claimMic() else { throw HTTPError(409, "the microphone is taken by another voice line") }
            do {
                try found.start()
            } catch {
                VoiceLines.shared.releaseMic()
                throw error
            }
            guard VoiceLines.shared.loan.borrow(mic: found.uid) else {
                found.stop()
                VoiceLines.shared.releaseMic()
                throw HTTPError(503, "cannot make \(found.name) the default input")
            }
            mic = found
        }
        AudioServiceWatch.install()
        let line = VoiceLine(request: request, transport: transport, mic: mic, roots: roots)
        let head = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: \(VoiceLineRequest.protocolName)\r\n\r\n"
        _ = conn.write(Data(head.utf8))  // (a client already gone: the line ends at its first read)
        line.run(initial: conn.takeBuffered())
    }

    /// `/status.features`' voice line: whether it can hear apps (process taps), and whether a voice microphone is there.
    static var voiceLineFeatures: [String: Any] {
        var taps = false
        if #available(macOS 14.2, *) { taps = true }
        return ["voiceLine": taps, "voiceMic": VoiceMic.find() != nil]
    }
}
#endif
