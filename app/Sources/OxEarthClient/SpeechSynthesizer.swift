import AVFoundation
import Foundation

public enum SpeechEngineKind: String, Sendable {
    /// `AVSpeechSynthesizer` with a system voice. Fully on-device.
    case system
    /// OpenAI `/audio/speech` streamed as raw PCM. Sends the reply text to OpenAI, so it is strictly opt-in.
    case openAI
}

public struct OpenAISpeechConfig: Sendable {
    public var apiKey: String
    public var model: String
    public var voice: String
    public var baseURL: URL
    public var instructions: String?

    public init(
        apiKey: String,
        model: String = "gpt-4o-mini-tts",
        voice: String = "alloy",
        baseURL: URL = URL(string: "https://api.openai.com/v1")!,
        instructions: String? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.baseURL = baseURL
        self.instructions = instructions
    }
}

/// Dual-engine text-to-speech with instant, race-free barge-in.
///
/// Every queued utterance and every streamed PCM buffer is tagged with the `generation` it was created under.
/// `bargeInStop()` increments that strictly monotonic counter first, so anything still in flight (a network chunk
/// that arrives late, a queued utterance) is recognised as stale and dropped, then it stops the player node,
/// clears the queue and silences the system voice. It is safe to call from any thread, including the audio tap.
public final class SpeechSynthesizer: ObservableObject, @unchecked Sendable {
    public static let shared = SpeechSynthesizer()

    public static let engineDefaultsKey = "oxearth.tts.engine"
    public static let systemVoiceDefaultsKey = "oxearth.tts.systemVoice"
    public static let pcmSampleRate: Double = 24_000

    @Published public private(set) var isSpeaking: Bool = false
    @Published public private(set) var lastError: String?

    /// How long the synchronous part of the last `bargeInStop()` took (far below 10 ms in practice).
    public private(set) var lastBargeInSeconds: TimeInterval = 0

    // MARK: State (guarded by `lock`)

    private struct Pending {
        let text: String
        let generation: UInt64
        let engine: SpeechEngineKind
    }

    private enum Active {
        case system(synthesizer: AVSpeechSynthesizer, delegate: SystemSpeechDelegate, utterance: AVSpeechUtterance, generation: UInt64)
        case openAI(token: UUID, task: Task<Void, Never>?, generation: UInt64)
    }

    private let lock = NSLock()
    private var generationValue: UInt64 = 0
    private var pending: [Pending] = []
    private var active: Active?
    private var outstandingBuffers = 0
    private var playbackEpoch: UInt64 = 0
    private var preferredEngine: SpeechEngineKind
    private var openAIConfig: OpenAISpeechConfig?
    private var systemVoiceIdentifier: String?

    // MARK: Playback engine (OpenAI PCM path)

    private let pcmFormat: AVAudioFormat
    private let playerNode = AVAudioPlayerNode()
    private var playbackEngine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private let urlSession: URLSession

    public init() {
        let raw = UserDefaults.standard.string(forKey: SpeechSynthesizer.engineDefaultsKey)
        preferredEngine = raw.flatMap(SpeechEngineKind.init(rawValue:)) ?? .system
        systemVoiceIdentifier = UserDefaults.standard.string(forKey: SpeechSynthesizer.systemVoiceDefaultsKey)
        pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SpeechSynthesizer.pcmSampleRate,
            channels: 1,
            interleaved: false
        ) ?? AVAudioFormat(standardFormatWithSampleRate: SpeechSynthesizer.pcmSampleRate, channels: 1)!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        urlSession = URLSession(configuration: configuration)
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    // MARK: Configuration

