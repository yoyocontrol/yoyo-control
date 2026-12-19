#if os(macOS)
import AppKit
import CoreAudio
import Darwin
import Foundation

// The voice line's Core Audio side (VoiceLine.swift): whose processes are an app's, the tap that hears them, whether
// they record a microphone, the virtual microphone the voice is fed into, and the default input borrowed for it.

// MARK: - Properties

enum VoiceHAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &out) == noErr else { return [] }
        return Array(out.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var a = address(selector)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var a = address(selector)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var value: UInt32 = 0
        return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func has(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var a = address(selector)
        return AudioObjectHasProperty(object, &a)
    }

    static func channels(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func nominalRate(_ device: AudioObjectID) -> Double? {
        var a = address(kAudioDevicePropertyNominalSampleRate)
        var size = UInt32(MemoryLayout<Float64>.size)
        var value: Float64 = 0
        return AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr && value > 0 ? value : nil
    }

    static var devices: [AudioObjectID] { ids(system, kAudioHardwarePropertyDevices) }

    static func device(uid: String) -> AudioObjectID? {
        devices.first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static var defaultInput: AudioObjectID? {
        uint32(system, kAudioHardwarePropertyDefaultInputDevice).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static func setDefaultInput(_ device: AudioObjectID) -> Bool {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var d = device
        return AudioObjectSetPropertyData(system, &a, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &d) == noErr
    }

    /// A device's sub-devices when it is an aggregate (a voice-processing unit records through a private one).
    static func subDevices(_ device: AudioObjectID) -> [AudioObjectID] {
        guard uint32(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAggregate else { return [] }
        return ids(device, kAudioAggregateDevicePropertyActiveSubDeviceList)
    }
}

// MARK: - Whose sound

/// The audio clients that belong to an app: its processes (`roots`), their children, and the helpers they are
/// responsible for (a browser's audio service, WebKit's GPU process: launchd's children, the app's in every other way).
enum VoiceLineProcesses {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsible: ResponsibleFn? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFn.self)
    }()

    static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    static func alive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    static func belongs(_ pid: pid_t, to roots: Set<pid_t>) -> Bool {
        if roots.contains(pid) { return true }
        if let r = responsible?(pid), r > 1, roots.contains(r) { return true }
        var at = pid
        for _ in 0..<12 {
            guard let up = parent(of: at), up > 1 else { return false }
            if roots.contains(up) { return true }
            at = up
        }
        return false
    }

    /// The running instances of the app with this bundle id (case ignored).
    static func roots(bundleId: String) -> Set<pid_t> {
        let want = bundleId.lowercased()
        return Set(NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier?.lowercased() == want && !$0.isTerminated }
            .map(\.processIdentifier))
    }

    /// The Core Audio process objects (and their pids) of `roots`' processes, this process never among them.
    static func objects(of roots: Set<pid_t>) -> [(object: AudioObjectID, pid: pid_t)] {
        guard !roots.isEmpty else { return [] }
        let me = getpid()
        return VoiceHAL.ids(VoiceHAL.system, kAudioHardwarePropertyProcessObjectList).compactMap { object in
            guard let raw = VoiceHAL.uint32(object, kAudioProcessPropertyPID) else { return nil }
            let pid = pid_t(bitPattern: raw)
            return pid != me && pid > 0 && belongs(pid, to: roots) ? (object, pid) : nil
        }.sorted { $0.object < $1.object }
    }
}

// MARK: - Recording

/// Whether any of the app's processes runs input, and from which device.
struct VoiceLineRecording: Equatable {
    var on: Bool
    /// The input device's name (the real one under a voice-processing aggregate); nil when not recording.
    var device: String?
    /// That device is the voice microphone.
    var ours: Bool

    static let off = VoiceLineRecording(on: false, device: nil, ours: false)

    var json: [String: Any] {
        ["t": "recording", "on": on, "device": device ?? NSNull(), "ours": ours]
    }

    /// Reads `kAudioProcessPropertyIsRunningInput` / `kAudioProcessPropertyDevices` (input) of `objects`.
    static func read(objects: [AudioObjectID], micUID: String?) -> VoiceLineRecording {
        var inputs: [AudioObjectID] = []
        var on = false
        for object in objects where VoiceHAL.uint32(object, kAudioProcessPropertyIsRunningInput) ?? 0 != 0 {
            on = true
            inputs += VoiceHAL.ids(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)
        }
        guard on else { return .off }
        var name: String?, ours = false
        for device in inputs {
            // an aggregate (voice processing's private one): the input-side sub-devices are what it records
            let subs = VoiceHAL.subDevices(device).filter { VoiceHAL.channels($0, kAudioObjectPropertyScopeInput) > 0 }
            for d in subs.isEmpty ? [device] : subs {
                let isMic = micUID != nil && VoiceHAL.string(d, kAudioDevicePropertyDeviceUID) == micUID
                if name == nil || (isMic && !ours) { name = VoiceHAL.string(d, kAudioObjectPropertyName) }
                if isMic { ours = true }
            }
        }
        return VoiceLineRecording(on: true, device: name, ours: ours)
    }
}

// MARK: - Hearing

/// A process tap of some audio clients in a tap-only aggregate device (as AudioCapture's), writing into a ring the
/// line owns; taps come and go as the app's audio clients do, the ring stays (its silence fill covers the gaps).
final class VoiceLineEars {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var ring: AudioRing
    /// The tap's rate (the ring's).
    private(set) var rate: Double
    /// What the tap is of now (nil: no tap).
    private(set) var tapped: [AudioObjectID]?

    init(rate: Double = 48_000) {
        self.rate = rate
        ring = AudioRing(capacityFrames: Int(rate), sampleRate: rate)
    }

    deinit { stop() }

    /// A tap of `objects` (replacing the one running). Throws why not.
    func start(objects: [AudioObjectID]) throws {
        stop()
        guard #available(macOS 14.2, *) else { throw HTTPError(503, "hearing an app needs macOS 14.2 or later (Core Audio process taps)") }
        let description = CATapDescription(stereoMixdownOfProcesses: objects)
        description.name = "Yoyo Control voice line"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw HTTPError(503, "cannot create the app's tap (\(AudioCapture.osStatus(status)))")
        }
        tap = tapID
        do {
            let format = try AudioCapture.tapFormat(tapID)
            guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32, format.mSampleRate > 0 else {
                throw HTTPError(503, "unsupported tap format \(AudioCapture.describe(format))")
            }
            if format.mSampleRate != rate {
                rate = format.mSampleRate
                ring = AudioRing(capacityFrames: Int(rate), sampleRate: rate)
            }
            aggregate = try AudioCapture.makeAggregate(tapUID: description.uuid.uuidString, name: "Yoyo Control voice line tap",
                                                       uidPrefix: "ca.sarria.yoyocontrol.voice-line")
            var proc: AudioDeviceIOProcID?
            var s = AudioDeviceCreateIOProcID(aggregate, voiceLineIOProc, Unmanaged.passUnretained(ring).toOpaque(), &proc)
            guard s == noErr, let proc else { throw HTTPError(503, "AudioDeviceCreateIOProcID failed (\(AudioCapture.osStatus(s)))") }
            procID = proc
            s = AudioDeviceStart(aggregate, proc)
            guard s == noErr else { throw HTTPError(503, "AudioDeviceStart failed (\(AudioCapture.osStatus(s)))") }
        } catch {
            stop()
            throw error
        }
        tapped = objects
    }

    func stop() {
        if aggregate != kAudioObjectUnknown, let procID { AudioDeviceStop(aggregate, procID) }
        AudioCapture.destroy(tap: tap, aggregate: aggregate, proc: procID)
        procID = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
        tapped = nil
    }
}

