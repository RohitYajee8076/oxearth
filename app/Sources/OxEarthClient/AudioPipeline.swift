import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

// MARK: - Input devices

/// One CoreAudio device that can capture audio.
public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public let deviceID: AudioDeviceID
    /// Stable across reboots and re-plugs; this is what gets persisted as the user's choice.
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let nominalSampleRate: Double
    public let isSystemDefault: Bool

    public var id: String { uid }

    public init(
        deviceID: AudioDeviceID,
        uid: String,
        name: String,
        inputChannels: Int,
        nominalSampleRate: Double,
        isSystemDefault: Bool
    ) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.inputChannels = inputChannels
        self.nominalSampleRate = nominalSampleRate
        self.isSystemDefault = isSystemDefault
    }
}

/// Every device with at least one input channel, system default first, then alphabetical.
public func enumerateInputDevices() -> [AudioInputDevice] {
    AudioPipeline.enumerateInputDevices()
}

public enum AudioPipeline {
    public static let selectedInputDeviceDefaultsKey = "oxearth.voice.inputDeviceUID"

    /// The user's persisted microphone choice (`nil` = follow the system default input).
    public static var selectedInputDeviceUID: String? {
        get {
            let raw = UserDefaults.standard.string(forKey: selectedInputDeviceDefaultsKey)
            return (raw?.isEmpty ?? true) ? nil : raw
        }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: selectedInputDeviceDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedInputDeviceDefaultsKey)
            }
        }
    }

    public static func enumerateInputDevices() -> [AudioInputDevice] {
        let defaultID = defaultInputDeviceID()
        var devices: [AudioInputDevice] = []
        for id in allDeviceIDs() {
            let channels = inputChannelCount(of: id)
            guard channels > 0, let uid = stringProperty(of: id, selector: kAudioDevicePropertyDeviceUID) else { continue }
            let name = stringProperty(of: id, selector: kAudioObjectPropertyName) ?? uid
            devices.append(
                AudioInputDevice(
                    deviceID: id,
                    uid: uid,
                    name: name,
                    inputChannels: channels,
                    nominalSampleRate: nominalSampleRate(of: id),
                    isSystemDefault: id == defaultID
                )
            )
        }
        return devices.sorted { a, b in
            if a.isSystemDefault != b.isSystemDefault { return a.isSystemDefault }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return (status == noErr && id != AudioDeviceID(kAudioObjectUnknown)) ? id : nil
    }

    /// Pure picker: the device with `uid` if it is still plugged in, otherwise `nil` (system default).
    public static func pickDevice(uid: String?, from devices: [AudioInputDevice]) -> AudioInputDevice? {
        guard let uid, !uid.isEmpty else { return nil }
        return devices.first { $0.uid == uid }
    }

    /// The persisted device if it is available right now, else `nil` meaning "use the system default".
    public static func resolveSelectedDevice() -> AudioInputDevice? {
        guard let uid = selectedInputDeviceUID else { return nil }
        return pickDevice(uid: uid, from: enumerateInputDevices())
    }

    /// Points the engine's input node at `device` (a no-op returning `true` for the system default).
    /// Must run while the engine is stopped and before the input format is read.
    @discardableResult
    public static func applyInputDevice(_ device: AudioInputDevice?, to engine: AVAudioEngine) -> Bool {
        guard let device else { return true }
        guard let unit = engine.inputNode.audioUnit else { return false }
        var id = device.deviceID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr
    }

    // MARK: CoreAudio plumbing

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func inputChannelCount(of id: AudioDeviceID) -> Int {
        var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func nominalSampleRate(of id: AudioDeviceID) -> Double {
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : 0
    }

    private static func stringProperty(of id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }
}

// MARK: - PCM chunking and resampling

/// Sample rates the voice stack streams at.
public enum PCMTargetFormat: Sendable {
    /// Local ONNX speech-to-text (Parakeet / Canary / Whisper).
    case stt16k
    /// Gemini Live / OpenAI Realtime duplex audio.
    case live24k

    public var sampleRate: Double {
        switch self {
        case .stt16k: return 16_000
        case .live24k: return 24_000
        }
    }
}

/// Re-frames a continuous mono Int16 stream into fixed-duration chunks (default 40 ms: 640 samples @ 16 kHz,
/// 960 @ 24 kHz). Leftover samples wait for the next `append`.
public struct PCMChunker: Sendable {
    public static let defaultChunkMilliseconds = 40

    public let sampleRate: Int
    public let chunkMilliseconds: Int
    public let samplesPerChunk: Int
    private var pending: [Int16] = []

    public init(sampleRate: Int, chunkMilliseconds: Int = PCMChunker.defaultChunkMilliseconds) {
        self.sampleRate = max(1, sampleRate)
        self.chunkMilliseconds = max(1, chunkMilliseconds)
        self.samplesPerChunk = max(1, self.sampleRate * self.chunkMilliseconds / 1000)
        pending.reserveCapacity(samplesPerChunk * 2)
    }

    public var pendingSampleCount: Int { pending.count }

    /// Adds samples and returns every complete chunk as little-endian Int16 bytes.
    public mutating func append(_ samples: [Int16]) -> [Data] {
        guard !samples.isEmpty else { return [] }
        pending.append(contentsOf: samples)
        var chunks: [Data] = []
        var start = 0
        while pending.count - start >= samplesPerChunk {
            chunks.append(PCMChunker.littleEndianData(pending[start..<(start + samplesPerChunk)]))
            start += samplesPerChunk
        }
        if start > 0 { pending.removeFirst(start) }
        return chunks
    }

    /// Emits the partial tail (zero-padded to a full chunk by default) at end of stream.
    public mutating func flush(padToFullChunk: Bool = true) -> Data? {
        guard !pending.isEmpty else { return nil }
        if padToFullChunk, pending.count < samplesPerChunk {
            pending.append(contentsOf: [Int16](repeating: 0, count: samplesPerChunk - pending.count))
        }
        let data = PCMChunker.littleEndianData(pending[...])
        pending.removeAll(keepingCapacity: true)
        return data
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: true)
    }

    public static func littleEndianData(_ samples: ArraySlice<Int16>) -> Data {
        var data = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let le = sample.littleEndian
            data.append(UInt8(truncatingIfNeeded: le))
            data.append(UInt8(truncatingIfNeeded: le >> 8))
        }
        return data
    }

    public static func int16Samples(fromLittleEndian data: Data) -> [Int16] {
        let count = data.count / 2
        var out = [Int16](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                out[i] = Int16(bitPattern: UInt16(raw[2 * i]) | (UInt16(raw[2 * i + 1]) << 8))
            }
        }
        return out
    }
}