    /// Strictly monotonic; incremented only by `bargeInStop()`.
    public var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generationValue
    }

    /// `true` while anything is being spoken or is queued. Cheap and safe to read from the audio thread.
    public var isPlayingNow: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active != nil || !pending.isEmpty
    }

    public var engine: SpeechEngineKind {
        get {
            lock.lock()
            defer { lock.unlock() }
            return preferredEngine
        }
        set {
            lock.lock()
            preferredEngine = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: SpeechSynthesizer.engineDefaultsKey)
        }
    }

    /// Provide a key to make the OpenAI engine available; pass `nil` to go back to system-only speech.
    public func configureOpenAI(_ config: OpenAISpeechConfig?) {
        lock.lock()
        openAIConfig = config
        lock.unlock()
    }

    public func setSystemVoice(identifier: String?) {
        lock.lock()
        systemVoiceIdentifier = identifier
        lock.unlock()
        if let identifier {
            UserDefaults.standard.set(identifier, forKey: SpeechSynthesizer.systemVoiceDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: SpeechSynthesizer.systemVoiceDefaultsKey)
        }
    }

    // MARK: Speaking

    /// Queues `text`. It plays after anything already queued, on the engine chosen at call time
    /// (OpenAI only when it is selected AND configured; otherwise the system voice).
    public func speak(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        lock.lock()
        let kind: SpeechEngineKind = (preferredEngine == .openAI && openAIConfig != nil) ? .openAI : .system
        pending.append(Pending(text: cleaned, generation: generationValue, engine: kind))
        lock.unlock()
        publishSpeaking()
        onMain { self.pump() }
    }

    /// Stops everything right now and invalidates all in-flight work. Safe from any thread.
    public func bargeInStop() {
        let started = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        generationValue &+= 1
        playbackEpoch &+= 1
        outstandingBuffers = 0
        pending.removeAll()
        let old = active
        active = nil
        let hasPlaybackEngine = playbackEngine != nil
        lock.unlock()

        // From here on only work that is already invalid by generation is touched.
        if hasPlaybackEngine { playerNode.stop() }
        if let old {
            switch old {
            case .openAI(_, let task, _):
                task?.cancel()
            case .system(let synthesizer, _, _, _):
                if Thread.isMainThread {
                    synthesizer.stopSpeaking(at: .immediate)
                } else {
                    DispatchQueue.main.async { synthesizer.stopSpeaking(at: .immediate) }
                }
            }
        }

        lastBargeInSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000.0
        publishSpeaking()
    }

    /// Alias for callers that just want silence.
    public func stop() {
        bargeInStop()
    }

    // MARK: Pump (main thread, one utterance at a time)

    private func pump() {
        var next: Pending?
        var config: OpenAISpeechConfig?
        var voiceID: String?
        lock.lock()
        if active == nil {
            while !pending.isEmpty {
                let candidate = pending.removeFirst()
                if candidate.generation == generationValue {
                    next = candidate
                    break
                }
            }
            config = openAIConfig
            voiceID = systemVoiceIdentifier
        }
        lock.unlock()
        guard let item = next else {
            publishSpeaking()
            return
        }
        if item.engine == .openAI, let config {
            startOpenAI(item, config: config)
        } else {
            startSystem(item, voiceIdentifier: voiceID)
        }
    }

    // MARK: System voice

    private func startSystem(_ item: Pending, voiceIdentifier: String?) {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: item.text)
        utterance.voice = SpeechSynthesizer.pickSystemVoice(identifier: voiceIdentifier)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        let delegate = SystemSpeechDelegate { [weak self] finished in
            self?.systemUtteranceEnded(finished)
        }
        synthesizer.delegate = delegate

        lock.lock()
        guard item.generation == generationValue else {
            lock.unlock()
            onMain { self.pump() }
            return
        }
        active = .system(synthesizer: synthesizer, delegate: delegate, utterance: utterance, generation: item.generation)
        lock.unlock()
        synthesizer.speak(utterance)
        publishSpeaking()
    }

    private func systemUtteranceEnded(_ utterance: AVSpeechUtterance) {
        lock.lock()
        if case .system(_, _, let current, _)? = active, current === utterance {
            active = nil
        }
        lock.unlock()
        onMain { self.pump() }
    }

    static func pickSystemVoice(identifier: String?) -> AVSpeechSynthesisVoice? {
        if let identifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) { return voice }
        let language = Locale.preferredLanguages.first ?? AVSpeechSynthesisVoice.currentLanguageCode()
        let prefix = String(language.prefix(2))
        let best = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(prefix) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        return best ?? AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    // MARK: OpenAI streaming PCM

    private func startOpenAI(_ item: Pending, config: OpenAISpeechConfig) {
        do {
            try prepareEngine()
        } catch {
            fallBackToSystem(item, reason: "audio output unavailable: \(error.localizedDescription)")
            return
        }
        let token = UUID()
        lock.lock()
        guard item.generation == generationValue else {
            lock.unlock()
            onMain { self.pump() }
            return
        }
        active = .openAI(token: token, task: nil, generation: item.generation)
        lock.unlock()

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runOpenAI(item, config: config, token: token)
        }
        lock.lock()
        if case .openAI(let current, _, let gen)? = active, current == token {
            active = .openAI(token: token, task: task, generation: gen)
            lock.unlock()
        } else {
            lock.unlock()
            task.cancel()
        }
        publishSpeaking()
    }

    private func runOpenAI(_ item: Pending, config: OpenAISpeechConfig, token: UUID) async {
        var failure: String?
        do {
            try await streamSpeech(item, config: config)
            await drainPlayback(generation: item.generation)
        } catch is CancellationError {
            // barge-in: nothing to report
        } catch {
            failure = error.localizedDescription
        }
        finishOpenAI(token: token, item: item, failure: failure)
    }

    private func finishOpenAI(token: UUID, item: Pending, failure: String?) {
        lock.lock()
        var matched = false
        if case .openAI(let current, _, _)? = active, current == token {
            active = nil
            matched = true
        }
        lock.unlock()
        if matched, let failure, isCurrent(item.generation) {
            fallBackToSystem(item, reason: failure)
            return
        }
        onMain { self.pump() }
    }

    /// OpenAI failed for a live utterance: say it with the on-device voice instead of going silent.
    private func fallBackToSystem(_ item: Pending, reason: String) {
        DispatchQueue.main.async { self.lastError = "OpenAI speech failed (\(reason)); used the system voice." }
        lock.lock()
        pending.insert(Pending(text: item.text, generation: item.generation, engine: .system), at: 0)
        lock.unlock()
        onMain { self.pump() }
    }

    private func streamSpeech(_ item: Pending, config: OpenAISpeechConfig) async throws {
        var request = URLRequest(url: config.baseURL.appendingPathComponent("audio/speech"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": config.model,
            "voice": config.voice,
            "input": item.text,
            "response_format": "pcm",
        ]
        if let instructions = config.instructions, !instructions.isEmpty { body["instructions"] = instructions }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await urlSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw SpeechSynthesizerError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        // 24 kHz mono Int16: the first chunk is small (50 ms) for a fast start, later ones are 100 ms.
        var chunk = Data()
        var threshold = 2_400
        for try await byte in bytes {
            if Task.isCancelled || !isCurrent(item.generation) { throw CancellationError() }
            chunk.append(byte)
            if chunk.count >= threshold {
                try schedule(pcm: chunk, generation: item.generation)
                chunk.removeAll(keepingCapacity: true)
                threshold = 4_800
            }
        }
        if chunk.count >= 2 { try schedule(pcm: chunk, generation: item.generation) }
    }

    private func schedule(pcm: Data, generation gen: UInt64) throws {
        let usable = Data(pcm.prefix(pcm.count - (pcm.count % 2)))
        guard let buffer = SpeechSynthesizer.makeBuffer(fromPCM16LE: usable, sampleRate: SpeechSynthesizer.pcmSampleRate) else { return }
        // The generation check and the schedule call share one critical section, so a barge-in either ran
        // entirely before (buffer dropped here) or runs entirely after (`playerNode.stop()` clears it).
        lock.lock()
        guard gen == generationValue else {
            lock.unlock()
            throw CancellationError()
        }
        guard playbackEngine?.isRunning == true else {
            lock.unlock()
            throw SpeechSynthesizerError.engineStopped
        }
        outstandingBuffers += 1
        let epoch = playbackEpoch
        if !playerNode.isPlaying { playerNode.play() }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.bufferPlayed(epoch: epoch)
        }
        lock.unlock()
    }

    private func bufferPlayed(epoch: UInt64) {
        lock.lock()
        if epoch == playbackEpoch, outstandingBuffers > 0 { outstandingBuffers -= 1 }
        lock.unlock()
    }

    private func outstanding() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return outstandingBuffers
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generationValue
    }

    private func drainPlayback(generation gen: UInt64) async {
        while isCurrent(gen), !Task.isCancelled, outstanding() > 0 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func prepareEngine() throws {
        lock.lock()
        var engine = playbackEngine
        lock.unlock()
        if engine == nil {
            let created = AVAudioEngine()
            created.attach(playerNode)
            created.connect(playerNode, to: created.mainMixerNode, format: pcmFormat)
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: created,
                queue: .main
            ) { [weak self] _ in
                guard let self, let running = self.playbackEngine, !running.isRunning else { return }
                try? running.start()
            }
            lock.lock()
            playbackEngine = created
            lock.unlock()
            engine = created
        }
        if let engine, !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    /// Little-endian Int16 mono bytes -> Float32 buffer the player node can schedule.
    public static func makeBuffer(fromPCM16LE data: Data, sampleRate: Double = 24_000) -> AVAudioPCMBuffer? {
        let frames = data.count / 2
        guard frames > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let destination = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let sample = Int16(bitPattern: UInt16(raw[2 * i]) | (UInt16(raw[2 * i + 1]) << 8))
                destination[i] = Float(sample) / 32768.0
            }
        }
        return buffer
    }

    // MARK: Helpers

    private func publishSpeaking() {
        let speaking = isPlayingNow
        onMain {
            if self.isSpeaking != speaking { self.isSpeaking = speaking }
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

enum SpeechSynthesizerError: LocalizedError {
    case http(Int)
    case engineStopped

    var errorDescription: String? {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .engineStopped: return "audio output stopped"
        }
    }
}

private final class SystemSpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let onEnd: (AVSpeechUtterance) -> Void

    init(onEnd: @escaping (AVSpeechUtterance) -> Void) {
        self.onEnd = onEnd
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onEnd(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onEnd(utterance)
    }
}