/// The ears' IOProc: copy into the ring (Core Audio's real-time thread: no allocation, no lock but the ring's).
private func voiceLineIOProc(_ device: AudioObjectID, _ now: UnsafePointer<AudioTimeStamp>, _ input: UnsafePointer<AudioBufferList>,
                             _ inputTime: UnsafePointer<AudioTimeStamp>, _ output: UnsafeMutablePointer<AudioBufferList>,
                             _ outputTime: UnsafePointer<AudioTimeStamp>, _ context: UnsafeMutableRawPointer?) -> OSStatus {
    guard let context else { return noErr }
    let ring = Unmanaged<AudioRing>.fromOpaque(context).takeUnretainedValue()
    let host = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : mach_absolute_time()
    ring.write(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), hostTime: host)
    return noErr
}

// MARK: - Speaking: the virtual microphone

/// The device the voice goes into. Fed (`fed`): a driver with the feed property (Yoyo Mic, mac/YoyoMic): the samples
/// are handed to it as a property, never played, so an app's echo canceller has nothing to cancel them by. Played:
/// a loopback device (both an output and an input) named by `YOYO_VOICE_MIC`: the voice is played into its output
/// (apps with Apple's voice processing cancel it).
final class VoiceMic: @unchecked Sendable {
    static let yoyoMicUID = "ca.sarria.yoyocontrol.mic.device"
    /// The feed's properties (YoyoMic.c): CFData of Float32 mono 48 kHz; a flush.
    static let feedSelector: AudioObjectPropertySelector = 0x6E76_7063  // 'nvpc'
    static let flushSelector: AudioObjectPropertySelector = 0x6E76_636C  // 'nvcl'
    static let environmentKey = "YOYO_VOICE_MIC"

