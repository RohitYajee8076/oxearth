import AppKit
import AVFoundation
import Foundation
import Speech

/// Pure adaptive energy voice-activity detector (unit-testable, no audio framework needed).
///
/// Takes raw chunk loudness in dBFS and the chunk duration. A chunk is voiced when it is louder than
/// `max(-45 dBFS, noiseFloor + 12 dB)`. The noise floor is an EMA that only adapts on non-voiced chunks.
/// **Noise escape:** a constant hum (fan, AC) that stays inside a 6 dB band, sits at least 10 dB under the
/// speech peak, and lasts 0.75 s is promoted into the noise floor and reported as `.ended`,
/// so steady background noise can never hold the voice session open.
public struct EnergyVADState: Sendable {
    public enum Event: Equatable, Sendable {
        case speech
        case silence(duration: TimeInterval)
        case ended
    }

    public static let defaultNoiseFloorDb: Double = -55.0
    public static let absoluteVoicedFloorDb: Double = -45.0
    public static let voicedMarginDb: Double = 12.0
    public static let noiseFloorSmoothing: Double = 0.05
    public static let noiseEscapeSeconds: TimeInterval = 0.75
    public static let noiseEscapeBandDb: Double = 6.0
    public static let noiseEscapeBelowPeakDb: Double = 10.0
    private static let silentDb: Double = -120.0
    private static let peakHoldSeconds: TimeInterval = 0.3

    public private(set) var noiseFloorDb: Double
    public private(set) var peakDb: Double = EnergyVADState.silentDb
    public private(set) var silenceDuration: TimeInterval = 0
    private var steadyLoDb: Double = 0
    private var steadyHiDb: Double = 0
    private var steadyDuration: TimeInterval = 0

    public init(noiseFloorDb: Double = EnergyVADState.defaultNoiseFloorDb) {
        self.noiseFloorDb = noiseFloorDb
    }

    /// Loudness a chunk must exceed to count as voiced speech.
    public var voicedThresholdDb: Double {
        max(EnergyVADState.absoluteVoicedFloorDb, noiseFloorDb + EnergyVADState.voicedMarginDb)
    }

    public mutating func process(rmsDb: Double, dt: TimeInterval) -> Event {
        let db = rmsDb.isFinite ? rmsDb : EnergyVADState.silentDb
        let step = max(0, dt)

        guard db > voicedThresholdDb else {
            noiseFloorDb = (1.0 - EnergyVADState.noiseFloorSmoothing) * noiseFloorDb
                + EnergyVADState.noiseFloorSmoothing * db
            steadyDuration = 0
            silenceDuration += step
            if silenceDuration >= EnergyVADState.peakHoldSeconds {
                peakDb = EnergyVADState.silentDb
            }
            return .silence(duration: silenceDuration)
        }

        silenceDuration = 0
        peakDb = max(peakDb, db)

        if steadyDuration == 0 {
            steadyLoDb = db
            steadyHiDb = db
        } else {
            steadyLoDb = min(steadyLoDb, db)
            steadyHiDb = max(steadyHiDb, db)
            if steadyHiDb - steadyLoDb > EnergyVADState.noiseEscapeBandDb {
                steadyLoDb = db
                steadyHiDb = db
                steadyDuration = 0
            }
        }
        steadyDuration += step

        if steadyDuration >= EnergyVADState.noiseEscapeSeconds,
           peakDb - steadyHiDb >= EnergyVADState.noiseEscapeBelowPeakDb {
            noiseFloorDb = max(noiseFloorDb, steadyHiDb)
            silenceDuration = steadyDuration
            steadyDuration = 0
            peakDb = EnergyVADState.silentDb
            return .ended
        }
        return .speech
    }
}

/// How the user talks to OxEarth.
public enum VoiceInteractionMode: String, CaseIterable, Sendable {
    /// Hold to talk: dictation stays open (no silence timeout, no duration cap) until `endPushToTalk()`.
    case pushToTalk
    /// Toggle or "Hey Earth": audio-driven endpointing submits when the speaker is really finished.
    case handsFree
    /// Full duplex: live 24 kHz PCM streams to a realtime model, and local speech onset silences the assistant at once.
    case liveDuplex

    public static let defaultsKey = "oxearth.voice.interactionMode"

    public static var persisted: VoiceInteractionMode {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(VoiceInteractionMode.init(rawValue:)) ?? .handsFree
    }
}

/// User-tunable hands-free pause budget (persisted in `UserDefaults`).
public struct PauseBudget: Equatable, Sendable {
    public static let completeKey = "oxearth.voice.pause.complete"
    public static let midClauseKey = "oxearth.voice.pause.midClause"
    public static let softCeilingKey = "oxearth.voice.pause.softCeiling"
    public static let transcriptIdleKey = "oxearth.voice.pause.transcriptIdle"

    /// Quiet needed after a finished sentence before submitting.
    public var completeSeconds: TimeInterval
    /// Quiet needed after a dangling clause ("open chrome and ...").
    public var midClauseSeconds: TimeInterval
    /// Soft utterance ceiling. It only submits once speech energy has stopped, so it extends while talking.
    public var softCeilingSeconds: TimeInterval
    /// Loud-room fallback: no new word for this long while the mic is still hot.
    public var transcriptIdleSeconds: TimeInterval
    /// Quiet needed before the soft ceiling may submit.
    public var softCeilingQuietSeconds: TimeInterval

    public init(
        completeSeconds: TimeInterval = 1.6,
        midClauseSeconds: TimeInterval = 2.6,
        softCeilingSeconds: TimeInterval = 45.0,
        transcriptIdleSeconds: TimeInterval = 4.5,
        softCeilingQuietSeconds: TimeInterval = 0.6
    ) {
        self.completeSeconds = completeSeconds
        self.midClauseSeconds = midClauseSeconds
        self.softCeilingSeconds = softCeilingSeconds
        self.transcriptIdleSeconds = transcriptIdleSeconds
        self.softCeilingQuietSeconds = softCeilingQuietSeconds
    }

    /// Keeps every value in a range that can neither cut people off nor hang forever.
    public func clamped() -> PauseBudget {
        let complete = min(6.0, max(0.6, completeSeconds))
        let mid = min(12.0, max(complete, midClauseSeconds))
        return PauseBudget(
            completeSeconds: complete,
            midClauseSeconds: mid,
            softCeilingSeconds: min(180.0, max(15.0, softCeilingSeconds)),
            transcriptIdleSeconds: min(30.0, max(2.5, transcriptIdleSeconds)),
            softCeilingQuietSeconds: min(3.0, max(0.2, softCeilingQuietSeconds))
        )
    }

    public static func load(from defaults: UserDefaults = .standard) -> PauseBudget {
        let base = PauseBudget()
        func value(_ key: String, _ fallback: TimeInterval) -> TimeInterval {
            (defaults.object(forKey: key) as? Double) ?? fallback
        }
        return PauseBudget(
            completeSeconds: value(completeKey, base.completeSeconds),
            midClauseSeconds: value(midClauseKey, base.midClauseSeconds),
            softCeilingSeconds: value(softCeilingKey, base.softCeilingSeconds),
            transcriptIdleSeconds: value(transcriptIdleKey, base.transcriptIdleSeconds)
        ).clamped()
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(completeSeconds, forKey: PauseBudget.completeKey)
        defaults.set(midClauseSeconds, forKey: PauseBudget.midClauseKey)
        defaults.set(softCeilingSeconds, forKey: PauseBudget.softCeilingKey)
        defaults.set(transcriptIdleSeconds, forKey: PauseBudget.transcriptIdleKey)
    }
}

public enum EndpointReason: String, Sendable {
    /// The mic has been quiet for the pause budget.
    case pauseBudget
    /// The soft ceiling passed and speech energy has stopped.
    case softCeiling
    /// Loud room: the mic never went quiet but no new word arrived for the idle ceiling.
    case transcriptIdle
}

public struct EndpointDecision: Equatable, Sendable {
    public let shouldSubmit: Bool
    public let reason: EndpointReason?
    /// The pause budget that applied to the current transcript (already scaled by patience).
    public let budgetSeconds: TimeInterval
    /// 0...1 countdown for the visual ring.
    public let progress: Double
}

/// Audio-thread router shared by "Hey Earth" standby, dictation and live duplex. It owns the 10-buffer PCM pre-roll
/// ring and the local `EnergyVADState`, so the single running `AVAudioEngine` tap can swap recognition requests in
/// place with zero blackout and standby only feeds the recognizer while someone is actually making sound.
final class VoiceAudioPipeline: @unchecked Sendable {
    enum Mode: Sendable {
        case idle, standby, dictating, live
    }

    struct Tick: Sendable {
        let mode: Mode
        let generation: UInt64
        let rmsDb: Double
        let event: EnergyVADState.Event
        /// True exactly once per utterance, after 90 ms of continuous voiced audio.
        let onset: Bool
    }

    private struct PreRollEntry {
        let buffer: AVAudioPCMBuffer
        let seconds: TimeInterval
    }