/// Converts any hardware tap format (any rate, any channel count, Float32 / Int16 / Int32, interleaved or not)
/// into mono Int16 PCM at 16 kHz or 24 kHz, and optionally frames it into fixed 40 ms chunks.
/// Thread-safe: it can be driven straight from the `AVAudioEngine` tap callback.
public final class PCMResampler: @unchecked Sendable {
    public let target: PCMTargetFormat

    private let lock = NSLock()
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterSourceRate: Double = 0
    private var chunker: PCMChunker

    public init?(target: PCMTargetFormat, chunkMilliseconds: Int = PCMChunker.defaultChunkMilliseconds) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: target.sampleRate,
            channels: 1,
            interleaved: true
        ) else { return nil }
        self.target = target
        self.outputFormat = format
        self.chunker = PCMChunker(sampleRate: Int(target.sampleRate), chunkMilliseconds: chunkMilliseconds)
    }

    /// Resamples one tap buffer to mono Int16 at the target rate.
    public func resample(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        return resampleLocked(buffer)
    }

    /// Resamples and returns the complete fixed-size chunks that are now available.
    public func process(_ buffer: AVAudioPCMBuffer) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return chunker.append(resampleLocked(buffer))
    }

    /// Emits the zero-padded partial chunk left in the framer (end of stream).
    public func flush() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return chunker.flush()
    }

    public func reset() {
        lock.lock()
        converter = nil
        converterSourceRate = 0
        chunker.reset()
        lock.unlock()
    }

    private func resampleLocked(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let sourceRate = buffer.format.sampleRate
        let mono = PCMResampler.monoSamples(from: buffer)
        guard !mono.isEmpty, sourceRate > 0 else { return [] }

        if abs(sourceRate - target.sampleRate) < 0.5 {
            return mono.map(PCMResampler.int16(fromFloat:))
        }
        if converter == nil || abs(converterSourceRate - sourceRate) > 0.5 {
            guard let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sourceRate,
                channels: 1,
                interleaved: false
            ), let made = AVAudioConverter(from: monoFormat, to: outputFormat) else { return [] }
            converter = made
            converterSourceRate = sourceRate
        }
        guard let converter,
              let source = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(mono.count)),
              let sourceData = source.floatChannelData else { return [] }
        source.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { sourceData[0].update(from: $0.baseAddress!, count: mono.count) }

        let ratio = target.sampleRate / sourceRate
        let capacity = AVAudioFrameCount(Double(mono.count) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, let channels = out.int16ChannelData, out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channels[0], count: Int(out.frameLength)))
    }

    static func int16(fromFloat value: Float) -> Int16 {
        let scaled = (value * 32767.0).rounded()
        return Int16(max(-32768.0, min(32767.0, scaled)))
    }

    /// Mixes any tap buffer down to one Float channel in -1...1. Channels that are essentially dead (more than
    /// 20 dB below the loudest) are ignored, so a mic on input 1 of a multi-channel interface is not attenuated.
    static func monoSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return [] }
        let interleaved = buffer.format.isInterleaved
        let stride = buffer.stride

        func read(_ sample: (_ plane: Int, _ index: Int) -> Float) -> [Float] {
            func at(_ channel: Int, _ frame: Int) -> Float {
                interleaved ? sample(0, frame * stride + channel) : sample(channel, frame * stride)
            }
            if channels == 1 { return (0..<frames).map { at(0, $0) } }
            var energy = [Double](repeating: 0, count: channels)
            for c in 0..<channels {
                var sum = 0.0
                for i in 0..<frames {
                    let v = Double(at(c, i))
                    sum += v * v
                }
                energy[c] = sum
            }
            let loudest = energy.max() ?? 0
            let active = (0..<channels).filter { energy[$0] >= loudest * 0.01 }
            let live = active.isEmpty ? Array(0..<channels) : active
            let scale = 1.0 / Float(live.count)
            return (0..<frames).map { i in live.reduce(Float(0)) { $0 + at($1, i) } * scale }
        }

        if let data = buffer.floatChannelData {
            return read { data[$0][$1] }
        }
        if let data = buffer.int16ChannelData {
            return read { Float(data[$0][$1]) / 32768.0 }
        }
        if let data = buffer.int32ChannelData {
            return read { Float(data[$0][$1]) / 2_147_483_648.0 }
        }
        return []
    }
}