    let device: AudioObjectID
    let uid: String
    let name: String
    let fed: Bool
    private var procID: AudioDeviceIOProcID?
    /// Played mode: what the IOProc renders (at the device's rate).
    private var playRing: FloatRing?
    private var playResampler: StreamResampler?
    private var failedFeed = false

    private init(device: AudioObjectID, uid: String, fed: Bool) {
        self.device = device
        self.uid = uid
        self.fed = fed
        name = VoiceHAL.string(device, kAudioObjectPropertyName)
    }

    /// The UID of the voice microphone this service uses: `YOYO_VOICE_MIC`, else Yoyo Mic's.
    static func configuredUID(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let named = environment[environmentKey]?.trimmingCharacters(in: .whitespaces) ?? ""
        return named.isEmpty ? yoyoMicUID : named
    }

    /// The voice microphone, if it is there and usable: an input device with the feed, or (named) a loopback.
    static func find(environment: [String: String] = ProcessInfo.processInfo.environment) -> VoiceMic? {
        let uid = configuredUID(environment: environment)
        guard let device = VoiceHAL.device(uid: uid), VoiceHAL.channels(device, kAudioObjectPropertyScopeInput) > 0 else { return nil }
        if VoiceHAL.has(device, feedSelector) { return VoiceMic(device: device, uid: uid, fed: true) }
        return VoiceHAL.channels(device, kAudioObjectPropertyScopeOutput) > 0 ? VoiceMic(device: device, uid: uid, fed: false) : nil
    }

    var json: [String: Any] { ["device": name, "uid": uid, "fed": fed] }

    /// Played mode: start playing (silence until fed). Fed mode: nothing to start.
    func start() throws {
        guard !fed else { return }
        let rate = VoiceHAL.nominalRate(device) ?? 48_000
        let ring = FloatRing(capacity: Int(rate))
        playRing = ring
        playResampler = StreamResampler(from: VoicePlayout.rate, to: rate)
        var id: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&id, device, nil) { _, _, _, output, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let c = max(1, Int(buffer.mNumberChannels))
                let frames = Int(buffer.mDataByteSize) / (4 * c)
                let out = data.assumingMemoryBound(to: Float.self)
                if c == 1 {
                    ring.read(into: out, frames)
                } else {
                    // mono into every channel: read into the first channel's slots, then spread
                    ring.read(into: out, frames)
                    for i in stride(from: frames - 1, through: 0, by: -1) {
                        let v = out[i]
                        for k in 0..<c { out[i * c + k] = v }
                    }
                }
                break  // (one buffer: a loopback's output is one interleaved stream)
            }
        }
        guard status == noErr, let id else { throw HTTPError(503, "cannot play into \(name) (\(AudioCapture.osStatus(status)))") }
        guard AudioDeviceStart(device, id) == noErr else {
            AudioDeviceDestroyIOProcID(device, id)
            throw HTTPError(503, "cannot start \(name)")
        }
        procID = id
    }

    func stop() {
        flush()
        guard let id = procID else { return }
        AudioDeviceStop(device, id)
        AudioDeviceDestroyIOProcID(device, id)
        procID = nil
    }

    /// 48 kHz mono samples, as they are due (the line's feed thread paces them).
    func feed(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        if fed {
            var address = VoiceHAL.address(Self.feedSelector)
            var data = samples.withUnsafeBytes { Data($0) } as CFData
            let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), &data)
            if status != noErr, !failedFeed {
                failedFeed = true
                log("voice line: \(name) does not take the voice (\(AudioCapture.osStatus(status)))")
            }
        } else if let ring = playRing, var r = playResampler {
            ring.write(r.process(samples))
            playResampler = r
        }
    }

    /// What the driver holds for the future is dropped (`clear`, the line's end).
    func flush() {
        if fed {
            var address = VoiceHAL.address(Self.flushSelector)
            var nothing = Data() as CFData
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), &nothing)
        } else {
            playRing?.removeAll()
        }
    }
}