    static let maxPreRollBuffers = 10
    static let maxPreRollSeconds: TimeInterval = 0.45
    static let standbyHangoverSeconds: TimeInterval = 1.5

    private let lock = NSLock()
    private var mode: Mode = .idle
    private var generation: UInt64 = 0
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var vad = EnergyVADState()
    private var ring: [PreRollEntry] = []
    private var ringSeconds: TimeInterval = 0
    private var gateOpen = false
    private var onsetGate = SpeechOnsetGate()
    private var liveResampler: PCMResampler?
    private var liveSink: (@Sendable (Data) -> Void)?
    private var onsetHandler: (@Sendable () -> Void)?
    private var echoGuardDb: (@Sendable () -> Double)?

    /// Extra dB the onset gate demands while the assistant's own voice is playing (speaker leakage).
    static let echoGuardPlayingDb: Double = 8.0

    var isStandbyGateOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mode == .standby && gateOpen
    }

    func resetCapture() {
        lock.lock()
        vad = EnergyVADState()
        onsetGate.reset()
        ring.removeAll()
        ringSeconds = 0
        gateOpen = false
        lock.unlock()
    }

    func setIdle() {
        lock.lock()
        mode = .idle
        request = nil
        gateOpen = false
        liveResampler = nil
        liveSink = nil
        onsetHandler = nil
        echoGuardDb = nil
        lock.unlock()
    }

    /// Stops appending to the current request (after `endAudio()`) without leaving the current mode.
    func detachRequest() {
        lock.lock()
        request = nil
        lock.unlock()
    }

    func activateStandby(request newRequest: SFSpeechAudioBufferRecognitionRequest) {
        lock.lock()
        mode = .standby
        request = newRequest
        gateOpen = false
        liveResampler = nil
        liveSink = nil
        onsetHandler = nil
        lock.unlock()
    }

    /// Switches to live duplex: 24 kHz Int16 chunks go to `sink`; `onset` runs ON THE AUDIO THREAD the instant local
    /// speech onset is confirmed (so the assistant's voice can be cut with no main-thread hop).
    func activateLive(
        resampler: PCMResampler,
        generation gen: UInt64,
        sink: @escaping @Sendable (Data) -> Void,
        onset: @escaping @Sendable () -> Void,
        echoGuard: @escaping @Sendable () -> Double
    ) {
        lock.lock()
        mode = .live
        generation = gen
        request = nil
        gateOpen = false
        liveResampler = resampler
        liveSink = sink
        onsetHandler = onset
        echoGuardDb = echoGuard
        onsetGate.reset()
        lock.unlock()
    }

    /// Swaps live audio onto `newRequest`. When `replayPreRoll` is set, the last ~400 ms of PCM is replayed first
    /// (under the same lock, so ordering is exact) so nothing spoken right after "Hey Earth" is lost.
    func activateDictation(request newRequest: SFSpeechAudioBufferRecognitionRequest, generation gen: UInt64, replayPreRoll: Bool) {
        lock.lock()
        if replayPreRoll {
            for entry in ring {
                newRequest.append(entry.buffer)
            }
        }
        mode = .dictating
        generation = gen
        request = newRequest
        gateOpen = false
        liveResampler = nil
        liveSink = nil
        onsetHandler = nil
        lock.unlock()
    }

    /// `buffer` is the converted 16 kHz mono buffer; `raw` is the untouched hardware buffer (live duplex resamples
    /// from it so audio is only rate-converted once).
    func ingest(_ buffer: AVAudioPCMBuffer, raw: AVAudioPCMBuffer? = nil) -> Tick {
        let seconds = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)
        let db = VoiceEngine.computeRMSdBFS(buffer)

        lock.lock()
        let event = vad.process(rmsDb: db, dt: seconds)
        var onset = false
        var firedOnset: (@Sendable () -> Void)?

        switch mode {
        case .idle:
            break
        case .dictating:
            request?.append(buffer)
        case .live:
            let guardDb = echoGuardDb?() ?? 0
            let voiced = db > vad.voicedThresholdDb + guardDb
            if case .ended = event { onsetGate.reset() }
            onset = onsetGate.process(voiced: voiced, dt: seconds)
            if onset { firedOnset = onsetHandler }
            if let raw, let resampler = liveResampler, let sink = liveSink {
                for chunk in resampler.process(raw) {
                    sink(chunk)
                }
            }
        case .standby:
            if let req = request {
                switch event {
                case .speech:
                    if !gateOpen {
                        gateOpen = true
                        for entry in ring {
                            req.append(entry.buffer)
                        }
                    }
                    req.append(buffer)
                case .silence(let duration):
                    if gateOpen {
                        if duration <= VoiceAudioPipeline.standbyHangoverSeconds {
                            req.append(buffer)
                        } else {
                            gateOpen = false
                        }
                    }
                case .ended:
                    gateOpen = false
                }
            }
        }

        ring.append(PreRollEntry(buffer: buffer, seconds: seconds))
        ringSeconds += seconds
        while ring.count > VoiceAudioPipeline.maxPreRollBuffers || ringSeconds > VoiceAudioPipeline.maxPreRollSeconds {
            guard !ring.isEmpty else { break }
            ringSeconds -= ring.removeFirst().seconds
        }
        let tick = Tick(mode: mode, generation: generation, rmsDb: db, event: event, onset: onset)
        lock.unlock()
        firedOnset?()
        return tick
    }

    /// Converts a hardware tap buffer into an owned canonical 16 kHz mono Float32 buffer (safe to keep in the ring).
    static func convert(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter?, target: AVAudioFormat?) -> AVAudioPCMBuffer {
        if let conv = converter, let dstFmt = target,
           conv.inputFormat == buffer.format,
           (buffer.format.sampleRate != dstFmt.sampleRate || buffer.format.channelCount != dstFmt.channelCount) {
            let ratio = dstFmt.sampleRate / max(1.0, buffer.format.sampleRate)
            let dstCapacity = max(256, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
            if let outBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: dstCapacity) {
                var consumed = false
                var convErr: NSError?
                let status = conv.convert(to: outBuf, error: &convErr) { _, outStatus in
                    if consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if status != .error, convErr == nil, outBuf.frameLength > 0 {
                    return outBuf
                }
            }
        }
        return copy(of: buffer) ?? buffer
    }

    private static func copy(of source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength),
              let srcData = source.floatChannelData,
              let dstData = dst.floatChannelData else { return nil }
        dst.frameLength = source.frameLength
        let bytes = Int(source.frameLength) * MemoryLayout<Float>.size
        for channel in 0..<Int(source.format.channelCount) {
            memcpy(dstData[channel], srcData[channel], bytes)
        }
        return dst
    }
}

/// Thread-safe bridge from the audio thread to the host's live-PCM callbacks. Handlers run on a private serial queue,
/// never on the audio thread, so a slow consumer cannot glitch the tap.
final class LiveAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dev.oxearth.voice.live-pcm", qos: .userInteractive)
    private var chunkHandler: ((Data) -> Void)?

    func setChunkHandler(_ handler: ((Data) -> Void)?) {
        lock.lock()
        chunkHandler = handler
        lock.unlock()
    }

    func emit(_ chunk: Data) {
        lock.lock()
        let handler = chunkHandler
        lock.unlock()
        guard let handler else { return }
        queue.async { handler(chunk) }
    }
}

/// On-device macOS Speech Engine with one persistent 48 kHz / multi-channel `AVAudioEngine` tap, audio-driven
/// endpointing (adaptive energy VAD + clause-aware pause budget), three explicit interaction modes
/// (push-to-talk, hands-free "Hey Earth", live duplex) and a zero-blackout strict on-device wake word.
@MainActor
public final class VoiceEngine: ObservableObject {
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var isStarting: Bool = false
    @Published public private(set) var isWakeListening: Bool = false
    @Published public private(set) var wakeWordEnabled: Bool = false
    @Published public private(set) var transcript: String = ""
    @Published public private(set) var micLevel: Double = 0.0
    @Published public private(set) var errorText: String?
    /// 0...1 countdown to the hands-free auto-submit: 0 while speaking, 1 right before submit. Drives a visual ring.
    @Published public private(set) var endpointProgress: Double = 0.0
    /// `true` for a few seconds after a hands-free auto-submit; `undoLastAutoSubmit()` reopens the mic.
    @Published public private(set) var canUndoAutoSubmit: Bool = false
    @Published public private(set) var interactionMode: VoiceInteractionMode = VoiceInteractionMode.persisted
    @Published public private(set) var pauseBudget: PauseBudget = PauseBudget.load()
    @Published public private(set) var availableInputDevices: [AudioInputDevice] = []
    @Published public private(set) var selectedInputDeviceUID: String? = AudioPipeline.selectedInputDeviceUID

    public var errorMessage: String? { errorText }
    /// Alias for `isWakeListening`: the on-device "Hey Earth" standby is running.
    public var isWakeWordActive: Bool { isWakeListening }