// MARK: - Speech onset gate

/// Pure 90 ms onset gate for local barge-in: fires exactly once per utterance, only after voiced audio has lasted
/// `onsetSeconds`, so a cough or key click never interrupts the assistant. It re-arms after `releaseSeconds` of silence.
public struct SpeechOnsetGate: Sendable {
    public static let defaultOnsetSeconds: TimeInterval = 0.09
    public static let defaultReleaseSeconds: TimeInterval = 0.65

    public let onsetSeconds: TimeInterval
    public let releaseSeconds: TimeInterval
    private var voicedRun: TimeInterval = 0
    private var silenceRun: TimeInterval = 0
    private var latched = false

    public init(
        onsetSeconds: TimeInterval = SpeechOnsetGate.defaultOnsetSeconds,
        releaseSeconds: TimeInterval = SpeechOnsetGate.defaultReleaseSeconds
    ) {
        self.onsetSeconds = onsetSeconds
        self.releaseSeconds = releaseSeconds
    }

    public var isLatched: Bool { latched }

    /// Returns `true` on the single frame where speech onset is confirmed.
    public mutating func process(voiced: Bool, dt: TimeInterval) -> Bool {
        if voiced {
            silenceRun = 0
            guard !latched else { return false }
            voicedRun += max(0, dt)
            if voicedRun + 1e-9 >= onsetSeconds {
                latched = true
                return true
            }
            return false
        }
        voicedRun = 0
        silenceRun += max(0, dt)
        if latched && silenceRun + 1e-9 >= releaseSeconds { latched = false }
        return false
    }