// MARK: - The default input, borrowed

/// The Mac's default input as the loan sees it (Core Audio, or a fake in the tests).
protocol DefaultInputSystem {
    var defaultInputUID: String? { get }
    func setDefaultInput(uid: String) -> Bool
    func exists(uid: String) -> Bool
    /// An input to fall back on when the one to put back is gone (the built-in microphone), not `excluding`.
    func fallbackInputUID(excluding: String) -> String?
}

struct HALDefaultInputs: DefaultInputSystem {
    var defaultInputUID: String? {
        VoiceHAL.defaultInput.map { VoiceHAL.string($0, kAudioDevicePropertyDeviceUID) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func setDefaultInput(uid: String) -> Bool {
        guard let device = VoiceHAL.device(uid: uid) else { return false }
        return VoiceHAL.setDefaultInput(device)
    }

    func exists(uid: String) -> Bool { VoiceHAL.device(uid: uid) != nil }

    func fallbackInputUID(excluding: String) -> String? {
        let inputs = VoiceHAL.devices.filter { VoiceHAL.channels($0, kAudioObjectPropertyScopeInput) > 0 }
        let builtIn = inputs.first { VoiceHAL.uint32($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn }
        return builtIn.map { VoiceHAL.string($0, kAudioDevicePropertyDeviceUID) }.flatMap { $0 == excluding ? nil : $0 }
    }
}

/// While a `mic=1` line is open the default input is the voice microphone. What it was is written to `file` first
/// (`{ previous, mic }`), so it is put back when the line closes — and at the service's next start if it died with a
/// line open. Put back only while the default is still the microphone (somebody who picked another input meanwhile
/// keeps it); if the previous input is gone, the built-in one.
struct DefaultInputLoan {
    let file: String
    var system: DefaultInputSystem = HALDefaultInputs()

    struct Record: Codable, Equatable {
        var previous: String
        var mic: String
    }

    var record: Record? {
        guard let data = FileManager.default.contents(atPath: file) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    /// Makes `mic` the default input. Returns false when it could not; an earlier record (a loan not given back yet) is
    /// kept, so the input from before that one is what comes back.
    func borrow(mic: String) -> Bool {
        let before = system.defaultInputUID
        if before == mic { return true }
        if record == nil, let before {
            let data = (try? JSONEncoder().encode(Record(previous: before, mic: mic))) ?? Data()
            FileManager.default.createFile(atPath: file, contents: data, attributes: [.posixPermissions: 0o600])
        }
        guard system.setDefaultInput(uid: mic) else {
            if record?.mic == mic, record?.previous == before { try? FileManager.default.removeItem(atPath: file) }
            return false
        }
        return true
    }

    /// Puts the recorded input back (see above) and forgets the record. Returns what is the default now, if it changed.
    @discardableResult
    func giveBack() -> String? {
        guard let r = record else {
            // (an unreadable file is no use to anyone)
            if FileManager.default.fileExists(atPath: file) { try? FileManager.default.removeItem(atPath: file) }
            return nil
        }
        defer { try? FileManager.default.removeItem(atPath: file) }
        guard system.defaultInputUID == r.mic else { return nil }
        let target = system.exists(uid: r.previous) ? r.previous : system.fallbackInputUID(excluding: r.mic)
        guard let target, system.setDefaultInput(uid: target) else { return nil }
        return target
    }
}
#endif