    public var onMicLevel: ((Double) -> Void)?
    /// Fired when the exact wake phrase "Hey Earth" is detected on-device. By then the engine has ALREADY switched
    /// in place into dictation on the same running audio tap (no second `start` call is needed).
    /// Passes any words spoken immediately after "Hey Earth" (empty string if user paused after saying "Hey Earth").
    public var onWakeWordDetected: ((_ trailingCommand: String) -> Void)?
    /// Receives the final transcript of a dictation that began from the "Hey Earth" wake word.
    public var onDictationFinal: ((String) -> Void)?
    /// Returns `true` when OxEarth is actively running a task so bare "stop" in wake standby aborts immediately.
    public var hasActiveTask: (() -> Bool)?
    /// Fired immediately when the user says "stop" / "stop here" / "cancel" mid-run (with or without "Hey Earth").
    public var onUrgentStop: ((_ reason: String) -> Void)?
    /// Live duplex: fixed 40 ms chunks of 24 kHz mono Int16 little-endian PCM (960 samples / 1920 bytes each),
    /// delivered on a private serial queue (not the main thread).
    public var onLivePCMChunk: ((Data) -> Void)? {
        didSet { liveSink.setChunkHandler(onLivePCMChunk) }
    }
    /// Live duplex: local speech onset was confirmed (the assistant's voice has already been stopped).
    public var onBargeIn: (() -> Void)?
    /// Fired when `undoLastAutoSubmit()` takes back an auto-submit, so the host can cancel the command it started.
    public var onAutoSubmitUndone: ((String) -> Void)?
    /// Voice that `.liveDuplex` silences on speech onset (and that push-to-talk silences on key-down).
    public var speechSynthesizer: SpeechSynthesizer = SpeechSynthesizer.shared

    private enum Phase {
        case idle, wakeStandby, dictating, live
    }

    /// Who decides when a dictation ends.
    private enum DictationPolicy {
        /// Audio-driven endpointing submits.
        case audioDriven
        /// Only `endPushToTalk()` ends it: no silence timeout, no duration cap.
        case pushToTalk
    }

    private struct SubmittedUtterance {
        let text: String
        let at: TimeInterval
        let onFinal: (String) -> Void
    }

    private let audioEngine = AVAudioEngine()
    private let pipeline = VoiceAudioPipeline()
    private let liveSink = LiveAudioSink()
    private let micWatch = MicrophoneAudioWatch()
    private var phase: Phase = .idle
    private var policy: DictationPolicy = .audioDriven
    private var tapInstalled: Bool = false
    private var audioStartError: String?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer?
    @Published public private(set) var activeLocaleIdentifier: String = "en-US"
    private var sessionGeneration: UInt64 = 0
    private var silenceTask: Task<Void, Never>?
    private var wakeRotateTask: Task<Void, Never>?
    private var wakeResumeTask: Task<Void, Never>?
    private var pttFinalizeTask: Task<Void, Never>?
    private var undoTask: Task<Void, Never>?
    private var lastSpeechEnergyAt: TimeInterval = 0
    private var lastNewWordAt: TimeInterval = 0
    private var dictationStartedAt: TimeInterval = 0
    private var lastNormalizedTranscript: String = ""
    private var wakePrefixCarry: String = ""
    private var dictationFromWake: Bool = false
    private var activeOnFinal: ((String) -> Void)?
    private var pttFinalizing: Bool = false
    private var patience: Double = 1.0
    private var recognitionEndTimes: [TimeInterval] = []
    private var recognitionToken: UInt64 = 0
    private var lastAutoSubmit: SubmittedUtterance?
    private var wakeResumeFailures: Int = 0
    private var micStallTimes: [TimeInterval] = []

    /// Base delay of the wake-resume backoff (doubles per consecutive failure, up to `wakeResumeMaxDelay`).
    public var wakeResumeBaseDelay: TimeInterval = VoiceEngine.storedSeconds(VoiceEngine.wakeResumeBaseDefaultsKey, fallback: 1.5)
    public var wakeResumeMaxDelay: TimeInterval = VoiceEngine.storedSeconds(VoiceEngine.wakeResumeMaxDefaultsKey, fallback: 30.0)
    /// How long after an auto-submit `undoLastAutoSubmit()` still works.
    public var undoGraceSeconds: TimeInterval = 8.0
    /// A dictation that never heard a word is closed after this long (hands-free only; push-to-talk never times out).
    public var emptyIdleTimeoutSeconds: TimeInterval = 10.0

    /// Quiet (after a finished sentence) before a hands-free dictation submits. Persisted.
    public var silenceEndpointSeconds: TimeInterval {
        get { pauseBudget.completeSeconds }
        set {
            var next = pauseBudget
            next.completeSeconds = newValue
            setPauseBudget(next)
        }
    }
    /// Quiet when the sentence ends on a dangling connector ("and", "then", "open", ...). Persisted.
    public var incompleteClauseEndpointSeconds: TimeInterval {
        get { pauseBudget.midClauseSeconds }
        set {
            var next = pauseBudget
            next.midClauseSeconds = newValue
            setPauseBudget(next)
        }
    }
    /// Loud-room fallback only: submit this long after the last new word if the mic NEVER went quiet. Persisted.
    public var maxSilenceAfterLastWordSeconds: TimeInterval {
        get { pauseBudget.transcriptIdleSeconds }
        set {
            var next = pauseBudget
            next.transcriptIdleSeconds = newValue
            setPauseBudget(next)
        }
    }
    /// Soft utterance ceiling: it only submits once speech energy has stopped, so it extends while talking. Persisted.
    public var maxUtteranceSeconds: TimeInterval {
        get { pauseBudget.softCeilingSeconds }
        set {
            var next = pauseBudget
            next.softCeilingSeconds = newValue
            setPauseBudget(next)
        }
    }

    nonisolated public static let localeOverrideDefaultsKey = "oxearth.voice.locale"
    nonisolated public static let allowCloudSpeechDefaultsKey = "oxearth.voice.allowCloud"
    nonisolated public static let wakeWordDefaultsKey = "oxearth.voice.wakeWordEnabled"
    nonisolated public static let wakeResumeBaseDefaultsKey = "oxearth.voice.wakeResumeBaseSeconds"
    nonisolated public static let wakeResumeMaxDefaultsKey = "oxearth.voice.wakeResumeMaxSeconds"

    nonisolated private static func storedSeconds(_ key: String, fallback: TimeInterval) -> TimeInterval {
        let value = (UserDefaults.standard.object(forKey: key) as? Double) ?? fallback
        return value.isFinite ? max(0.4, value) : fallback
    }

    /// Trailing words that usually mean the user is still mid-sentence and taking a breath.
    nonisolated private static let trailingConnectors: Set<String> = [
        "and", "then", "to", "for", "in", "on", "with", "the", "a", "an", "of",
        "at", "from", "about", "but", "or", "if", "when", "into",
        "open", "search", "type", "find", "check", "tell", "write", "send",
        "click", "go", "watch", "ask", "my", "can",
    ]

    /// Connectors for clause-completeness: the list above plus conjunctions and thinking fillers that are never a
    /// sensible last word of a finished command.
    nonisolated private static let clauseConnectors: Set<String> = trailingConnectors.union([
        "because", "which", "while", "as", "by", "than", "also", "um", "uh", "hmm", "after", "before",
    ])

    /// Domain vocabulary hints to keep wake phrase, technical acronyms & app names crisp across global accents.
    nonisolated public static let defaultContextualHints: [String] = [
        "Hey Earth", "OxEarth", "DSA", "GitHub", "Copilot", "VS Code", "Visual Studio Code",
        "Gemini", "YouTube", "Chrome", "Safari", "Outlook", "Teams", "Microsoft Teams",
        "Reminders", "Calendar", "Notes", "Finder", "System Settings", "Photo Booth",
        "OSF", "PDF", "Preview", "Background", "Drive", "Guide", "Parallel Browser",
    ]

    /// Pure strict wake-phrase matcher (unit-testable): matches ONLY exact "hey earth"
    /// (allowing optional comma/period/space between "hey" and "earth").
    /// Returns the trimmed command spoken after "hey earth" ("" if nothing followed), or `nil` if not matched.
    nonisolated private static let stopPhrases: Set<String> = [
        "stop", "stop here", "stop it", "stop now", "stop that", "stop stop", "stop oxearth",
        "stop earth", "stop working", "stop everything", "cancel", "cancel it", "cancel that",
        "abort", "halt", "freeze", "pause", "never mind", "nevermind",
        "ruko", "ruk jao", "band karo", "रुको", "रुक जाओ", "बंद करो",
        "arrete", "arrête", "stopp", "abbrechen", "para", "pare", "detente", "basta",
        "توقف", "وقف", "قف", "停", "停止", "停下", "やめて", "止めて", "ストップ",
    ]

    /// True when the entire utterance (or the text right after "Hey Earth") is an explicit stop/abort command.
    /// Whole-utterance only so phrases like "stop the timer" stay normal tasks.
    nonisolated public static func isStopPhrase(_ raw: String) -> Bool {
        let stripped = stripWakeRemnant(raw)
        let cleaned = stripped
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return !cleaned.isEmpty && stopPhrases.contains(cleaned)
    }