    public mutating func reset() {
        voicedRun = 0
        silenceRun = 0
        latched = false
    }
}

// MARK: - Microphone stall watch

/// Watches tap-callback timestamps. If the engine claims to be running but no audio buffer has arrived for
/// `stallThreshold` (2.5 s by default), `onStall` fires once so the owner can rebuild the tap. The watch re-arms as
/// soon as audio flows again (or `rearm()` is called after a recovery attempt).
public final class MicrophoneAudioWatch: @unchecked Sendable {
    public static let defaultStallThreshold: TimeInterval = 2.5

    public let stallThreshold: TimeInterval
    private let pollInterval: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let queue = DispatchQueue(label: "dev.oxearth.voice.micwatch", qos: .utility)
    private let lock = NSLock()
    private var lastBufferAt: TimeInterval
    private var armed = false
    private var stallReported = false
    private var engineRunning: (@Sendable () -> Bool)?
    private var timer: DispatchSourceTimer?
    private var stallHandler: (@Sendable (_ silentFor: TimeInterval) -> Void)?

    public init(
        stallThreshold: TimeInterval = MicrophoneAudioWatch.defaultStallThreshold,
        pollInterval: TimeInterval = 0.5,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.stallThreshold = stallThreshold
        self.pollInterval = max(0.05, pollInterval)
        self.clock = clock
        self.lastBufferAt = clock()
    }

    deinit {
        timer?.cancel()
    }

    public func setStallHandler(_ handler: (@Sendable (_ silentFor: TimeInterval) -> Void)?) {
        lock.lock()
        stallHandler = handler
        lock.unlock()
    }

    /// Starts watching. `engineClaimsRunning` is polled on a background queue.
    public func arm(engineClaimsRunning: @escaping @Sendable () -> Bool) {
        lock.lock()
        engineRunning = engineClaimsRunning
        lastBufferAt = clock()
        armed = true
        stallReported = false
        let needsTimer = timer == nil
        lock.unlock()
        guard needsTimer else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in
            self?.poll()
        }
        lock.lock()
        timer = source
        lock.unlock()
        source.resume()
    }

    /// Call from the tap callback for every buffer.
    public func noteBuffer() {
        let now = clock()
        lock.lock()
        lastBufferAt = now
        stallReported = false
        lock.unlock()
    }

    /// Gives a freshly rebuilt tap a full window before the next stall can be reported.
    public func rearm() {
        let now = clock()
        lock.lock()
        lastBufferAt = now
        stallReported = false
        lock.unlock()
    }

    public func disarm() {
        lock.lock()
        armed = false
        engineRunning = nil
        let source = timer
        timer = nil
        lock.unlock()
        source?.cancel()
    }

    /// One evaluation step (also what the timer runs). Returns `true` when a stall was just reported.
    @discardableResult
    public func evaluate(now: TimeInterval, engineClaimsRunning: Bool) -> Bool {
        lock.lock()
        guard armed else {
            lock.unlock()
            return false
        }
        guard engineClaimsRunning else {
            // A stopped engine is not a stall; start a fresh window for whenever it runs again.
            lastBufferAt = now
            stallReported = false
            lock.unlock()
            return false
        }
        let silentFor = now - lastBufferAt
        guard silentFor >= stallThreshold, !stallReported else {
            lock.unlock()
            return false
        }
        stallReported = true
        let handler = stallHandler
        lock.unlock()
        handler?(silentFor)
        return true
    }

    private func poll() {
        lock.lock()
        let running = engineRunning
        lock.unlock()
        guard let running else { return }
        evaluate(now: clock(), engineClaimsRunning: running())
    }
}