    nonisolated public static func extractAfterWakePhrase(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"(?i)\bhey[\s,.\-!?]+earth\b[\s,.\-:!?]*(.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, options: [], range: nsRange),
              match.numberOfRanges >= 2,
              let tailRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        return String(trimmed[tailRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pure smart endpoint delay calculator (unit-testable): returns extended wait when the
    /// spoken sentence ends on an incomplete connector word so breaths never trigger early runs.
    nonisolated public static func recommendedSilenceDelay(
        for transcript: String,
        baseSeconds: TimeInterval = 0.95,
        incompleteSeconds: TimeInterval = 1.5
    ) -> TimeInterval {
        let cleaned = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters)
        guard !cleaned.isEmpty else { return baseSeconds }
        let lastWord = cleaned.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
        if trailingConnectors.contains(lastWord) {
            return max(baseSeconds, incompleteSeconds)
        }
        return baseSeconds
    }

    /// A word was last recognized this long ago and the mic has been quiet: how long both must hold before the
    /// transcript counts as settled (the recognizer lags the audio by a few hundred milliseconds).
    nonisolated public static let transcriptSettleSeconds: TimeInterval = 0.8

    /// Pure auto-submit decision (unit-testable). Submits only when:
    /// 1. the MIC has been quiet for `neededSilence` (audio-driven; the transcript merely has to have settled), or
    /// 2. `maxUtterance` (soft ceiling) passed AND speech energy has stopped, so a long speaker is never cut mid-word, or
    /// 3. loud room: the mic never went quiet but no new word arrived for `hardSilenceCeiling` (4.5 s, never shorter than
    ///    `neededSilence + 0.9 s`).
    /// There is deliberately NO wall-clock cutoff while the speaker is still voiced.
    nonisolated public static func shouldAutoSubmit(
        sinceLastNewWord: TimeInterval,
        quietFor: TimeInterval,
        sinceStart: TimeInterval,
        neededSilence: TimeInterval,
        hardSilenceCeiling: TimeInterval = 4.5,
        maxUtterance: TimeInterval = 45.0
    ) -> Bool {
        let needed = max(0, neededSilence)
        if quietFor >= needed && sinceLastNewWord >= min(needed, transcriptSettleSeconds) { return true }
        if sinceStart >= maxUtterance && quietFor >= PauseBudget().softCeilingQuietSeconds { return true }
        return sinceLastNewWord >= max(hardSilenceCeiling, needed + 0.9)
    }

    /// Pure clause-completeness check: terminal punctuation or a non-dangling last word means "finished thought";
    /// a trailing comma/colon/ellipsis or a connector ("and", "then", "open", "um", ...) means "still talking".
    nonisolated public static func isClauseComplete(_ transcript: String) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return true }
        if trimmed.hasSuffix("...") || last == "\u{2026}" { return false }
        if ".?!\u{3002}\u{FF1F}\u{FF01}".contains(last) { return true }
        if ",;:-\u{2013}\u{2014}(\"'".contains(last) { return false }
        let tail = trimmed.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .last
            .map { String($0).trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols)) } ?? ""
        return !clauseConnectors.contains(tail)
    }

    /// Quiet required before submitting `transcript`: `completeSeconds` after a finished sentence, `midClauseSeconds`
    /// after a dangling clause.
    nonisolated public static func pauseBudgetSeconds(for transcript: String, budget: PauseBudget = PauseBudget()) -> TimeInterval {
        isClauseComplete(transcript) ? budget.completeSeconds : budget.midClauseSeconds
    }

    /// Full audio-driven endpoint evaluation (pure, unit-testable): the decision plus the 0...1 countdown progress.
    nonisolated public static func evaluateEndpoint(
        transcript: String,
        sinceLastNewWord: TimeInterval,
        quietFor: TimeInterval,
        sinceStart: TimeInterval,
        budget: PauseBudget = PauseBudget(),
        patience: Double = 1.0
    ) -> EndpointDecision {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let needed = pauseBudgetSeconds(for: text, budget: budget) * max(1.0, patience)
        guard !text.isEmpty else {
            return EndpointDecision(shouldSubmit: false, reason: nil, budgetSeconds: needed, progress: 0)
        }
        let idleCeiling = max(budget.transcriptIdleSeconds, needed + 0.9)
        var progress = needed > 0 ? min(1.0, max(0.0, quietFor / needed)) : 1.0
        if sinceLastNewWord > needed, idleCeiling > needed {
            progress = max(progress, min(1.0, (sinceLastNewWord - needed) / (idleCeiling - needed)))
        }
        var reason: EndpointReason?
        if quietFor >= needed && sinceLastNewWord >= min(needed, transcriptSettleSeconds) {
            reason = .pauseBudget
        } else if sinceStart >= budget.softCeilingSeconds && quietFor >= budget.softCeilingQuietSeconds {
            reason = .softCeiling
        } else if sinceLastNewWord >= idleCeiling {
            reason = .transcriptIdle
        }
        return EndpointDecision(
            shouldSubmit: reason != nil,
            reason: reason,
            budgetSeconds: needed,
            progress: reason != nil ? 1.0 : progress
        )
    }

    /// Exponential wake-resume backoff: `base`, 2x, 4x, ... capped at `maximum`.
    nonisolated public static func wakeResumeDelay(
        failures: Int,
        base: TimeInterval = 1.5,
        maximum: TimeInterval = 30.0
    ) -> TimeInterval {
        let steps = Double(min(max(failures, 0), 10))
        return min(max(maximum, 0.4), max(0.4, base) * pow(2.0, steps))
    }

    /// Lowercased, punctuation-free, whitespace-collapsed transcript used to ignore duplicate Apple Speech formatting callbacks.
    nonisolated public static func normalizedTranscript(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                continue
            } else {
                out.append(" ")
            }
        }
        return String(out).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Merges the words heard by the standby recognizer (`prefix`) with the dictation recognizer's transcript (`spoken`),
    /// which also hears the replayed pre-roll, without ever duplicating the overlapping words.
    nonisolated public static func mergeWakeCarry(prefix: String, spoken: String) -> String {
        let p = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty { return s }
        if s.isEmpty { return p }
        let pWords = p.split(whereSeparator: { $0.isWhitespace })
        let sWords = s.split(whereSeparator: { $0.isWhitespace })
        let pKeys = pWords.map { normalizedTranscript(String($0)) }
        let sKeys = sWords.map { normalizedTranscript(String($0)) }
        if sKeys.count >= pKeys.count, Array(sKeys.prefix(pKeys.count)) == pKeys { return s }
        if pKeys.count >= sKeys.count, Array(pKeys.prefix(sKeys.count)) == sKeys { return p }
        for k in stride(from: min(pKeys.count, sKeys.count), through: 1, by: -1)
        where Array(pKeys.suffix(k)) == Array(sKeys.prefix(k)) {
            return ([p] + sWords.dropFirst(k).map(String.init)).joined(separator: " ")
        }
        return "\(p) \(s)"
    }

    /// Drops a leading "hey earth" / "earth" that the replayed pre-roll can leak into the dictation transcript.
    nonisolated public static func stripWakeRemnant(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard let first = words.first else { return trimmed }
        let firstKey = normalizedTranscript(String(first))
        if firstKey == "hey", words.count >= 2, normalizedTranscript(String(words[1])) == "earth" {
            return words.dropFirst(2).joined(separator: " ")
        }
        if firstKey == "earth" {
            return words.dropFirst().joined(separator: " ")
        }
        return trimmed
    }

    public init(localeIdentifier: String? = nil) {
        let allowCloud = UserDefaults.standard.bool(forKey: VoiceEngine.allowCloudSpeechDefaultsKey)
        let allSupported = SFSpeechRecognizer.supportedLocales()
        // Strictly prefer/filter to on-device-capable locales unless the user explicitly opted into cloud speech!
        let onDeviceLocales = allSupported.filter { loc in
            SFSpeechRecognizer(locale: loc)?.supportsOnDeviceRecognition == true
        }.map(\.identifier)
        let candidatePool = (allowCloud || onDeviceLocales.isEmpty) ? allSupported.map(\.identifier) : onDeviceLocales
        let overrideId = localeIdentifier
            ?? UserDefaults.standard.string(forKey: VoiceEngine.localeOverrideDefaultsKey)
        let resolved = VoiceEngine.resolveBestLocale(
            override: overrideId,
            preferredLanguages: Locale.preferredLanguages,
            currentLocale: Locale.current.identifier,
            supportedLocales: candidatePool
        )
        self.activeLocaleIdentifier = resolved
        self.speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: resolved))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        // Restore persisted "Hey Earth" wake preference (defaults ON when voice permissions are already granted)
        if UserDefaults.standard.object(forKey: VoiceEngine.wakeWordDefaultsKey) != nil {
            self.wakeWordEnabled = UserDefaults.standard.bool(forKey: VoiceEngine.wakeWordDefaultsKey)
        } else {
            self.wakeWordEnabled = VoiceEngine.hasVoicePermissions()
        }
        // A route/format change (headset, sample-rate switch) stops the engine: rebuild the tap, keep recognition running.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAudioConfigurationChange()
            }
        }
        // The engine claims to run but the tap went quiet (device sleep, USB glitch): rebuild the tap automatically.
        micWatch.setStallHandler { [weak self] silentFor in
            Task { @MainActor in
                self?.handleMicStall(silentFor: silentFor)
            }
        }
        // Self-heal "Hey Earth" wake standby after macOS sleep / screen wake.
        for wakeNotif in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: wakeNotif,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.wakeWordEnabled, !self.isListening, !self.isStarting else { return }
                    self.fullTeardown()
                    self.scheduleWakeResumeWithBackoff()
                }
            }
        }
        refreshInputDevices()
    }

    /// Pure global locale resolver (unit-testable): strips ICU `@...` / BCP-47 `-u-...` extensions,
    /// sorts supported locales deterministically (preferring standard 2-subtag `<lang>-<REGION>` over
    /// transliteration/script variants), and resolves each candidate in strict preference order
    /// (`override` -> `preferredLanguages` -> `currentLocale`) via exact -> compact -> language fallback.
    nonisolated public static func resolveBestLocale(
        override: String? = nil,
        preferredLanguages: [String],
        currentLocale: String,
        supportedLocales: [String]
    ) -> String {
        guard !supportedLocales.isEmpty else { return "en-US" }
        func canonical(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let atIdx = s.firstIndex(of: "@") {
                s = String(s[..<atIdx])
            }
            s = s.replacingOccurrences(of: "_", with: "-").lowercased()
            // Strip BCP-47 `-u-...` / `-t-...` extension subtags
            let parts = s.split(separator: "-")
            var cleanParts: [Substring] = []
            for p in parts {
                if p.count == 1 && (p == "u" || p == "t" || p == "x") {
                    break
                }
                cleanParts.append(p)
            }
            return cleanParts.joined(separator: "-")
        }

        // Deterministically sort supported locales: standard 2-part `<lang>-<region>` first, then alphabetical.
        let sortedSupported = supportedLocales.sorted { a, b in
            let ca = canonical(a), cb = canonical(b)
            let pa = ca.split(separator: "-"), pb = cb.split(separator: "-")
            let aStd = pa.count == 2 && pa[1].count == 2
            let bStd = pb.count == 2 && pb[1].count == 2
            if aStd != bStd { return aStd }
            return ca < cb
        }

        var byCanonical: [String: String] = [:]
        var byLang: [String: String] = [:]
        for sup in sortedSupported {
            let c = canonical(sup)
            if byCanonical[c] == nil {
                byCanonical[c] = sup
            }
            if let lang = c.split(separator: "-").first.map(String.init), byLang[lang] == nil {
                byLang[lang] = sup
            }
        }
        if let enUS = byCanonical["en-us"] {
            byLang["en"] = enUS
        }

        var candidates: [String] = []
        if let ov = override?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty {
            candidates.append(ov)
        }
        candidates.append(contentsOf: preferredLanguages)
        candidates.append(currentLocale)

        // Strict preference order: resolve each candidate via exact -> compact (<lang>-<region>) -> language fallback
        for cand in candidates {
            let c = canonical(cand)
            guard !c.isEmpty else { continue }
            if let exact = byCanonical[c] {
                return exact
            }
            let parts = c.split(separator: "-")
            if parts.count >= 3, let first = parts.first, let last = parts.last {
                let compact = "\(first)-\(last)"
                if let hit = byCanonical[compact] {
                    return hit
                }
            }
            if let lang = parts.first.map(String.init), let hit = byLang[lang] {
                return hit
            }
        }
        return byCanonical["en-us"] ?? sortedSupported[0]
    }

    public static func hasMicrophonePermission() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static func hasSpeechPermission() -> Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    public static func hasVoicePermissions() -> Bool {
        hasMicrophonePermission() && hasSpeechPermission()
    }

    public static func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    public static func requestVoicePermissions(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { micGranted in
            SFSpeechRecognizer.requestAuthorization { speechStatus in
                DispatchQueue.main.async {
                    completion(micGranted && speechStatus == .authorized)
                }
            }
        }
    }

    public func clearError() {
        errorText = nil
    }

    public func toggle(onFinal: @escaping (String) -> Void) {
        if isListening || isStarting {
            stop(onFinal: onFinal)
        } else {
            start(onFinal: onFinal)
        }
    }

    // MARK: - Modes, tuning and devices

    /// Switches between push-to-talk, hands-free and live duplex. Any running session is ended first (nothing is
    /// submitted); "Hey Earth" standby only runs in hands-free mode.
    public func setInteractionMode(_ mode: VoiceInteractionMode) {
        guard mode != interactionMode else { return }
        if phase != .idle || isStarting {
            sessionGeneration &+= 1
            transcript = ""
            wakePrefixCarry = ""
            fullTeardown()
        }
        interactionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: VoiceInteractionMode.defaultsKey)
        if mode != .liveDuplex {
            startWakeStandbyIfEnabled()
        }
    }

    /// Updates (and persists) the hands-free pause budget; values are clamped to a safe range.
    public func setPauseBudget(_ budget: PauseBudget) {
        let next = budget.clamped()
        guard next != pauseBudget else { return }
        pauseBudget = next
        next.save()
    }

    public func refreshInputDevices() {
        availableInputDevices = AudioPipeline.enumerateInputDevices()
        selectedInputDeviceUID = AudioPipeline.selectedInputDeviceUID
    }

    /// Chooses the microphone (`nil` follows the system default). A running tap is rebuilt on the new device.
    public func selectInputDevice(uid: String?) {
        AudioPipeline.selectedInputDeviceUID = uid
        refreshInputDevices()
        guard phase != .idle else { return }
        if !rebuildTap() {
            errorText = audioStartError ?? "Couldn't switch microphone."
            sessionGeneration &+= 1
            fullTeardown()
            scheduleWakeResumeWithBackoff()
        }
    }

    /// Hands-free: the user is still thinking. Restarts the countdown and gives the rest of this utterance 1.5x more room.
    public func keepListening() {
        guard phase == .dictating, policy == .audioDriven else { return }
        patience = min(3.0, patience * 1.5)
        let now = ProcessInfo.processInfo.systemUptime
        lastSpeechEnergyAt = now
        lastNewWordAt = now
        setEndpointProgress(0)
    }

    /// Hands-free: takes back an auto-submit made in the last `undoGraceSeconds`. The mic reopens with the submitted
    /// text as the starting point so the user can keep talking; `onAutoSubmitUndone` lets the host cancel its command.
    @discardableResult
    public func undoLastAutoSubmit() -> Bool {
        guard let last = lastAutoSubmit,
              ProcessInfo.processInfo.systemUptime - last.at <= undoGraceSeconds else { return false }
        clearUndo()
        onAutoSubmitUndone?(last.text)
        guard beginDictationSession(
            initialText: last.text,
            replayPreRoll: false,
            fromWake: false,
            policy: .audioDriven,
            onFinal: last.onFinal
        ) else { return false }
        patience = 1.5
        return true
    }

    private func armUndo(text: String, onFinal: @escaping (String) -> Void) {
        lastAutoSubmit = SubmittedUtterance(text: text, at: ProcessInfo.processInfo.systemUptime, onFinal: onFinal)
        canUndoAutoSubmit = true
        undoTask?.cancel()
        let grace = UInt64(max(0.5, undoGraceSeconds) * 1_000_000_000.0)
        undoTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: grace)
            guard !Task.isCancelled else { return }
            self?.clearUndo()
        }
    }

    private func clearUndo() {
        undoTask?.cancel()
        undoTask = nil
        lastAutoSubmit = nil
        if canUndoAutoSubmit { canUndoAutoSubmit = false }
    }

    /// Enable or disable the strictly on-device "Hey Earth" wake word listener.
    public func setWakeWordEnabled(_ enabled: Bool) {
        wakeWordEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: VoiceEngine.wakeWordDefaultsKey)
        if enabled {
            if !isListening && !isStarting {
                startWakeStandby()
            }
        } else {
            wakeResumeTask?.cancel()
            wakeResumeTask = nil
            if phase == .wakeStandby {
                sessionGeneration &+= 1
                fullTeardown()
            }
        }
    }

    /// Starts low-power on-device "Hey Earth" standby listening if enabled and permissions are authorized.
    /// Works alongside Push-to-Talk so users never lose "Hey Earth" when holding Right Option is enabled.
    public func startWakeStandbyIfEnabled() {
        guard wakeWordEnabled, interactionMode != .liveDuplex, !isListening, !isStarting else { return }
        guard VoiceEngine.hasVoicePermissions() else { return }
        startWakeStandby()
    }

    // MARK: - Wake standby

    private func startWakeStandby() {
        guard wakeWordEnabled, interactionMode != .liveDuplex, !isListening, !isStarting else { return }
        guard let recognizer = speechRecognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            // Wake standby is STRICTLY on-device — never stream room audio to the cloud!
            return
        }
        guard VoiceEngine.hasVoicePermissions() else {
            VoiceEngine.requestVoicePermissions { [weak self] granted in
                guard let self, granted, self.wakeWordEnabled else { return }
                self.startWakeStandby()
            }
            return
        }

        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        guard ensureAudioRunning() else {
            scheduleWakeResumeWithBackoff()
            return
        }

        // The running engine + tap are reused: only the recognition request/task are swapped in place.
        sessionGeneration &+= 1
        let gen = sessionGeneration
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = ["Hey Earth", "OxEarth", "Stop", "Stop here", "Cancel"]

        let oldRequest = recognitionRequest
        let oldTask = recognitionTask
        recognitionRequest = request
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.sessionGeneration == gen, self.phase == .wakeStandby else { return }
                if let result {
                    let heard = result.bestTranscription.formattedString
                    if let trailing = VoiceEngine.extractAfterWakePhrase(heard) {
                        if VoiceEngine.isStopPhrase(trailing) {
                            self.wakeResumeFailures = 0
                            self.speechSynthesizer.bargeInStop()
                            self.onUrgentStop?("Voice stop requested")
                            self.startWakeStandby()
                            return
                        }
                        self.wakeResumeFailures = 0
                        self.handoffToDictation(trailingCommand: trailing)
                        return
                    }
                    // Mid-run bare "stop" / "stop here" / "cancel" without needing "Hey Earth"!
                    if self.hasActiveTask?() == true, VoiceEngine.isStopPhrase(heard) {
                        self.wakeResumeFailures = 0
                        self.speechSynthesizer.bargeInStop()
                        self.onUrgentStop?("Voice stop requested")
                        self.startWakeStandby()
                        return
                    }
                    if result.isFinal {
                        self.startWakeStandby()
                        return
                    }
                }
                if error != nil {
                    self.sessionGeneration &+= 1
                    self.pipeline.setIdle()
                    self.retireRecognition()
                    self.setPhase(.idle)
                    self.scheduleWakeResumeWithBackoff()
                }
            }
        }
        pipeline.activateStandby(request: request)
        setPhase(.wakeStandby)
        oldRequest?.endAudio()
        oldTask?.cancel()

        // Apple on-device speech tasks cap at ~60s: rotate the request every 45s without touching the audio tap.
        wakeRotateTask?.cancel()
        wakeRotateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            while !Task.isCancelled {
                guard let self, self.sessionGeneration == gen, self.phase == .wakeStandby else { return }
                if self.pipeline.isStandbyGateOpen {
                    // Never split a phrase that is being spoken right now.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    continue
                }
                // Standby survived a full rotation window: whatever failed before is healthy again.
                self.wakeResumeFailures = 0
                self.startWakeStandby()
                return
            }
        }
    }

    /// Zero-blackout "Hey Earth" handoff: switches `.wakeStandby` -> `.dictating` in place on the SAME running
    /// audio tap, replaying the pre-roll ring so words spoken right after the wake phrase are never lost.
    private func handoffToDictation(trailingCommand: String) {
        let handler = onDictationFinal ?? { _ in }
        speechSynthesizer.bargeInStop()
        guard beginDictationSession(
            initialText: trailingCommand,
            replayPreRoll: true,
            fromWake: true,
            policy: .audioDriven,
            onFinal: handler
        ) else {
            sessionGeneration &+= 1
            fullTeardown()
            scheduleWakeResumeWithBackoff()
            return
        }

        // Never wake on top of a focused password field! Checked after the swap so no audio is ever dropped.
        let privacy = SecureFieldMask.evaluateSynchronously()
        if privacy.blocked && !privacy.missingPermission {
            sessionGeneration &+= 1
            transcript = ""
            wakePrefixCarry = ""
            endDictationSession()
            return
        }
        onWakeWordDetected?(trailingCommand)
    }

    private func scheduleWakeResume(delaySeconds: TimeInterval) {
        wakeResumeTask?.cancel()
        guard wakeWordEnabled else { return }
        let ns = UInt64(max(0.4, delaySeconds) * 1_000_000_000.0)
        wakeResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self, self.wakeWordEnabled, !self.isListening, !self.isStarting else { return }
            self.startWakeStandby()
        }
    }

    /// Retries standby after a failure with exponential backoff (`wakeResumeBaseDelay` doubling per consecutive
    /// failure up to `wakeResumeMaxDelay`) so a missing or busy microphone never causes a tight restart loop.
    private func scheduleWakeResumeWithBackoff() {
        let delay = VoiceEngine.wakeResumeDelay(
            failures: wakeResumeFailures,
            base: wakeResumeBaseDelay,
            maximum: wakeResumeMaxDelay
        )
        wakeResumeFailures = min(wakeResumeFailures + 1, 10)
        scheduleWakeResume(delaySeconds: delay)
    }

    // MARK: - Dictation

    /// Starts listening in the current interaction mode: push-to-talk dictation, hands-free dictation, or live duplex.
    public func start(initialText: String = "", onFinal: @escaping (String) -> Void) {
        switch interactionMode {
        case .pushToTalk:
            startSession(initialText: initialText, policy: .pushToTalk, onFinal: onFinal)
        case .handsFree:
            startSession(initialText: initialText, policy: .audioDriven, onFinal: onFinal)
        case .liveDuplex:
            startLiveDuplex()
        }
    }

    /// Push-to-talk key-down. Dictation then stays open INDEFINITELY: no silence timeout, no duration cap, so the
    /// user can pause 5 s mid-thought. Only `endPushToTalk()` (or `cancelListening()`) ends it.
    public func beginPushToTalk(onFinal: @escaping (String) -> Void) {
        startSession(initialText: "", policy: .pushToTalk, onFinal: onFinal)
    }

    /// Push-to-talk key-up: finalizes and submits the full transcript. If the user was speaking within the last
    /// 0.8 s the recognizer is flushed first (at most 0.45 s) so the last word is never lost; otherwise it is immediate.
    public func endPushToTalk() {
        guard policy == .pushToTalk else { return }
        if isStarting {
            // Released before the mic was ready: abandon the pending start.
            sessionGeneration &+= 1
            isStarting = false
            policy = .audioDriven
            return
        }
        guard phase == .dictating, !pttFinalizing else { return }
        let gen = sessionGeneration
        if ProcessInfo.processInfo.systemUptime - lastSpeechEnergyAt >= VoiceEngine.transcriptSettleSeconds {
            submitPushToTalk(generation: gen)
            return
        }
        pttFinalizing = true
        pipeline.detachRequest()
        recognitionRequest?.endAudio()
        pttFinalizeTask?.cancel()
        pttFinalizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            self?.submitPushToTalk(generation: gen)
        }
    }

    private func submitPushToTalk(generation gen: UInt64) {
        guard sessionGeneration == gen, phase == .dictating, policy == .pushToTalk else { return }
        let finalStr = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let handler = activeOnFinal
        sessionGeneration &+= 1
        endDictationSession()
        if !finalStr.isEmpty {
            handler?(finalStr)
        }
    }

    private func startSession(initialText: String, policy newPolicy: DictationPolicy, onFinal: @escaping (String) -> Void) {
        // Drop any previous transcript up front so a rapid toggle can never submit stale text.
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        errorText = nil
        clearUndo()
        // The user is about to talk: the assistant must not talk over (or into) the mic.
        speechSynthesizer.bargeInStop()

        // Permissions already granted: no async authorization round-trip, start on the running engine immediately.
        if VoiceEngine.hasVoicePermissions() {
            _ = beginDictationSession(
                initialText: initialText,
                replayPreRoll: false,
                fromWake: false,
                policy: newPolicy,
                onFinal: onFinal
            )
            return
        }

        wakePrefixCarry = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        transcript = wakePrefixCarry
        sessionGeneration &+= 1
        let gen = sessionGeneration
        fullTeardown()
        policy = newPolicy
        isStarting = true

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self, self.sessionGeneration == gen else { return }
                guard status == .authorized else {
                    self.isStarting = false
                    self.policy = .audioDriven
                    self.errorText = "Enable Speech Recognition in System Settings > Privacy & Security > Speech Recognition."
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    Task { @MainActor in
                        guard let self, self.sessionGeneration == gen else { return }
                        guard granted else {
                            self.isStarting = false
                            self.policy = .audioDriven
                            self.errorText = "Microphone access denied. Enable it in System Settings > Privacy & Security > Microphone."
                            return
                        }
                        self.isStarting = false
                        _ = self.beginDictationSession(
                            initialText: self.wakePrefixCarry,
                            replayPreRoll: false,
                            fromWake: false,
                            policy: newPolicy,
                            onFinal: onFinal
                        )
                    }
                }
            }
        }
    }

    /// Switches (or starts) dictation on the persistent audio tap by swapping in a fresh recognition request.
    @discardableResult
    private func beginDictationSession(
        initialText: String,
        replayPreRoll: Bool,
        fromWake: Bool,
        policy newPolicy: DictationPolicy,
        onFinal: @escaping (String) -> Void
    ) -> Bool {
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            isStarting = false
            errorText = "Speech recognition is temporarily unavailable on this Mac."
            return false
        }
        let allowCloud = UserDefaults.standard.bool(forKey: VoiceEngine.allowCloudSpeechDefaultsKey)
        guard recognizer.supportsOnDeviceRecognition || allowCloud else {
            isStarting = false
            errorText = "On-device speech asset not installed for \(activeLocaleIdentifier). Download it in System Settings > Keyboard > Dictation."
            return false
        }
        guard ensureAudioRunning() else {
            isStarting = false
            errorText = audioStartError ?? "Microphone error: couldn't start audio capture."
            return false
        }

        silenceTask?.cancel()
        silenceTask = nil
        pttFinalizeTask?.cancel()
        pttFinalizeTask = nil
        wakeRotateTask?.cancel()
        wakeRotateTask = nil
        clearUndo()
        sessionGeneration &+= 1
        let gen = sessionGeneration

        let carry = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = ProcessInfo.processInfo.systemUptime
        policy = newPolicy
        activeOnFinal = onFinal
        pttFinalizing = false
        patience = 1.0
        recognitionEndTimes.removeAll()
        wakePrefixCarry = carry
        dictationFromWake = fromWake
        transcript = carry
        lastNormalizedTranscript = VoiceEngine.normalizedTranscript(carry)
        dictationStartedAt = now
        lastNewWordAt = now
        lastSpeechEnergyAt = now
        micLevel = 0.0
        setEndpointProgress(0)
        isStarting = false

        guard installDictationRequest(generation: gen, replayPreRoll: replayPreRoll, onFinal: onFinal) else {
            errorText = "Speech recognition is temporarily unavailable on this Mac."
            policy = .audioDriven
            return false
        }

        // Hands-free only: audio-driven endpointing (it also closes a dictation that never heard a word).
        // Push-to-talk has NO endpoint loop at all, so nothing but `endPushToTalk()` can end it.
        startEndpointLoop(generation: gen, onFinal: onFinal)
        return true
    }

    /// Creates a recognition request/task, swaps it onto the running tap in place and retires the previous one.
    private func installDictationRequest(
        generation gen: UInt64,
        replayPreRoll: Bool,
        onFinal: @escaping (String) -> Void
    ) -> Bool {
        guard let recognizer = speechRecognizer else { return false }
        let allowCloud = UserDefaults.standard.bool(forKey: VoiceEngine.allowCloudSpeechDefaultsKey)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Punctuation tells the endpointer whether a clause is finished ("open Safari." vs "open Safari and").
        request.addsPunctuation = true
        request.contextualStrings = VoiceEngine.defaultContextualHints
        if !allowCloud {
            request.requiresOnDeviceRecognition = true
        }

        let oldRequest = recognitionRequest
        let oldTask = recognitionTask
        recognitionRequest = request
        // Each request gets its own token: the retired request's late "cancelled"/final callbacks must never be
        // mistaken for the new request ending (that would roll over forever).
        recognitionToken &+= 1
        let token = recognitionToken
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.sessionGeneration == gen, self.recognitionToken == token,
                      self.phase == .dictating else { return }
                self.handleRecognition(result: result, error: error, generation: gen, onFinal: onFinal)
            }
        }
        pipeline.activateDictation(request: request, generation: gen, replayPreRoll: replayPreRoll)
        setPhase(.dictating)
        oldRequest?.endAudio()
        oldTask?.cancel()
        return true
    }

    private func handleRecognition(
        result: SFSpeechRecognitionResult?,
        error: Error?,
        generation gen: UInt64,
        onFinal: @escaping (String) -> Void
    ) {
        if let result {
            var rawSpoken = result.bestTranscription.formattedString
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if dictationFromWake {
                rawSpoken = VoiceEngine.stripWakeRemnant(rawSpoken)
            }
            let combined = VoiceEngine.mergeWakeCarry(prefix: wakePrefixCarry, spoken: rawSpoken)
            if transcript != combined {
                transcript = combined
            }
            if result.isFinal {
                recognitionEnded(generation: gen, error: nil, onFinal: onFinal)
                return
            }
            noteTranscriptProgress()
        }
        if let error {
            recognitionEnded(generation: gen, error: error, onFinal: onFinal)
        }
    }

    /// The recognizer finished by itself (its own silence detection, its time cap, or an error). That must NEVER end
    /// the utterance: the words so far become the carry and a fresh request continues on the same tap, so only the
    /// audio-driven endpoint (or the push-to-talk key-up) decides when the user is done.
    private func recognitionEnded(generation gen: UInt64, error: Error?, onFinal: @escaping (String) -> Void) {
        if pttFinalizing {
            // Key-up flush: the recognizer has now delivered the last words.
            submitPushToTalk(generation: gen)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        recognitionEndTimes = recognitionEndTimes.filter { now - $0 < 3.0 } + [now]
        if recognitionEndTimes.count > 4 {
            // It keeps ending immediately: stop instead of spinning.
            if let error {
                errorText = "Speech recognition stopped: \(error.localizedDescription)"
                sessionGeneration &+= 1
                endDictationSession()
            } else {
                finishDictation(generation: gen, onFinal: onFinal)
            }
            return
        }
        wakePrefixCarry = transcript
        dictationFromWake = false
        if !installDictationRequest(generation: gen, replayPreRoll: true, onFinal: onFinal) {
            errorText = "Speech recognition stopped unexpectedly."
            sessionGeneration &+= 1
            endDictationSession()
        }
    }

    /// Marks a new word time ONLY when the normalized transcript text actually changed, so duplicate Apple Speech
    /// formatting callbacks can never keep pushing the auto-submit out.
    private func noteTranscriptProgress() {
        let normalized = VoiceEngine.normalizedTranscript(transcript)
        guard !normalized.isEmpty, normalized != lastNormalizedTranscript else { return }
        lastNormalizedTranscript = normalized
        lastNewWordAt = ProcessInfo.processInfo.systemUptime
    }

    private func setEndpointProgress(_ value: Double) {
        let clamped = min(1.0, max(0.0, value))
        let moved = abs(clamped - endpointProgress) >= 0.02
        let edge = (clamped == 0 && endpointProgress != 0) || (clamped == 1 && endpointProgress != 1)
        if moved || edge { endpointProgress = clamped }
    }

    /// Audio-driven endpointing for hands-free dictation. Decides purely from mic energy + the clause-aware pause
    /// budget (see `evaluateEndpoint`); there is no wall-clock cutoff while the speaker is still voiced.
    private func startEndpointLoop(generation gen: UInt64, onFinal: @escaping (String) -> Void) {
        silenceTask?.cancel()
        silenceTask = nil
        guard policy == .audioDriven else { return }
        silenceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.sessionGeneration == gen, self.phase == .dictating else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let decision = VoiceEngine.evaluateEndpoint(
                    transcript: self.transcript,
                    sinceLastNewWord: now - self.lastNewWordAt,
                    quietFor: now - self.lastSpeechEnergyAt,
                    sinceStart: now - self.dictationStartedAt,
                    budget: self.pauseBudget,
                    patience: self.patience
                )
                self.setEndpointProgress(decision.progress)
                if decision.shouldSubmit {
                    self.finishDictation(generation: gen, onFinal: onFinal, auto: true)
                    return
                }
                if self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   now - self.dictationStartedAt >= self.emptyIdleTimeoutSeconds {
                    // Nobody said anything after waking/starting: close quietly.
                    self.sessionGeneration &+= 1
                    self.endDictationSession()
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func finishDictation(generation gen: UInt64, onFinal: @escaping (String) -> Void, auto: Bool = false) {
        guard sessionGeneration == gen, phase == .dictating else { return }
        let finalStr = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionGeneration &+= 1
        endDictationSession()
        if !finalStr.isEmpty {
            if auto { armUndo(text: finalStr, onFinal: onFinal) }
            onFinal(finalStr)
        }
    }

    public func stop(onFinal: @escaping (String) -> Void) {
        if phase == .live {
            stopLiveDuplex()
            return
        }
        if policy == .pushToTalk, phase == .dictating || isStarting {
            activeOnFinal = onFinal
            endPushToTalk()
            return
        }
        sessionGeneration &+= 1
        let finalStr = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        endDictationSession()
        if !finalStr.isEmpty {
            onFinal(finalStr)
        }
    }

    /// Cancels active dictation (or a live duplex session) WITHOUT submitting half-spoken text, and returns to
    /// "Hey Earth" standby if enabled.
    public func cancelListening() {
        guard phase == .dictating || phase == .live || isStarting else { return }
        sessionGeneration &+= 1
        transcript = ""
        wakePrefixCarry = ""
        endDictationSession()
    }

    // MARK: - Live duplex

    /// Streams the mic as 24 kHz mono Int16 PCM in 40 ms chunks to `onLivePCMChunk`. On local speech onset
    /// (90 ms of voiced audio, raised by 8 dB while the assistant's own voice plays) the speech synthesizer is
    /// stopped immediately on the audio thread and `onBargeIn` fires.
    public func startLiveDuplex() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        errorText = nil
        clearUndo()

        guard VoiceEngine.hasMicrophonePermission() else {
            sessionGeneration &+= 1
            let gen = sessionGeneration
            fullTeardown()
            isStarting = true
            VoiceEngine.requestMicrophonePermission { [weak self] granted in
                guard let self, self.sessionGeneration == gen else { return }
                self.isStarting = false
                if granted {
                    self.startLiveDuplex()
                } else {
                    self.errorText = "Microphone access denied. Enable it in System Settings > Privacy & Security > Microphone."
                }
            }
            return
        }
        guard let resampler = PCMResampler(target: .live24k) else {
            errorText = "Couldn't prepare live audio."
            return
        }
        guard ensureAudioRunning() else {
            errorText = audioStartError ?? "Microphone error: couldn't start audio capture."
            return
        }

        silenceTask?.cancel()
        silenceTask = nil
        wakeRotateTask?.cancel()
        wakeRotateTask = nil
        pttFinalizeTask?.cancel()
        pttFinalizeTask = nil
        sessionGeneration &+= 1
        retireRecognition()
        transcript = ""
        wakePrefixCarry = ""
        micLevel = 0.0
        setEndpointProgress(0)
        isStarting = false

        let synth = speechSynthesizer
        let sink = liveSink
        pipeline.activateLive(
            resampler: resampler,
            generation: sessionGeneration,
            sink: { chunk in sink.emit(chunk) },
            onset: { synth.bargeInStop() },
            echoGuard: { synth.isPlayingNow ? VoiceAudioPipeline.echoGuardPlayingDb : 0 }
        )
        setPhase(.live)
    }

    public func stopLiveDuplex() {
        guard phase == .live else { return }
        sessionGeneration &+= 1
        endDictationSession()
    }

    /// Tears down all audio taps, recognition requests, wake-word standby, and timers cleanly (e.g. app termination).
    public func shutdown() {
        wakeResumeTask?.cancel()
        wakeResumeTask = nil
        sessionGeneration &+= 1
        wakePrefixCarry = ""
        fullTeardown()
    }

    // MARK: - Session & audio lifecycle

    private func setPhase(_ newPhase: Phase) {
        phase = newPhase
        let listening = newPhase == .dictating || newPhase == .live
        let waking = newPhase == .wakeStandby
        if isListening != listening { isListening = listening }
        if isWakeListening != waking { isWakeListening = waking }
    }

    /// Ends dictation (or live duplex) and returns to "Hey Earth" standby in place on the running audio tap
    /// (or releases the mic if wake is off / not in hands-free mode).
    private func endDictationSession() {
        resetSessionState()
        // Detach the pipeline first so the audio thread can never append to a request that has already ended.
        pipeline.setIdle()
        retireRecognition()
        setPhase(.idle)
        resetMicLevel()
        if wakeWordEnabled && interactionMode != .liveDuplex && VoiceEngine.hasVoicePermissions() {
            startWakeStandby()
            if phase == .idle {
                stopAudioEngine()
                scheduleWakeResume(delaySeconds: 1.0)
            }
        } else {
            stopAudioEngine()
        }
    }

    private func fullTeardown() {
        resetSessionState()
        wakeRotateTask?.cancel()
        wakeRotateTask = nil
        pipeline.setIdle()
        retireRecognition()
        stopAudioEngine()
        setPhase(.idle)
        resetMicLevel()
    }

    /// Clears everything that belongs to one dictation / live session.
    private func resetSessionState() {
        silenceTask?.cancel()
        silenceTask = nil
        pttFinalizeTask?.cancel()
        pttFinalizeTask = nil
        isStarting = false
        dictationFromWake = false
        pttFinalizing = false
        policy = .audioDriven
        activeOnFinal = nil
        patience = 1.0
        recognitionEndTimes.removeAll()
        setEndpointProgress(0)
    }

    private func retireRecognition() {
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func resetMicLevel() {
        micLevel = 0.0
        onMicLevel?(0.0)
    }

    private func ensureAudioRunning() -> Bool {
        if audioEngine.isRunning && tapInstalled { return true }
        return rebuildTap()
    }

    /// Stops the engine, drops the tap and starts everything again on the currently selected input device.
    @discardableResult
    private func rebuildTap() -> Bool {
        micWatch.disarm()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        audioEngine.reset()
        pipeline.resetCapture()
        return installTapAndStartEngine()
    }

    private func stopAudioEngine() {
        wakeRotateTask?.cancel()
        wakeRotateTask = nil
        micWatch.disarm()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    private func handleAudioConfigurationChange() {
        // A configuration change stops the engine; if it is still running there is nothing to rebuild.
        guard phase != .idle, !audioEngine.isRunning else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        micWatch.disarm()
        if !installTapAndStartEngine() {
            sessionGeneration &+= 1
            fullTeardown()
            scheduleWakeResumeWithBackoff()
        }
    }

    /// The engine says it runs but no audio buffer arrived for 2.5 s: rebuild the tap automatically.
    private func handleMicStall(silentFor: TimeInterval) {
        guard phase != .idle else { return }
        let now = ProcessInfo.processInfo.systemUptime
        micStallTimes = micStallTimes.filter { now - $0 < 60.0 } + [now]
        if micStallTimes.count <= 3, rebuildTap() {
            return
        }
        // Rebuilding keeps failing: say so instead of looping forever.
        if phase != .wakeStandby {
            errorText = "The microphone stopped sending audio. Check the selected input in System Settings > Sound."
        }
        sessionGeneration &+= 1
        transcript = ""
        wakePrefixCarry = ""
        fullTeardown()
        scheduleWakeResumeWithBackoff()
    }

    /// Installs the single input tap (hardware format -> 16 kHz mono, plus 24 kHz for live duplex) and starts the engine.
    /// On failure `audioStartError` explains why (only dictation surfaces it; background standby retries silently).
    private func installTapAndStartEngine() -> Bool {
        audioStartError = nil
        // The user's chosen microphone (if it is still plugged in); otherwise follow the system default input.
        let chosen = AudioPipeline.resolveSelectedDevice()
        if chosen != nil, !AudioPipeline.applyInputDevice(chosen, to: audioEngine) {
            audioStartError = "Couldn't switch to the selected microphone; using the system default."
        }
        let inputNode = audioEngine.inputNode
        // `format: nil` delivers the bus's actual output format; convert it to canonical 16 kHz mono Float32 PCM for SFSpeech.
        let tapFormat = inputNode.outputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0 && tapFormat.channelCount > 0 else {
            audioStartError = "No active microphone input format detected."
            return false
        }
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )
        let converter: AVAudioConverter? = targetFormat.flatMap { AVAudioConverter(from: tapFormat, to: $0) }
        let pipeline = self.pipeline
        let watch = self.micWatch

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            watch.noteBuffer()
            let converted = VoiceAudioPipeline.convert(buffer, converter: converter, target: targetFormat)
            let tick = pipeline.ingest(converted, raw: buffer)
            // Standby never touches the main thread; only dictation and live duplex drive the orb and endpointing.
            guard tick.mode == .dictating || tick.mode == .live else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.sessionGeneration == tick.generation,
                      self.phase == .dictating || self.phase == .live else { return }
                self.handleDictationTick(rmsDb: tick.rmsDb, event: tick.event, onset: tick.onset)
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            tapInstalled = true
            let engine = audioEngine
            micWatch.arm(engineClaimsRunning: { engine.isRunning })
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
            audioStartError = "Microphone error: \(error.localizedDescription)"
            return false
        }
    }

    private func handleDictationTick(rmsDb: Double, event: EnergyVADState.Event, onset: Bool) {
        let level = VoiceEngine.normalizedMicLevel(fromDb: rmsDb)
        let smoothed = micLevel * 0.45 + level * 0.55
        micLevel = smoothed
        let now = ProcessInfo.processInfo.systemUptime
        switch event {
        case .speech:
            lastSpeechEnergyAt = now
        case .ended:
            // Noise escape: the "voice" was only steady hum, so speech actually stopped when the hum window began.
            lastSpeechEnergyAt = min(lastSpeechEnergyAt, now - EnergyVADState.noiseEscapeSeconds)
        case .silence:
            break
        }
        onMicLevel?(smoothed)
        if onset && phase == .live {
            onBargeIn?()
        }
    }

    /// Raw chunk loudness in dBFS (floor -100) used by `EnergyVADState`.
    nonisolated public static func computeRMSdBFS(_ buffer: AVAudioPCMBuffer) -> Double {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return -100.0 }
        let samples = channelData[0]
        var sumSq: Float = 0
        for i in 0..<frameCount {
            let s = samples[i]
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(frameCount))
        return 20.0 * log10(Double(max(rms, 1e-5)))
    }

    /// Maps dBFS onto the 0...1 range the Meridian Orb ripples expect (display only; never used for endpointing).
    nonisolated public static func normalizedMicLevel(fromDb db: Double) -> Double {
        min(1.0, max(0.0, (db + 50.0) / 38.0))
    }
}
